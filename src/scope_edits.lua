-- Alert Manager mutations and the Editor's Bucket writes.
--
-- main.lua passes the Store and the runtime in. This module does not read them
-- back out of main, and it does not show, hide, or rename the Editor. Each
-- operation returns one of four results; main applies that result:
--   { kind = "open", scopeKey = ..., alertId = ... }  open the Editor on this Alert
--   { kind = "close" }                                 close the Editor
--   { kind = "rename", name = ... }                   the open Alert has a new name
--   { kind = "leave" }                                 leave the Editor as it is
--
-- The open Alert (id + Scope key, plus its graph and Layout when a write must
-- land before the Entry moves or disappears) is passed in by the caller. This
-- module never calls navBack.

local Export = require("src/export")
local PresetCopy = require("src/preset_copy")

---@class Watchdog.EditorResult
---@field kind "open"|"close"|"rename"|"leave"
---@field scopeKey string|nil
---@field alertId integer|nil
---@field name string|nil

---@class Watchdog.ScopeEdits
---@field store table
---@field runtime table
---@field registry LibNodeGraph.Registry|nil
---@field lookup (fun(scopeKey: string): Watchdog.Bucket|nil, string|nil, Watchdog.RestoredAlert[]|nil)|nil
---@field onSaveFailed fun()|nil
---@field onDiskSettled fun(ok: boolean, report: table|nil)|nil
---@field _savedEncode string|nil
---@field _pendingAlerts table<string, integer[]>
---@field _sizeWarned boolean
---@field _budget boolean
---@field _diskQueued integer
---@field _diskFinished integer
local ScopeEdits = {}
ScopeEdits.__index = ScopeEdits

-- The client ends a Lua callback at 1000ms, and time inside SetString counts.
-- Import, bulk delete, and a large move used to commit every key in that click.
-- Two commits per tick stay under the second. Shutdown is the only full drain.
ScopeEdits.WRITES_PER_TICK = 2

local function leave()
    return { kind = "leave" }
end

---@param entry Watchdog.Entry
---@return Watchdog.Entry
local function cloneEntry(entry)
    local copy = {
        id = entry.id,
        kind = entry.kind,
        name = entry.name,
        enabled = entry.enabled,
        graph = entry.graph,
        layout = entry.layout,
    }
    if entry.children ~= nil then
        copy.children = {}
        for i, child in ipairs(entry.children) do
            copy.children[i] = cloneEntry(child)
        end
    end
    return copy
end

---@param list Watchdog.RestoredAlert[]
---@param ids integer[]
local function purgeAlertList(list, ids)
    local drop = {}
    for _, id in ipairs(ids) do drop[id] = true end
    for i = #list, 1, -1 do
        if drop[list[i].id] then table.remove(list, i) end
    end
end

---@param entry Watchdog.Entry
---@param targetId integer
---@return boolean
local function subtreeContains(entry, targetId)
    if entry.id == targetId then return true end
    for _, child in ipairs(entry.children or {}) do
        if subtreeContains(child, targetId) then return true end
    end
    return false
end

---@param entry Watchdog.Entry
---@param out integer[]
local function collectAlertIds(entry, out)
    if entry.kind == "alert" then
        out[#out + 1] = entry.id
    else
        for _, child in ipairs(entry.children or {}) do
            collectAlertIds(child, out)
        end
    end
end

---@param deps { onSaveFailed: fun()|nil, store: table, runtime: table, registry: LibNodeGraph.Registry|nil, bucket: fun(scopeKey: string): Watchdog.Bucket|nil, string|nil, Watchdog.RestoredAlert[]|nil }
---@return Watchdog.ScopeEdits
function ScopeEdits.new(deps)
    return setmetatable({
        store = deps.store,
        runtime = deps.runtime,
        registry = deps.registry,
        lookup = deps.bucket,
        onSaveFailed = deps.onSaveFailed,
        _savedEncode = nil,
        -- Alert ids whose key was stored, or still needs storing, while the
        -- scope tree does not name them yet. Cleared only after that tree write
        -- succeeds. Not stored. A restart drops the in-memory graph with it.
        _pendingAlerts = {},
        -- The size dialog for the open alert. Not stored. Closing the alert
        -- or a successful save clears it, so the next oversize edit warns again.
        _sizeWarned = false,
        -- Off in tests, so a save still finishes inside the call. main turns
        -- it on. The queues below are the commits that would have blown the
        -- one-second callback.
        _budget = false,
        _diskAlerts = {},
        _diskAlertIds = {},
        _diskScopes = {},
        _diskDeletes = {},
        _diskWaiters = {},
        _diskError = nil,
        -- Steps added to the current disk batch, and how many of those ran.
        -- The import dialog reads these while the queue drains.
        _diskQueued = 0,
        _diskFinished = 0,
    }, ScopeEdits)
end

---@param scopeKey string
---@return Watchdog.Bucket|nil doc
---@return string|nil key
---@return Watchdog.RestoredAlert[]|nil list
function ScopeEdits:_bucket(scopeKey)
    if self.lookup == nil then return nil end
    return self.lookup(scopeKey)
end

-- Enable does not use this. A refused write tells the player; the bytes stay as they were.
-- A scope that already has its key writes the tree only. One still on the legacy
-- document stores every alert first, then the tree.
---@param key string
---@param doc Watchdog.Bucket
---@return boolean
function ScopeEdits:_save(key, doc)
    local ok, reason = self.store.SaveTree(key, doc)
    if ok ~= true and self.onSaveFailed ~= nil then
        self.onSaveFailed(reason)
    end
    return ok == true
end

---@param reason string|nil
function ScopeEdits:_report(reason)
    if self.onSaveFailed ~= nil then
        self.onSaveFailed(reason)
    end
end

function ScopeEdits:EnableBudget()
    self._budget = true
end

function ScopeEdits:_diskPending()
    return self._diskAlerts[1] ~= nil
        or self._diskScopes[1] ~= nil
        or self._diskDeletes[1] ~= nil
end

-- True while a batch still owns the disk, including the tick that only
-- delivers the finished callback. Autosave must not commit on that tick.
function ScopeEdits:DiskBusy()
    return self._diskError ~= nil or self:_diskPending() or self._diskWaiters[1] ~= nil
end

function ScopeEdits:_resetDiskProgress()
    self._diskQueued = 0
    self._diskFinished = 0
end

function ScopeEdits:_noteDiskQueued()
    self._diskQueued = self._diskQueued + 1
end

-- Idle is 0, 0. The import dialog reads this while the queue drains.
---@return integer done
---@return integer total
function ScopeEdits:DiskProgress()
    return self._diskFinished, self._diskQueued
end

---@param key string
---@param id integer|nil
---@param step fun(): boolean, string|nil
function ScopeEdits:_addAlertStep(key, id, step)
    local token = nil
    if id ~= nil then
        token = tostring(key) .. "\0" .. tostring(id)
        if self._diskAlertIds[token] then return end
        self._diskAlertIds[token] = true
    end
    self._diskAlerts[#self._diskAlerts + 1] = function()
        if token ~= nil then self._diskAlertIds[token] = nil end
        return step()
    end
    self:_noteDiskQueued()
end

-- Latest tree wins. A scope already waiting keeps its place so a destination
-- scope still lands before the source scope, and before any key delete.
---@param key string
---@param doc Watchdog.Bucket
function ScopeEdits:_markScope(key, doc)
    for _, item in ipairs(self._diskScopes) do
        if item.key == key then
            item.doc = doc
            return
        end
    end
    self._diskScopes[#self._diskScopes + 1] = { key = key, doc = doc }
    self:_noteDiskQueued()
end

---@param ok boolean
---@param reason string|nil
function ScopeEdits:_finishWaiters(ok, reason)
    local waiters = self._diskWaiters
    self._diskWaiters = {}
    self:_resetDiskProgress()
    for _, fn in ipairs(waiters) do
        fn(ok, reason)
    end
end

function ScopeEdits:_failDisk(reason)
    self._diskAlerts = {}
    self._diskAlertIds = {}
    self._diskScopes = {}
    self._diskDeletes = {}
    -- Snapshot the waiters that belong to this batch. A save that arrives
    -- before the dialog tick must not be told this batch failed.
    self._diskError = reason or "failed"
    self._diskErrorWaiters = self._diskWaiters
    self._diskWaiters = {}
end

-- Alerts, then scope trees, then deletes. A crash can leave an orphan key.
-- It cannot leave a tree row whose key was already deleted, and it cannot
-- leave a new row whose key was never written: the scope step runs only
-- after the alert steps queued ahead of it.
---@param opts { alerts: { key: string, id: integer|nil, run: fun(): boolean, string|nil }[], scopes: { key: string, doc: Watchdog.Bucket }[], deletes: (fun(): boolean)[], onDone: (fun(ok: boolean, reason: string|nil))? }
---@return boolean ok
---@return string|nil reason
---@return boolean|string mode  # true when the scope write failed, "queued" when the tick budget took it
function ScopeEdits:_commit(opts)
    local total = #opts.alerts + #opts.scopes + #opts.deletes
    local defer = self._budget == true and (self:DiskBusy() or total > ScopeEdits.WRITES_PER_TICK)
    if defer then
        for _, item in ipairs(opts.alerts) do
            self:_addAlertStep(item.key, item.id, item.run)
        end
        for _, scope in ipairs(opts.scopes) do
            self:_markScope(scope.key, scope.doc)
        end
        for _, step in ipairs(opts.deletes) do
            self._diskDeletes[#self._diskDeletes + 1] = step
            self:_noteDiskQueued()
        end
        if opts.onDone ~= nil then
            self._diskWaiters[#self._diskWaiters + 1] = opts.onDone
        end
        return true, nil, "queued"
    end
    for _, item in ipairs(opts.alerts) do
        local ok, reason = item.run()
        if not ok then return false, reason, false end
    end
    for _, scope in ipairs(opts.scopes) do
        local ok, reason = self.store.SaveScope(scope.key, scope.doc)
        if not ok then return false, reason, true end
        self._pendingAlerts[scope.key] = nil
    end
    for _, step in ipairs(opts.deletes) do
        step()
    end
    return true, nil, false
end

function ScopeEdits:_runOneDiskStep()
    local step = table.remove(self._diskAlerts, 1)
    if step ~= nil then
        local ok, reason = step()
        if not ok then
            self:_failDisk(reason)
            return false
        end
        self._diskFinished = self._diskFinished + 1
        return true
    end
    local scope = table.remove(self._diskScopes, 1)
    if scope ~= nil then
        local ok, reason = self.store.SaveScope(scope.key, scope.doc)
        if not ok then
            self:_failDisk(reason)
            return false
        end
        self._pendingAlerts[scope.key] = nil
        self._diskFinished = self._diskFinished + 1
        return true
    end
    local deleteStep = table.remove(self._diskDeletes, 1)
    if deleteStep ~= nil then
        deleteStep()
        self._diskFinished = self._diskFinished + 1
        return true
    end
    return false
end

-- A few commits, then return. The callback that finishes a batch does no
-- sqlite of its own; the dialog and the manager rebuild land on the next tick.
function ScopeEdits:Pump()
    if self._diskError ~= nil then
        local reason = self._diskError
        local waiters = self._diskErrorWaiters or {}
        self._diskError = nil
        self._diskErrorWaiters = nil
        self:_resetDiskProgress()
        for _, fn in ipairs(waiters) do
            fn(false, reason)
        end
        return
    end
    if not self:_diskPending() then
        if self._diskWaiters[1] ~= nil then
            self:_finishWaiters(true)
        else
            self:_resetDiskProgress()
        end
        return
    end
    local wrote = 0
    while wrote < ScopeEdits.WRITES_PER_TICK and self:_diskPending() do
        if not self:_runOneDiskStep() then return end
        wrote = wrote + 1
    end
end

-- Process exit. The one-second hook can still fire if a lot is queued; the
-- caller pcalls this. Waiters are dropped so shutdown does not rebuild UI.
function ScopeEdits:Flush()
    local guard = 0
    while self:_diskPending() and guard < 100000 do
        guard = guard + 1
        if not self:_runOneDiskStep() then break end
    end
    self._diskWaiters = {}
    self._diskErrorWaiters = nil
    self._diskError = nil
    self._diskAlertIds = {}
    self:_resetDiskProgress()
end

-- The open alert changed while a batch owns the disk. The step reads the
-- entry when it runs, so an edit that lands before that step is the one saved.
---@param key string
---@param alertId integer
function ScopeEdits:_enqueueAlertRewrite(key, alertId)
    self:_addAlertStep(key, alertId, function()
        local doc = self:_bucket(key)
        if doc == nil then return true end
        local pending = self.store.FindById(doc, alertId)
        if pending == nil or pending.kind ~= "alert" then return true end
        return self.store.SaveAlert(key, pending)
    end)
end

-- A scope already on the new keys writes each changed alert, then the tree.
-- A scope still on the legacy document writes every alert, then the tree, and
-- does not write the legacy key. An unreadable scope is the caller's job to
-- refuse before it changes the tree.
--
-- A failed alert or tree write keeps the new ids pending. The alert key is
-- not deleted: the tree has to name it before anything removes it. The next
-- save of an alert on this scope writes those keys again, then the tree.
---@param key string
---@param doc Watchdog.Bucket
---@param entries Watchdog.Entry[]
---@param onQueuedDone fun(ok: boolean, reason: string|nil)|nil
---@return boolean
---@return string|nil mode
function ScopeEdits:_saveCreated(key, doc, entries, onQueuedDone)
    if self.store.ScopeStorage(key) ~= "split" then
        return self:_save(key, doc)
    end
    local ids = self._pendingAlerts[key] or {}
    local seen = {}
    for _, id in ipairs(ids) do seen[id] = true end
    for _, entry in ipairs(entries) do
        if entry ~= nil and entry.id ~= nil and not seen[entry.id] then
            ids[#ids + 1] = entry.id
            seen[entry.id] = true
        end
    end
    self._pendingAlerts[key] = ids
    local ok, reason, _, queued = self:_writePending(key, doc, nil, onQueuedDone)
    if queued then return true, "queued" end
    if not ok then self:_report(reason) end
    return ok
end

-- Pending alert keys, then the scope tree. `entry` is the alert being saved
-- now, so its graph is the one just edited, not the copy from the failed create.
-- A true tree write clears the pending ids. A false one leaves them, and leaves
-- every alert key that was already stored.
---@param key string
---@param doc Watchdog.Bucket
---@param entry Watchdog.Entry|nil
---@param onQueuedDone fun(ok: boolean, reason: string|nil)|nil
---@return boolean ok
---@return "size"|"failed"|nil reason
---@return boolean treeFailed
---@return boolean queued
function ScopeEdits:_writePending(key, doc, entry, onQueuedDone)
    local ids = self._pendingAlerts[key]
    if ids == nil then
        if entry == nil then return true end
        local ok, reason = self.store.SaveEditedAlert(key, doc, entry)
        return ok == true, reason, false, false
    end
    local alerts = {}
    local wrote = {}
    if entry ~= nil then
        local alertId = entry.id
        alerts[#alerts + 1] = {
            key = key,
            id = alertId,
            run = function()
                local pending = self.store.FindById(doc, alertId)
                if pending == nil or pending.kind ~= "alert" then return true end
                return self.store.SaveAlert(key, pending)
            end,
        }
        wrote[alertId] = true
    end
    for _, id in ipairs(ids) do
        if not wrote[id] then
            local alertId = id
            alerts[#alerts + 1] = {
                key = key,
                id = alertId,
                run = function()
                    local pending = self.store.FindById(doc, alertId)
                    if pending == nil or pending.kind ~= "alert" then return true end
                    return self.store.SaveAlert(key, pending)
                end,
            }
        end
    end
    local ok, reason, mode = self:_commit({
        alerts = alerts,
        scopes = { { key = key, doc = doc } },
        deletes = {},
        onDone = onQueuedDone,
    })
    if mode == "queued" then return true, nil, false, true end
    if not ok then return false, reason, mode == true, false end
    return true, nil, false, false
end

-- Tree first, then each alert key. A queued batch reports from the tick that
-- finishes it. A split scope with a handful of keys still saves in the call.
---@param key string
---@param doc Watchdog.Bucket
---@param ids integer[]
---@return boolean
function ScopeEdits:_removeStored(key, doc, ids)
    if self.store.ScopeStorage(key) ~= "split" then
        local ok, reason = self.store.RemoveAlerts(key, doc, ids)
        if not ok then self:_report(reason) end
        return ok == true
    end
    local deletes = {}
    for _, id in ipairs(ids or {}) do
        local alertId = id
        deletes[#deletes + 1] = function()
            self.store.DeleteAlertKey(key, alertId)
            return true
        end
    end
    local ok, reason, mode = self:_commit({
        alerts = {},
        scopes = { { key = key, doc = doc } },
        deletes = deletes,
        onDone = function(done, why)
            if not done then self:_report(why) end
        end,
    })
    if mode == "queued" then return true end
    if not ok then self:_report(reason) end
    return ok == true
end

-- Destination alert keys, then the destination tree, then the source tree,
-- then each source key. A legacy side stays one PersistScope call, in this
-- call. Both sides split, and more than two commits, wait for later ticks.
---@param srcKey string
---@param srcDoc Watchdog.Bucket
---@param destKey string
---@param destDoc Watchdog.Bucket
---@param destEntries Watchdog.Entry[]
---@param srcIds integer[]
---@return boolean
function ScopeEdits:_transferStored(srcKey, srcDoc, destKey, destDoc, destEntries, srcIds)
    if self.store.ScopeStorage(destKey) ~= "split" or self.store.ScopeStorage(srcKey) ~= "split" then
        local ok, reason = self.store.TransferAlerts(srcKey, srcDoc, destKey, destDoc, destEntries, srcIds)
        if not ok then self:_report(reason) end
        return ok == true
    end
    local alerts = {}
    for _, entry in ipairs(destEntries or {}) do
        local alertId = entry.id
        alerts[#alerts + 1] = {
            key = destKey,
            id = alertId,
            run = function()
                local pending = self.store.FindById(destDoc, alertId)
                if pending == nil or pending.kind ~= "alert" then return true end
                return self.store.SaveAlert(destKey, pending)
            end,
        }
    end
    local deletes = {}
    for _, id in ipairs(srcIds or {}) do
        local alertId = id
        deletes[#deletes + 1] = function()
            self.store.DeleteAlertKey(srcKey, alertId)
            return true
        end
    end
    local ok, reason, mode = self:_commit({
        alerts = alerts,
        scopes = {
            { key = destKey, doc = destDoc },
            { key = srcKey, doc = srcDoc },
        },
        deletes = deletes,
        onDone = function(done, why)
            if not done then self:_report(why) end
        end,
    })
    if mode == "queued" then return true end
    if not ok then self:_report(reason) end
    return ok == true
end

-- Flips one Entry. A disabled Group does not flip child alert.enabled; firing
-- stops through the ancestor check, so this only releases visuals those children
-- already spawned. An Alert's own flag is what the runtime reads.
---@param scopeKey string
---@param id integer
---@return Watchdog.EditorResult
function ScopeEdits:ToggleEnabled(scopeKey, id)
    local doc, key = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave() end
    if self.store.ScopeStorage(key) == "unreadable" then return leave() end
    local entry = self.store.FindById(doc, id)
    if entry == nil then return leave() end
    local nextEnabled = not (entry.enabled ~= false)
    self.store.SetEnabled(doc, id, nextEnabled)
    -- A tree that does not fit uses the size dialog, every time. Any other
    -- failure stays the enable log line, and the new flag stays for the session.
    local ok, reason = self.store.SaveTree(key, doc)
    if ok ~= true and reason == "size" then
        self:_report(reason)
    end
    if entry.kind == "alert" then
        self.runtime:SetAlertEnabled(id, nextEnabled, key)
        local _, _, list = self:_bucket(scopeKey)
        if list ~= nil then
            for _, alert in ipairs(list) do
                if alert.id == id then alert.enabled = nextEnabled end
            end
        end
    elseif not nextEnabled then
        local alertIds = {}
        collectAlertIds(entry, alertIds)
        for _, alertId in ipairs(alertIds) do
            self.runtime:ReleaseAlertVisuals(alertId, key)
        end
    end
    return leave()
end

-- A failed save puts the previous name back so the Bucket and the runtime stay
-- on the last name that actually persisted. The Editor title changes only when
-- the renamed id is the open Alert; that decision is the returned result.
---@param scopeKey string
---@param id integer
---@param name string
---@param open { alertId: integer, scopeKey: string }|nil
---@return Watchdog.EditorResult
---@return boolean ok
function ScopeEdits:Rename(scopeKey, id, name, open)
    local doc, key, list = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave(), false end
    local entryBefore = self.store.FindById(doc, id)
    local oldName = entryBefore and entryBefore.name
    if entryBefore == nil or not self.store.SetName(doc, id, name) then return leave(), false end
    -- SetName drops client text tags. The runtime and the editor title use that stored name.
    local storedName = entryBefore.name
    if not self:_save(key, doc) then
        entryBefore.name = oldName
        return leave(), false
    end
    local entry = self.store.FindById(doc, id)
    if entry ~= nil and entry.kind == "alert" then
        self.runtime:RenameAlert(id, storedName, key)
        if list ~= nil then
            for _, alert in ipairs(list) do
                if alert.id == id then alert.name = storedName end
            end
        end
    end
    if open ~= nil and open.alertId == id and open.scopeKey == key then
        return { kind = "rename", name = storedName }, true
    end
    return leave(), true
end

---@param scopeKey string
---@param id integer
---@param open { alertId: integer, scopeKey: string }|nil
---@return Watchdog.EditorResult
function ScopeEdits:Delete(scopeKey, id, open)
    local doc, key, list = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave() end
    if self.store.ScopeStorage(key) == "unreadable" then return leave() end
    local entry = self.store.FindById(doc, id)
    if entry == nil then return leave() end
    local alertIds = {}
    collectAlertIds(entry, alertIds)
    local closing = self:_closing(entry, key, open)
    if closing then self:_flushOpen(open) end
    self.store.DeleteById(doc, id)
    -- Tree first. The alert keys are deleted only after that write succeeds.
    self:_removeStored(key, doc, alertIds)
    for _, alertId in ipairs(alertIds) do
        self.runtime:ReleaseAlertVisuals(alertId, key)
        self.runtime:RemoveAlert(alertId, key)
    end
    if list ~= nil then purgeAlertList(list, alertIds) end
    if closing then return { kind = "close" } end
    return leave()
end

---@param list Watchdog.RestoredAlert[]|nil
---@param id integer
---@param name string
---@param graph LibNodeGraph.Graph
---@param layout Watchdog.Layout
local function rememberAlert(list, id, name, graph, layout)
    if list == nil then return end
    list[#list + 1] = { id = id, name = name, graph = graph, layout = layout, enabled = true }
end

local function openEditor(scopeKey, alertId)
    return { kind = "open", scopeKey = scopeKey, alertId = alertId }
end

-- Empty graph, enabled, named "New Alert". Does not read the Preset library.
---@param scopeKey string
---@return Watchdog.EditorResult
---@return integer|nil id
function ScopeEdits:CreateFromScratch(scopeKey)
    local doc, key, list = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave(), nil end
    if self.store.ScopeStorage(key) == "unreadable" then return leave(), nil end
    local graph = LibNodeGraph.NewGraph(self.registry)
    local layout = {}
    local id = self.store.MintId(doc)
    local name = "New Alert"
    self.store.InsertEntry(doc, self.store.NewAlertEntry(id, name, graph, layout, true))
    -- FindById also returns the sibling list. A local keeps the entry alone.
    local entry = self.store.FindById(doc, id)
    self:_saveCreated(key, doc, { entry })
    rememberAlert(list, id, name, graph, layout)
    self.runtime:AddAlert(id, name, graph, true, key, self.store.FindById(doc, id))
    return openEditor(scopeKey, id), id
end

-- Records the Bucket's encoded text when the Editor opens, so a later autosave
-- can tell an untouched graph from a real edit. One open Alert at a time.
-- Opening starts the size warning over. Nothing about that warning is stored.
---@param scopeKey string
function ScopeEdits:NoteSaved(scopeKey)
    self._sizeWarned = false
    local doc = self:_bucket(scopeKey)
    if doc == nil then
        self._savedEncode = nil
        return
    end
    self._savedEncode = self.store.Encode(doc)
end

--- Closing the alert drops the size warning. The next open can show it again.
function ScopeEdits:NoteClosed()
    self._sizeWarned = false
end

-- Writes the open Alert's graph and Layout into its Bucket, and saves only when
-- that encoding differs from the last successful save. A create or import whose
-- tree write failed is not a successful save, so an unchanged close still writes
-- the tree. Hiding the shell and shutdown both call this; the caller decides when.
---@param scopeKey string
---@param alertId integer
---@param graph LibNodeGraph.Graph
---@param layout Watchdog.Layout|nil
---@return Watchdog.EditorResult
function ScopeEdits:Autosave(scopeKey, alertId, graph, layout)
    if scopeKey == nil or alertId == nil or graph == nil then return leave() end
    local doc, key = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave() end
    self.store.UpdateAlertGraph(doc, alertId, graph, layout)
    local encoded = self.store.Encode(doc)
    local treePending = self._pendingAlerts[key] ~= nil
    if (encoded == nil or encoded == self._savedEncode) and not treePending then
        -- Back to the last saved graph. The next oversize edit warns again.
        self._sizeWarned = false
        return leave()
    end
    if self:DiskBusy() then
        -- A batch already owns the disk. The queued step reads the entry
        -- when it runs, so this edit is what gets stored.
        self:_enqueueAlertRewrite(key, alertId)
        return leave()
    end
    local entry = self.store.FindById(doc, alertId)
    local ok, reason, treeFailed, queued
    if self._pendingAlerts[key] ~= nil and self.store.ScopeStorage(key) == "split" then
        -- The create or import stored the alert key and then failed the tree.
        -- This save writes that key again, then the tree that names it.
        ok, reason, treeFailed, queued = self:_writePending(key, doc, entry)
        if queued then return leave() end
    else
        ok, reason = self.store.SaveEditedAlert(key, doc, entry)
        if ok then self._pendingAlerts[key] = nil end
    end
    if ok then
        self._savedEncode = encoded
        self._sizeWarned = false
    elseif reason == "size" and treeFailed then
        -- A tree that does not fit warns on every failed save. The alert's
        -- own size warning stays once per open.
        self:_report(reason)
    elseif reason == "size" then
        if not self._sizeWarned then
            self._sizeWarned = true
            self:_report(reason)
        end
    else
        self:_report(reason)
    end
    return leave()
end

---@param scopeKey string
---@param id integer
---@param delta integer
---@return Watchdog.EditorResult
function ScopeEdits:ReorderSibling(scopeKey, id, delta)
    local doc, key = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave() end
    if not self.store.ReorderSibling(doc, id, delta) then return leave() end
    self:_save(key, doc)
    return leave()
end

---@param scopeKey string
---@param id integer
---@return Watchdog.EditorResult
function ScopeEdits:Lift(scopeKey, id)
    local doc, key = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave() end
    if not self.store.LiftEntry(doc, id) then return leave() end
    self:_save(key, doc)
    return leave()
end

---@param scopeKey string
---@return Watchdog.EditorResult
---@return integer|nil id
function ScopeEdits:CreateGroup(scopeKey)
    local doc, key = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave(), nil end
    -- An unreadable scope key stays as it is. Inserting first would leave
    -- "New Group" in the empty stand-in after the save refuses to overwrite it.
    if self.store.ScopeStorage(key) == "unreadable" then return leave(), nil end
    local id = self.store.MintId(doc)
    self.store.InsertEntry(doc, self.store.NewGroupEntry(id, "New Group", true, {}))
    self:_save(key, doc)
    return leave(), id
end

---@param entry Watchdog.Entry|nil
---@param key string
---@param open { alertId: integer, scopeKey: string, graph: LibNodeGraph.Graph|nil, layout: Watchdog.Layout|nil }|nil
---@return boolean
function ScopeEdits:_closing(entry, key, open)
    if entry == nil or open == nil or open.alertId == nil or open.scopeKey ~= key then
        return false
    end
    return subtreeContains(entry, open.alertId)
end

-- The Editor's unsaved graph has to land on the Entry before that Entry is
-- deleted or moved. main closes the Editor afterwards and must not navBack here.
---@param open { alertId: integer, scopeKey: string, graph: LibNodeGraph.Graph|nil, layout: Watchdog.Layout|nil }|nil
function ScopeEdits:_flushOpen(open)
    if open == nil or open.graph == nil or open.alertId == nil or open.scopeKey == nil then return end
    self:Autosave(open.scopeKey, open.alertId, open.graph, open.layout)
end

---@param scopeKey string
---@param ids integer[]
---@param open { alertId: integer, scopeKey: string, graph: LibNodeGraph.Graph|nil, layout: Watchdog.Layout|nil }|nil
---@return Watchdog.EditorResult
function ScopeEdits:BulkDelete(scopeKey, ids, open)
    local doc, key, list = self:_bucket(scopeKey)
    if doc == nil or key == nil or ids == nil then return leave() end
    if self.store.ScopeStorage(key) == "unreadable" then return leave() end
    local closing = false
    local removed = {}
    for _, id in ipairs(ids) do
        local entry = self.store.FindById(doc, id)
        if entry ~= nil then
            local alertIds = {}
            collectAlertIds(entry, alertIds)
            if self:_closing(entry, key, open) then
                if not closing then self:_flushOpen(open) end
                closing = true
            end
            self.store.DeleteById(doc, id)
            for _, alertId in ipairs(alertIds) do
                removed[#removed + 1] = alertId
                self.runtime:ReleaseAlertVisuals(alertId, key)
                self.runtime:RemoveAlert(alertId, key)
            end
            if list ~= nil then purgeAlertList(list, alertIds) end
        end
    end
    self:_removeStored(key, doc, removed)
    if closing then return { kind = "close" } end
    return leave()
end

---@param scopeKey string
---@param ids integer[]
---@return Watchdog.EditorResult
---@return integer|nil id
function ScopeEdits:BulkNewGroup(scopeKey, ids)
    local doc, key = self:_bucket(scopeKey)
    if doc == nil or key == nil or ids == nil or #ids == 0 then return leave(), nil end
    local newId = self.store.GroupSelected(doc, ids, "New Group")
    if newId == nil then return leave(), nil end
    self:_save(key, doc)
    return leave(), newId
end

---@param scopeKey string
---@param destScopeKey string
---@param ids integer[]
---@param open { alertId: integer, scopeKey: string, graph: LibNodeGraph.Graph|nil, layout: Watchdog.Layout|nil }|nil
---@return Watchdog.EditorResult
function ScopeEdits:BulkMove(scopeKey, destScopeKey, ids, open)
    local srcDoc, srcKey, srcList = self:_bucket(scopeKey)
    local destDoc, destKey, destList = self:_bucket(destScopeKey)
    if srcDoc == nil or destDoc == nil or srcKey == nil or destKey == nil or ids == nil then
        return leave()
    end
    if self.store.ScopeStorage(srcKey) == "unreadable" or self.store.ScopeStorage(destKey) == "unreadable" then
        return leave()
    end
    local closing = false
    local movedAny = false
    local sourceIds = {}
    local destEntries = {}
    for _, id in ipairs(ids) do
        local before = self.store.FindById(srcDoc, id)
        if before ~= nil then
            local alertIds = {}
            collectAlertIds(before, alertIds)
            local snapshots = {}
            if srcList ~= nil then
                for _, alertId in ipairs(alertIds) do
                    for _, alert in ipairs(srcList) do
                        if alert.id == alertId then
                            snapshots[#snapshots + 1] = alert
                            break
                        end
                    end
                end
            end
            if self:_closing(before, srcKey, open) then
                if not closing then self:_flushOpen(open) end
                closing = true
            end
            local moved = self.store.MoveEntryToBucket(srcDoc, destDoc, id)
            if moved ~= nil then
                movedAny = true
                for _, alertId in ipairs(alertIds) do
                    sourceIds[#sourceIds + 1] = alertId
                end
                if srcList ~= nil then purgeAlertList(srcList, alertIds) end
                local leaves = {}
                local function collectLeaves(entry)
                    if entry.kind == "alert" then
                        leaves[#leaves + 1] = entry
                    else
                        for _, child in ipairs(entry.children or {}) do collectLeaves(child) end
                    end
                end
                collectLeaves(moved)
                for _, leaf in ipairs(leaves) do
                    destEntries[#destEntries + 1] = leaf
                end
                for i, leaf in ipairs(leaves) do
                    local snap = snapshots[i]
                    if snap ~= nil then
                        self.runtime:RemoveAlert(snap.id, srcKey)
                        if destList ~= nil then
                            destList[#destList + 1] = {
                                id = leaf.id,
                                name = snap.name,
                                graph = snap.graph,
                                layout = snap.layout,
                                enabled = snap.enabled,
                            }
                        end
                        self.runtime:AddAlert(leaf.id, snap.name, snap.graph, snap.enabled ~= false, destKey, leaf)
                    end
                end
            end
        end
    end
    -- Destination keys, then the tree that names them, then the source tree,
    -- then the source keys. A failed write does not delete a graph the source
    -- tree still names.
    if movedAny then
        self:_transferStored(srcKey, srcDoc, destKey, destDoc, destEntries, sourceIds)
    end
    if closing then return { kind = "close" } end
    return leave()
end

---@param scopeKey string
---@param ids integer[]|nil
---@return Watchdog.EditorResult
---@return boolean ok
---@return string jsonOrErr
---@return integer|nil entryCount  # present when encode succeeded; the paste dialog records it
function ScopeEdits:ExportEntries(scopeKey, ids)
    local doc = self:_bucket(scopeKey)
    if doc == nil then return leave(), false, "no active scope" end
    local entries = {}
    if ids == nil then
        for _, entry in ipairs(doc.entries or {}) do
            entries[#entries + 1] = cloneEntry(entry)
        end
    else
        for _, id in ipairs(ids) do
            local entry = self.store.FindById(doc, id)
            if entry ~= nil then entries[#entries + 1] = cloneEntry(entry) end
        end
    end
    local ok, result = Export.Encode(entries)
    return leave(), ok, result, ok and #entries or nil
end

---@param scopeKey string
---@param text string
---@return Watchdog.EditorResult
---@return boolean ok
---@return Watchdog.ImportReport|string
function ScopeEdits:ImportJson(scopeKey, text)
    local doc, key, list = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave(), false, "no active scope" end
    local before = {}
    for _, leaf in ipairs(self.store.Leaves(doc)) do
        before[leaf.id] = true
    end
    if self.store.ScopeStorage(key) == "unreadable" then
        return leave(), false, "Could not save the import."
    end
    local ok, report = Export.Import(doc, text, { registry = self.registry })
    if not ok then
        return leave(), false, report
    end
    ---@cast report Watchdog.ImportReport
    local newLeaves = {}
    for _, leaf in ipairs(self.store.Leaves(doc)) do
        if not before[leaf.id] then
            newLeaves[#newLeaves + 1] = leaf
        end
    end
    local function arm()
        for _, alert in ipairs(report.live or {}) do
            if list ~= nil then
                list[#list + 1] = alert
            end
            self.runtime:AddAlert(alert.id, alert.name, alert.graph, alert.enabled ~= false, key, self.store.FindById(doc, alert.id))
        end
    end
    local saved, mode = self:_saveCreated(key, doc, newLeaves, function(savedOk, reason)
        if not savedOk then
            if self.onDiskSettled ~= nil then self.onDiskSettled(false) end
            self:_report(reason)
            return
        end
        arm()
        if self.onDiskSettled ~= nil then self.onDiskSettled(true, report) end
    end)
    if mode == "queued" then
        report.pending = true
        return leave(), true, report
    end
    if not saved then
        return leave(), false, "Could not save the import."
    end
    -- Import already deserialized. Arm the graphs it returned.
    arm()
    return leave(), true, report
end

-- Saves and arms the Alert the instantiate call inserted. A failed copy or a
-- failed bake returns the error and leaves the Bucket as that call left it.
---@param doc Watchdog.Bucket
---@param key string
---@param list Watchdog.RestoredAlert[]|nil
---@param entry Watchdog.Entry|nil
---@param graph LibNodeGraph.Graph|nil
---@param layout Watchdog.Layout|nil
---@param err string|nil
---@return Watchdog.EditorResult
---@return integer|nil id
---@return string|nil err
function ScopeEdits:_finishCreate(doc, key, list, entry, graph, layout, err)
    if entry == nil or graph == nil or layout == nil then
        return leave(), nil, err
    end
    if self.store.ScopeStorage(key) == "unreadable" then
        return leave(), nil, "This scope could not be read."
    end
    if not self:_saveCreated(key, doc, { entry }) then
        return leave(), nil, "Could not save the alert."
    end
    rememberAlert(list, entry.id, entry.name, graph, layout)
    self.runtime:AddAlert(entry.id, entry.name, graph, true, key, entry)
    return leave(), entry.id, nil
end

---@param scopeKey string
---@param presetId integer
---@param answers any[]|nil
---@return Watchdog.EditorResult
---@return integer|nil id
---@return string|nil err
function ScopeEdits:CreateFromPreset(scopeKey, presetId, answers)
    local doc, key, list = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave(), nil, "No scope to create the alert in." end
    if self.store.ScopeStorage(key) == "unreadable" then
        return leave(), nil, "This scope could not be read."
    end
    return self:_finishCreate(doc, key, list, PresetCopy.Instantiate(doc, presetId, self.registry, answers))
end

-- Same save and arm as a library Preset. The registry does not save the Bucket,
-- and the copy does not keep the author id.
---@param scopeKey string
---@param snapshot Watchdog.PackAlertPreset
---@param answers any[]|nil
---@return Watchdog.EditorResult
---@return integer|nil id
---@return string|nil err
function ScopeEdits:CreateFromAlertPreset(scopeKey, snapshot, answers)
    local doc, key, list = self:_bucket(scopeKey)
    if doc == nil or key == nil then return leave(), nil, "No scope to create the alert in." end
    if self.store.ScopeStorage(key) == "unreadable" then
        return leave(), nil, "This scope could not be read."
    end
    return self:_finishCreate(doc, key, list, PresetCopy.InstantiateSnapshot(doc, snapshot, self.registry, answers))
end

return ScopeEdits
