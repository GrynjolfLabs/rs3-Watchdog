-- manager.lua - Alert Manager: scope tabs + Entry tree (PrettyUI chrome, native tree Panel).
--
-- The row stack mounts inside a prettyui.SimpleView on mux:Content() so the list scrolls
-- while the tabs and toolbar stay put. PrettyUI chrome uses mux:Window():Add*. Row
-- name/actions/reorder use unmanaged *.new on the native row panel and forward the view's
-- wheel handler (Add* is what normally binds that). Tabs are strip-height only - a
-- full-height Tabs paints empty page content over the tree. Mid-session rebuild Destroys
-- managed widgets while the window stays alive (Layout.remove); Stop/Unmount only clears
-- Lua refs (mux window Destroy owns native teardown - Destroying Tabs or the SimpleView
-- then the window double-frees after Show).

local Theme = require("src/ui/theme")
local Text = require("src/text")
local Export = require("src/export")
local Dialog = require("src/ui/dialog")
local PrimaryButton = require("src/ui/primary_button")
local Confirm = require("src/ui/confirm")
local ImportExport = require("src/ui/import_export")
local ChatPermission = require("src/nodes/chat_permission")
local ChatPermissionNotice = require("src/ui/chat_permission_notice")

local DELETE_CONFIRM_TITLE = "CONFIRM DELETE"
local DELETE_CONFIRM_LABEL = "DELETE"
local TRACKING_HINT = "Grant the Tracking Access permission to enable saving alerts per character."
local TRACKING_HINT_GAP = 12
local TRACKING_HINT_Y = 7
local TRACKING_HINT_H = 32

local Manager = {}
Manager.__index = Manager

---@class Watchdog.ManagerScope
---@field key string                 # the Bucket key ("global" | "player_<tracking id>")
---@field label string               # tab text ("Global" | the character's display name)
---@field doc Watchdog.Bucket        # the Bucket document whose Entry tree renders under this tab

-- Collapsed groups omit descendants from this list (renderer has no collapse logic).
---@class Watchdog.ManagerRow
---@field id integer                  # the Entry id (the key a row-open reports back)
---@field name string                 # display text
---@field kind "alert"|"group"
---@field depth integer               # 0 at root; each nesting level adds one (→ Theme.MANAGER_ROW_INDENT px)
---@field childCount integer|nil      # group only: number of DIRECT children
---@field expanded boolean            # group only: whether its children are shown (false for alerts)
---@field enabled boolean             # the Entry's own enabled flag (drives the row enable Check)

--- Construction ---------------------------------------------------------------------------

---@class Watchdog.ManagerOpts
---@field scopes fun(): Watchdog.ManagerScope[]              # ordered scopes (Global first, character second)
---@field onOpenAlert fun(scopeKey: string, id: integer)    # nav callback for an alert row click
---@field onToggleEnabled fun(scopeKey: string, id: integer)|nil
---@field onRename fun(scopeKey: string, id: integer, name: string): boolean|nil
---@field onDelete fun(scopeKey: string, id: integer)|nil
---@field onReorderSibling fun(scopeKey: string, id: integer, delta: integer)|nil  # -1 up / +1 down
---@field onLift fun(scopeKey: string, id: integer)|nil
---@field onCreateAlert fun(scopeKey: string): integer|nil   # opens New alert; does not create by itself
---@field onCreateGroup fun(scopeKey: string): integer|nil   # returns the minted group id
---@field onBulkDelete fun(scopeKey: string, ids: integer[])|nil
---@field onBulkNewGroup fun(scopeKey: string, ids: integer[]): integer|nil  # returns new group id
---@field onBulkMove fun(scopeKey: string, destScopeKey: string, ids: integer[])|nil
---@field onExportEntries fun(scopeKey: string, ids: integer[]|nil): boolean, string  # nil ids = whole scope; err or json
---@field onImportJson fun(scopeKey: string, text: string): boolean, Watchdog.ImportReport|string
---@field onImportProgress (fun(): integer, integer)|nil  # done, total while a queued import saves
---@field diskMigration (fun(): boolean, integer, integer)|nil  # busy, finished jobs, jobs queued
---@field writeQueue (fun(): boolean, integer, integer)|nil  # busy, finished steps, steps queued
---@field windowParent fun(): any|nil  # parent Layer for Dialogs (mux.rootLayer - plugin-owned)

---@param opts Watchdog.ManagerOpts|nil
---@return table
function Manager.new(opts)
    local self = setmetatable({
        scopesProvider = (opts and opts.scopes) or function() return {} end,
        onOpenAlert = (opts and opts.onOpenAlert) or function() end,
        onToggleEnabled = opts and opts.onToggleEnabled,
        onRename = opts and opts.onRename,
        onDelete = opts and opts.onDelete,
        onReorderSibling = opts and opts.onReorderSibling,
        onLift = opts and opts.onLift,
        onCreateAlert = opts and opts.onCreateAlert,
        onCreateGroup = opts and opts.onCreateGroup,
        onBulkDelete = opts and opts.onBulkDelete,
        onBulkNewGroup = opts and opts.onBulkNewGroup,
        onBulkMove = opts and opts.onBulkMove,
        onExportEntries = opts and opts.onExportEntries,
        onImportJson = opts and opts.onImportJson,
        onImportProgress = opts and opts.onImportProgress,
        diskMigration = opts and opts.diskMigration,
        writeQueue = opts and opts.writeQueue,
        windowParent = opts and opts.windowParent,
        activeScope = nil,          -- nil ⇒ first scope (Global)
        moveMode = false,
        expanded = {},              -- expanded[scopeKey][id]; absent ⇒ collapsed
        expandVersion = 0,
        mutateVersion = 0,
        selected = {},              -- selected[id] = true; antichain after every toggle
        selectVersion = 0,
        lastSelectId = nil,         -- Shift-click range anchor over VisibleRows()
        visible = false,
        window = {
            w = Theme.WINDOW_W, h = Theme.WINDOW_H,
        },
        contentParent = nil,
        layoutHost = nil,           -- prettyui.Window (Add* / Layout.manage)
        tabs = nil,
        tabsScopeSig = nil,
        treePanel = nil,
        headerPanel = nil,          -- column titles; sibling above the scroll view
        treeView = nil,             -- prettyui.SimpleView wrapping the row stack
        treeTop = 0,                -- content-local Y of the scroll view
        bulkBarButtons = {},
        toolbarButtons = {},
        rowSpriteButtons = {},      -- PrettyUI row controls (tooltips parent to overlay)
        rowTooltipHosts = {},       -- native row Panels with a PrettyUI tooltip context
        lastSignature = nil,
        migrationLabel = nil,
        migrationSlider = nil,
    }, Manager)
    return self
end

local DISK_MIGRATION_MESSAGE = "Alerts are being moved."
local WRITE_QUEUE_MESSAGE = "Alerts are being saved."

-- busy, finished, total from a host callback. A missing or throwing
-- callback is idle, so a bad host cannot freeze the manager.
---@param callback (fun(): boolean, integer, integer)|nil
---@return boolean busy
---@return integer done
---@return integer total
local function busyProgress(callback)
    if callback == nil then return false, 0, 0 end
    local ok, busy, done, total = pcall(callback)
    if not ok then return false, 0, 0 end
    return busy == true, tonumber(done) or 0, tonumber(total) or 0
end

---@return boolean busy
---@return integer done
---@return integer total
function Manager:_diskMigrationState()
    return busyProgress(self.diskMigration)
end

---@return boolean busy
---@return integer done
---@return integer total
function Manager:_writeQueueState()
    return busyProgress(self.writeQueue)
end

---@return boolean
function Manager:ActionsBlocked()
    local migrating = self:_diskMigrationState()
    if migrating then return true end
    local queued = self:_writeQueueState()
    return queued
end

-- Nil when the copy and the write queue are idle. The manager shows this
-- line and a disabled slider. Disk migration counts finished jobs over jobs
-- queued. A later bulk delete or move counts write-queue steps.
---@return string|nil message
---@return integer|nil done
---@return integer|nil total
function Manager:ProgressNotice()
    local migrating, jobsDone, jobsTotal = self:_diskMigrationState()
    if migrating then
        return DISK_MIGRATION_MESSAGE, jobsDone, jobsTotal
    end
    -- Import already shows progress on the paste dialog.
    if ImportExport.saving() then return nil end
    local queued, stepsDone, stepsTotal = self:_writeQueueState()
    if not queued then return nil end
    return WRITE_QUEUE_MESSAGE, stepsDone, stepsTotal
end

--- Pure logic: scopes ---------------------------------------------------------------------

function Manager:ToggleMoveMode()
    if self:ActionsBlocked() then return end
    self.moveMode = not self.moveMode
    self:ClearSelection()
end
---@return Watchdog.ManagerScope[]
function Manager:ScopeList()
    local ok, scopes = pcall(self.scopesProvider)
    if ok and type(scopes) == "table" then return scopes end
    return {}
end

-- Stale `activeScope` (logged-out character) falls back to the first scope.
---@return Watchdog.ManagerScope|nil
function Manager:ActiveScope()
    local scopes = self:ScopeList()
    if #scopes == 0 then return nil end
    if self.activeScope ~= nil then
        for _, scope in ipairs(scopes) do
            if scope.key == self.activeScope then return scope end
        end
    end
    return scopes[1]
end

---@return string|nil
function Manager:ActiveScopeKey()
    local scope = self:ActiveScope()
    return scope and scope.key or nil
end

---@param key string
function Manager:SetActiveScope(key)
    if self:ActionsBlocked() then return end
    self.moveMode = false
    self.activeScope = key
    self:ClearSelection()
end

--- Pure logic: expand/collapse ------------------------------------------------------------

-- No session flag means collapsed. A group already in the bucket (load, import) stays
-- closed until the user opens it. CreateGroup / BulkNewGroup set the flag so a group
-- made this session starts open. The flag is session UI only and is not saved.
---@param scopeKey string
---@param id integer
---@return boolean
function Manager:IsExpanded(scopeKey, id)
    local perScope = self.expanded[scopeKey]
    if perScope == nil or perScope[id] == nil then return false end
    return perScope[id]
end

---@param scopeKey string
---@param id integer
---@param expanded boolean
function Manager:_setExpanded(scopeKey, id, expanded)
    local perScope = self.expanded[scopeKey]
    if perScope == nil then
        perScope = {}
        self.expanded[scopeKey] = perScope
    end
    perScope[id] = expanded
    self.expandVersion = self.expandVersion + 1
end

local function entryContainsId(entries, ancestorId, maybeDescendant)
    local function find(list)
        for _, e in ipairs(list or {}) do
            if e.id == ancestorId then return e end
            if e.children ~= nil then
                local found = find(e.children)
                if found ~= nil then return found end
            end
        end
        return nil
    end
    local root = find(entries)
    if root == nil then return false end
    if root.id == maybeDescendant then return true end
    local function walk(children)
        for _, c in ipairs(children or {}) do
            if c.id == maybeDescendant then return true end
            if c.children ~= nil and walk(c.children) then return true end
        end
        return false
    end
    return walk(root.children)
end

-- Collapse is session UI only (not persisted). Drops nested selection when collapsing.
---@param scopeKey string
---@param id integer
function Manager:ToggleExpand(scopeKey, id)
    if self:ActionsBlocked() then return end
    local perScope = self.expanded[scopeKey]
    if perScope == nil then
        perScope = {}
        self.expanded[scopeKey] = perScope
    end
    local nowExpanded = not self:IsExpanded(scopeKey, id)
    perScope[id] = nowExpanded
    self.expandVersion = self.expandVersion + 1
    if not nowExpanded then
        -- Collapse: drop selection inside the group (the group row itself stays visible).
        local scope = self:ActiveScope()
        local entries = scope and (scope.doc or {}).entries or nil
        local changed = false
        for selId, _ in pairs(self.selected) do
            if selId ~= id and entryContainsId(entries, id, selId) then
                self.selected[selId] = nil
                changed = true
            end
        end
        if changed then
            self.selectVersion = self.selectVersion + 1
        end
    end
end

--- Pure logic: tree flattening ------------------------------------------------------------

-- Collapsed group: own row only, no subtree.
---@param self table
---@param entries Watchdog.Entry[]|nil
---@param scopeKey string
---@param depth integer
---@param out Watchdog.ManagerRow[]
local function flatten(self, entries, scopeKey, depth, out, parentEnabled)
    for _, e in ipairs(entries or {}) do
        local isGroup = e.kind == "group"
        local expanded = isGroup and self:IsExpanded(scopeKey, e.id) or false
        out[#out + 1] = {
            id = e.id,
            name = e.name or "",
            kind = e.kind,
            depth = depth,
            childCount = isGroup and #(e.children or {}) or nil,
            expanded = expanded,
            enabled = e.enabled ~= false,
            pausedByGroup = parentEnabled == false,
        }
        if isGroup and expanded then
            flatten(self, e.children, scopeKey, depth + 1, out, parentEnabled ~= false and e.enabled ~= false)
        end
    end
    return out
end

---@return Watchdog.ManagerRow[]
function Manager:VisibleRows()
    local scope = self:ActiveScope()
    if scope == nil then return {} end
    return flatten(self, (scope.doc or {}).entries, scope.key, 0, {})
end

-- `scopeKey` from press time so a tab switch cannot retarget the row.
---@param scopeKey string
---@param row Watchdog.ManagerRow
function Manager:_activateRow(scopeKey, row)
    if self:ActionsBlocked() then return end
    if row.kind == "group" then
        self:ToggleExpand(scopeKey, row.id)
    elseif row.kind == "alert" then
        pcall(self.onOpenAlert, scopeKey, row.id)
    end
end

--- Pure logic: row editing ----------------------------------------------------------------
-- Host callbacks; bump mutateVersion even when root count is unchanged (enable/rename).

local function bumpMutate(self)
    self.mutateVersion = self.mutateVersion + 1
end

---@param id integer
function Manager:ToggleEnabled(id)
    if self:ActionsBlocked() then return end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onToggleEnabled == nil then return end
    pcall(self.onToggleEnabled, scopeKey, id)
    bumpMutate(self)
end

---@param id integer
---@param name string
---@return boolean
function Manager:Rename(id, name)
    if self:ActionsBlocked() then return false end
    local scopeKey = self:ActiveScopeKey()
    name = Text.StripTags(name)
    if scopeKey == nil or self.onRename == nil or name == "" then return false end
    local called, hostOk = pcall(self.onRename, scopeKey, id, name)
    if not called or hostOk == false then return false end
    bumpMutate(self)
    return true
end

-- Committed delete; confirm UI is the caller's job.
---@param id integer
function Manager:Delete(id)
    if self:ActionsBlocked() then return end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onDelete == nil then return end
    pcall(self.onDelete, scopeKey, id)
    bumpMutate(self)
end

---@param entries Watchdog.Entry[]|nil
---@param id integer
---@param parent Watchdog.Entry|nil
---@return Watchdog.Entry|nil entry
---@return Watchdog.Entry[]|nil siblings
---@return integer|nil index
---@return Watchdog.Entry|nil parent
local function findInTree(entries, id, parent)
    for i, e in ipairs(entries or {}) do
        if e.id == id then return e, entries, i, parent end
        if e.children ~= nil then
            local found, siblings, index, p = findInTree(e.children, id, e)
            if found ~= nil then return found, siblings, index, p end
        end
    end
    return nil, nil, nil, nil
end

---@param id integer
---@return boolean canUp
---@return boolean canDown
---@return boolean canLift
function Manager:RowMoveCaps(id)
    local scope = self:ActiveScope()
    if scope == nil or scope.doc == nil then return false, false, false end
    local entry, siblings, index, parent = findInTree(scope.doc.entries, id, nil)
    if entry == nil or siblings == nil or index == nil then return false, false, false end
    return index > 1, index < #siblings, parent ~= nil
end

---@param id integer
---@param delta integer
function Manager:ReorderSibling(id, delta)
    if self:ActionsBlocked() then return end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onReorderSibling == nil then return end
    pcall(self.onReorderSibling, scopeKey, id, delta)
    bumpMutate(self)
end

---@param id integer
function Manager:Lift(id)
    if self:ActionsBlocked() then return end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onLift == nil then return end
    pcall(self.onLift, scopeKey, id)
    bumpMutate(self)
end

---@return integer|nil
function Manager:CreateAlert()
    if self:ActionsBlocked() then return nil end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onCreateAlert == nil then return nil end
    local ok, id = pcall(self.onCreateAlert, scopeKey)
    bumpMutate(self)
    if ok and type(id) == "number" then return id end
    return nil
end

---@return integer|nil
function Manager:CreateGroup()
    if self:ActionsBlocked() then return nil end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onCreateGroup == nil then return nil end
    local ok, id = pcall(self.onCreateGroup, scopeKey)
    bumpMutate(self)
    if ok and type(id) == "number" then
        self:_setExpanded(scopeKey, id, true)
        return id
    end
    return nil
end

--- Pure logic: multi-select ---------------------------------------------------------------
-- Selection is `id → true`, normalized to a group-as-unit antichain (no descendant also selected).

local function bumpSelect(self)
    self.selectVersion = self.selectVersion + 1
end

---@param entries Watchdog.Entry[]|nil
---@param id integer
---@return integer[]
local function ancestorIdsOf(entries, id)
    local function rec(list, acc)
        for _, entry in ipairs(list or {}) do
            if entry.id == id then return acc end
            if entry.children ~= nil then
                acc[#acc + 1] = entry.id
                local found = rec(entry.children, acc)
                if found ~= nil then return found end
                acc[#acc] = nil
            end
        end
        return nil
    end
    return rec(entries, {}) or {}
end

function Manager:NormalizeSelection()
    local scope = self:ActiveScope()
    local entries = scope and (scope.doc or {}).entries or nil
    local drop = {}
    for selId, _ in pairs(self.selected) do
        for _, anc in ipairs(ancestorIdsOf(entries, selId)) do
            if self.selected[anc] then
                drop[selId] = true
                break
            end
        end
    end
    for id, _ in pairs(drop) do
        self.selected[id] = nil
    end
end

function Manager:ClearSelection()
    local any = false
    for _ in pairs(self.selected) do any = true break end
    self.selected = {}
    self.lastSelectId = nil
    if any then bumpSelect(self) end
end

---@return boolean
function Manager:HasSelection()
    for _ in pairs(self.selected) do return true end
    return false
end

---@return integer[]
function Manager:SelectedIds()
    local out = {}
    for _, row in ipairs(self:VisibleRows()) do
        if self.selected[row.id] then out[#out + 1] = row.id end
    end
    return out
end

---@param id integer
---@param shift boolean|nil
function Manager:ToggleSelection(id, shift)
    if self:ActionsBlocked() then return end
    self.moveMode = false
    if shift and self.lastSelectId ~= nil then
        local rows = self:VisibleRows()
        local a, b
        for i, row in ipairs(rows) do
            if row.id == self.lastSelectId then a = i end
            if row.id == id then b = i end
        end
        if a ~= nil and b ~= nil then
            local lo, hi = math.min(a, b), math.max(a, b)
            for i = lo, hi do
                self.selected[rows[i].id] = true
            end
        else
            -- Anchor or target not visible: fall back to a plain add.
            self.selected[id] = true
        end
    else
        if self.selected[id] then
            self.selected[id] = nil
        else
            self.selected[id] = true
        end
    end
    self.lastSelectId = id
    self:NormalizeSelection()
    bumpSelect(self)
end

---@param ids integer[]|nil
function Manager:BulkDelete(ids)
    if self:ActionsBlocked() then return end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onBulkDelete == nil then return end
    ids = ids or self:SelectedIds()
    if #ids == 0 then return end
    pcall(self.onBulkDelete, scopeKey, ids)
    self:ClearSelection()
    bumpMutate(self)
end

---@param ids integer[]|nil
---@return integer|nil
function Manager:BulkNewGroup(ids)
    if self:ActionsBlocked() then return nil end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onBulkNewGroup == nil then return nil end
    ids = ids or self:SelectedIds()
    if #ids == 0 then return nil end
    local ok, newId = pcall(self.onBulkNewGroup, scopeKey, ids)
    bumpMutate(self)
    self:ClearSelection()
    if ok and type(newId) == "number" then
        self:_setExpanded(scopeKey, newId, true)
        return newId
    end
    return nil
end

---@param destScopeKey string
---@param ids integer[]|nil
function Manager:BulkMove(destScopeKey, ids)
    if self:ActionsBlocked() then return end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onBulkMove == nil then return end
    ids = ids or self:SelectedIds()
    if #ids == 0 then return end
    pcall(self.onBulkMove, scopeKey, destScopeKey, ids)
    self:ClearSelection()
    bumpMutate(self)
end

---@param ids integer[]|nil
function Manager:BulkExport(ids)
    if self:ActionsBlocked() then return end
    ids = ids or self:SelectedIds()
    if #ids == 0 then return end
    -- Keep selection across export.
    self:_runExport(ids)
end

function Manager:ExportScope()
    if self:ActionsBlocked() then return end
    self:_runExport(nil)
end

---@param id integer
function Manager:ExportRow(id)
    if self:ActionsBlocked() then return end
    if type(id) ~= "number" then return end
    self:_runExport({ id })
end

---@param ids integer[]|nil  # nil ⇒ whole active scope
function Manager:_runExport(ids)
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onExportEntries == nil then return end
    local parent = self:_dialogParent()
    if parent == nil then return end
    local okCall, ok, result, count = pcall(function()
        return self.onExportEntries(scopeKey, ids)
    end)
    if not okCall then return end
    if ok then
        ImportExport.mountExport(parent, {
            text = result,
            entryCount = count,
            message = "Select all and copy (Ctrl+A / Ctrl+C).",
            maxLength = Export.MAX_BYTES,
        })
    else
        ImportExport.noteTransfer("export", false, tostring(result))
        Dialog.mount(parent, {
            title = "Export alerts",
            content = function(win)
                win:AddText(tostring(result))
            end,
            actions = { { label = "Close" } },
        })
    end
end

function Manager:OpenImport()
    if self:ActionsBlocked() then return end
    local parent = self:_dialogParent()
    if parent == nil then return end
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil or self.onImportJson == nil then return end
    ImportExport.mountImport(parent, {
        message = "Paste the export you copied from Watchdog.",
        maxLength = Export.MAX_BYTES,
        onImport = function(text)
            local okCall, ok, report = pcall(function()
                return self.onImportJson(scopeKey, text)
            end)
            if not okCall then return false, ok end
            if not ok then return false, report end
            if type(report) == "table" and report.pending == true then
                return true, report
            end
            bumpMutate(self)
            self:_rebuild()
            return true, report
        end,
        progress = self.onImportProgress,
    })
end

function Manager:RefreshImportProgress()
    ImportExport.refreshProgress()
end

---@return any|nil
function Manager:_dialogParent()
    if self.windowParent == nil then return nil end
    local ok, p = pcall(self.windowParent)
    if ok then return p end
    return nil
end

function Manager:DismissDialogs()
    Dialog.dismissAll(self:_dialogParent())
    ImportExport.clearProgress()
end

-- The import click returned before the keys were committed. The logic tick
-- that finishes the batch lands here: close the paste dialog, then show the list.
---@param report table|nil
function Manager:FinishImport(report)
    self:DismissDialogs()
    bumpMutate(self)
    self:_rebuild()
    local detail = (type(report) == "table" and report.message) or "ok"
    ImportExport.noteTransfer("import", true, detail)
    if type(report) == "table" and report.hasChatNode == true and not ChatPermission.Granted() then
        local parent = self:_dialogParent()
        if parent ~= nil then
            ChatPermissionNotice.mount(parent, "This import includes a Game Message or Player Chat node.")
        end
    end
end

--- Rebuild signature ----------------------------------------------------------------------

---@return string
function Manager:_signature()
    local parts = {
        self:ActiveScopeKey() or "-",
        tostring(self.expandVersion),
        tostring(self.mutateVersion),
        tostring(self.selectVersion),
        tostring(self:ActionsBlocked()),
    }
    local _, done, total = self:ProgressNotice()
    parts[#parts + 1] = tostring(done or 0) .. "/" .. tostring(total or 0)
    for _, scope in ipairs(self:ScopeList()) do
        local entries = (scope.doc or {}).entries or {}
        parts[#parts + 1] = scope.key .. ":" .. (scope.label or "") .. ":" .. tostring(#entries)
    end
    return table.concat(parts, "|")
end

--- Client view: rows glyphs ---------------------------------------------------------------

---@param row Watchdog.ManagerRow
---@return string
function Manager:RowLabel(row)
    if row.kind == "group" then
        local chevron = row.expanded and "v" or ">"
        return chevron .. "   " .. row.name .. "  (" .. tostring(row.childCount or 0) .. " items)"
    end
    return row.name .. (row.pausedByGroup and "  — paused by group" or "")
end

--- Client view: mount / render (client-only, pcall-guarded) -------------------------------

---@param parent ui.ComponentCollection|nil
---@return number, number
local function contentSize(parent)
    local w, h = Theme.WINDOW_W, Theme.WINDOW_H
    if parent ~= nil then
        pcall(function()
            if parent.width and parent.width > 0 then w = parent.width end
            if parent.height and parent.height > 0 then h = parent.height end
        end)
    end
    return w, h
end

---@param comp ui.Component|nil
---@param visible boolean
local function setChildVisible(comp, visible)
    if comp == nil then return end
    pcall(function()
        comp.hidden = not visible
        comp.enabled = visible
    end)
end

-- Hiding the root does not hide the scrollbar thumb. Refresh asks Scroll.isVisible,
-- which _ensureTreeView points at this manager, so a window overlay sync cannot
-- put the thumb back while the manager surface is hidden.
---@param view any|nil
---@param visible boolean
local function syncTreeViewVisibility(view, visible)
    if view == nil then return end
    setChildVisible(view.root, visible)
    if view.Refresh ~= nil then
        pcall(function() view:Refresh() end)
    end
end

---@param comp any|nil
---@param handler (fun(component: any, delta: number): boolean)|nil
local function bindWheel(comp, handler)
    if comp == nil or handler == nil or ui == nil or ui.Hook == nil or ui.Hook.ONSCROLLWHEEL == nil then
        return
    end
    pcall(function() comp:Subscribe(ui.Hook.ONSCROLLWHEEL, handler) end)
end

---@param comp any
---@return any
local function componentRoot(comp)
    if comp == nil then return nil end
    if type(comp) == "table" and comp.root ~= nil then return comp.root end
    return comp
end

-- Recreate Tabs on login/logout (key+label); keep them across expand/enable/rename rebuilds.
---@return string
function Manager:_scopeTabsSignature()
    local parts = {}
    for _, scope in ipairs(self:ScopeList()) do
        parts[#parts + 1] = (scope.key or "") .. ":" .. (scope.label or "")
    end
    return table.concat(parts, "|")
end

---@return integer
function Manager:_activeScopeIndex()
    local activeKey = self:ActiveScopeKey()
    for i, scope in ipairs(self:ScopeList()) do
        if scope.key == activeKey then return i end
    end
    return 1
end

function Manager:_destroyToolbar()
    for _, b in ipairs(self.toolbarButtons) do
        pcall(function() b:Destroy() end)
    end
    self.toolbarButtons = {}
end

function Manager:_destroyBulkBar()
    for _, b in ipairs(self.bulkBarButtons) do
        pcall(function() b:Destroy() end)
    end
    self.bulkBarButtons = {}
end

-- Overlay-parented PrettyUI tooltips outlive the row Sprite; Hide on tuck-away, unbind
-- before tree Destroy so a hovered tip does not stick (same pattern as the Editor toolbar).
function Manager:_hideRowTooltips()
    for _, btn in ipairs(self.rowSpriteButtons or {}) do
        pcall(function()
            if btn.tooltip ~= nil and btn.tooltip.Hide ~= nil then btn.tooltip:Hide() end
            btn.hovered = false
            btn.pressed = false
            if btn._UpdateState ~= nil then btn:_UpdateState() end
        end)
    end
end

local function hideBoundTooltip(btn)
    if btn == nil then return end
    pcall(function()
        if btn.tooltip ~= nil and btn.tooltip.Hide ~= nil then btn.tooltip:Hide() end
        btn.hovered = false
        btn.pressed = false
        if btn._UpdateState ~= nil then btn:_UpdateState() end
    end)
end

-- F8/Close does not call SetVisible(false); mux notifies OnShellHide instead.
function Manager:OnShellHide()
    self:_hideRowTooltips()
    for _, b in ipairs(self.toolbarButtons or {}) do hideBoundTooltip(b) end
    for _, b in ipairs(self.bulkBarButtons or {}) do hideBoundTooltip(b) end
    self:DismissDialogs()
end

function Manager:_releaseRowTooltips()
    self:_hideRowTooltips()
    if prettyui ~= nil and prettyui.Tooltip ~= nil then
        for _, btn in ipairs(self.rowSpriteButtons) do
            pcall(function()
                if btn.kind == "checkbox" then btn:Destroy()
                else prettyui.Tooltip.unbind(btn) end
            end)
        end
        for _, host in ipairs(self.rowTooltipHosts) do
            pcall(function() prettyui.Tooltip.unregisterContext(host) end)
        end
    end
    self.rowSpriteButtons = {}
    self.rowTooltipHosts = {}
end

-- Native row Panels are not PrettyUI content, so SpriteButton tooltips would clip inside
-- the row. Register a context that parents tips to the Window overlay and maps
-- sprite coords through tree + row.
---@param rowPanel ui.ComponentCollection
function Manager:_bindRowTooltipContext(rowPanel)
    local Tooltip = prettyui and prettyui.Tooltip
    if Tooltip == nil or Tooltip.registerContext == nil or rowPanel == nil then return end
    local content = self.layoutHost and self.layoutHost.content
    if content == nil then return end
    local parentCtx = Tooltip.getContext(content)
    local tooltipParent = (parentCtx and parentCtx.parent) or content
    local tree = self.treePanel
    local view = self.treeView
    local ok = pcall(function()
        Tooltip.registerContext(rowPanel, tooltipParent, function(target)
            local rx, ry = rowPanel.x or 0, rowPanel.y or 0
            local ox, oy = 0, 0
            -- The row panel sits in the scrolled content. Map through the view so a
            -- scrolled row's tip tracks the button, not its unscrolled layout y.
            if view ~= nil and view._AbsolutePosition ~= nil then
                ox, oy = view:_AbsolutePosition()
            elseif parentCtx ~= nil and type(parentCtx.position) == "function" and tree ~= nil then
                ox, oy = parentCtx.position(tree)
            else
                ox = tree and tree.x or 0
                oy = tree and tree.y or 0
            end
            local scrollY = view and view.scrollY or 0
            return (ox or 0) + rx + (target.x or 0), (oy or 0) + ry + (target.y or 0) - scrollY
        end, parentCtx)
    end)
    if ok then
        self.rowTooltipHosts[#self.rowTooltipHosts + 1] = rowPanel
    end
end

-- Destroy the tree panel only - not each row SpriteButton then the parent.
function Manager:_destroyTree()
    self:_releaseRowTooltips()
    if self.treePanel ~= nil then
        pcall(function() self.treePanel:Destroy() end)
        self.treePanel = nil
    end
    if self.headerPanel ~= nil then
        pcall(function() self.headerPanel:Destroy() end)
        self.headerPanel = nil
    end
end

-- Live rebuild only - not Unmount/Stop (must not Destroy before mux window Destroy).
function Manager:_destroyTabs()
    self:_destroyToolbar()
    self:_destroyBulkBar()
    self:_destroyTree()
    if self.tabs ~= nil then
        pcall(function() self.tabs:Destroy() end)
        self.tabs = nil
    end
    self.tabsScopeSig = nil
end

local function trackingGranted()
    if Plugin == nil or PluginPermissions == nil then return false end
    return Plugin.HasPermission(PluginPermissions.trackingAccess) == true
end

-- Tab 1 is All characters. hit.x is inside the tabs root.
local function allCharactersTabRight(tabs)
    if tabs == nil or tabs.GetTab == nil then return nil end
    local tab = tabs:GetTab(1)
    if tab == nil or tab.width == nil then return nil end
    local hitX = (tab.hit and tab.hit.x) or 0
    local rootX = (tabs.root and tabs.root.x) or 0
    return rootX + hitX + tab.width
end

function Manager:_destroyTrackingHint()
    local hint = self.trackingHint
    self.trackingHint = nil
    self.trackingHintParent = nil
    if hint == nil then return end
    pcall(function() hint:Destroy() end)
end

-- Sibling of the tabs root. Hover raises the strip divider over a child of that root.
function Manager:_syncTrackingHint()
    if trackingGranted() then
        self:_destroyTrackingHint()
        return
    end
    local tabs = self.tabs
    local right = allCharactersTabRight(tabs)
    local parent = tabs and tabs.parent
    if right == nil or parent == nil or ui == nil or ui.Text == nil then
        return
    end
    if self.trackingHint ~= nil and self.trackingHintParent ~= parent then
        self:_destroyTrackingHint()
    end
    local hint = self.trackingHint
    if hint == nil then
        local created
        local ok = pcall(function() created = ui.Text.new(parent) end)
        if not ok or created == nil then return end
        hint = created
        self.trackingHint = hint
        self.trackingHintParent = parent
    end
    local x = right + TRACKING_HINT_GAP
    local y = ((tabs.root and tabs.root.y) or 0) + TRACKING_HINT_Y
    pcall(function()
        hint:SetPos(x, y)
        hint:SetSize(-(x + 8), TRACKING_HINT_H, 1)
        hint.content = TRACKING_HINT
        hint.clickthrough = true
        hint.isShadowed = true
        hint.maxLines = 1
        hint.hidden = not self.visible
        hint.enabled = self.visible
        if id ~= nil and id.Font ~= nil then
            hint.font = id.Font.MUSEO_SANS_15PT_REGULAR
        end
        local c = Theme.COL_PALETTE_TEXT
        local function ch(v) return math.floor((v or 1) * 255 + 0.5) end
        local rgb = ch(c[1]) * 0x1000000 + ch(c[2]) * 0x10000 + ch(c[3]) * 0x100 + ch(c[4])
        hint.rgb = rgb
        hint.rgba = rgb
        if ui.AlignMode ~= nil then
            hint.alignHorizontal = ui.AlignMode.TOPLEFT
            hint.alignVertical = ui.AlignMode.CENTRE
        end
        hint:MoveToFront()
    end)
end

-- Recreate on key/label change; otherwise SetActive without notify (avoids rebuild re-entrancy).
---@return boolean
function Manager:_ensureTabs()
    if self.layoutHost == nil or self.layoutHost.AddTabs == nil then
        return false
    end
    local scopes = self:ScopeList()
    if #scopes == 0 then
        self:_destroyTabs()
        return false
    end
    local sig = self:_scopeTabsSignature()
    if self.tabs ~= nil and self.tabsScopeSig == sig then
        local idx = self:_activeScopeIndex()
        pcall(function() self.tabs:SetActive(idx, false) end)
        return true
    end

    self:_destroyTabs()
    local entries = {}
    for _, scope in ipairs(scopes) do
        entries[#entries + 1] = {
            text = scope.label or scope.key,
            value = scope.key,
            tooltip = scope.key == "global" and "Alerts will run for all characters"
                or "Alerts will only run for this character",
        }
    end
    local activeIndex = self:_activeScopeIndex()
    local tabs
    local ok, err = pcall(function()
        -- Height = tab strip only. A full-height Tabs root paints an empty page over the
        -- sibling tree Panel and hides every row (MoveToFront is not enough against that).
        -- AddTabs → Layout.manage (safe on poff); Tabs.new under content Layer is not.
        tabs = self.layoutHost:AddTabs(entries, {
            x = 0,
            y = 0,
            width = 0,
            widthAnchor = 1.0,
            height = Theme.MANAGER_TAB_BASELINE + 1,
            scrollable = false,
            activeIndex = activeIndex,
            onChange = function(_, _index, value, _page)
                self:SetActiveScope(value)
                self:_rebuild()
            end,
        })
    end)
    if not ok or tabs == nil then
        if log ~= nil then log("Watchdog: prettyui.Tabs Mount failed") end
        return false
    end
    self.tabs = tabs
    self.tabsScopeSig = sig
    self:_syncBlockedTabs()
    return true
end

-- Tabs:SetDisabled(index, disabled) is per tab. Disable the inactive tabs
-- first so disabling the active tab does not jump to another still-enabled tab.
---@return nil
function Manager:_syncBlockedTabs()
    if self.tabs == nil or self.tabs.SetDisabled == nil then return end
    local blocked = self:ActionsBlocked()
    local scopes = self:ScopeList()
    local active = self:_activeScopeIndex()
    for i = 1, #scopes do
        if i ~= active then
            pcall(function() self.tabs:SetDisabled(i, blocked) end)
        end
    end
    if active ~= nil then
        pcall(function() self.tabs:SetDisabled(active, blocked) end)
    end
end

-- One view for the life of the mount. Rebuilding rows must not jump the scrollbar
-- back to the top, and Unmount must not Destroy it (the window Destroy owns that).
---@param x number
---@param y number
---@param w number
---@param h number
---@return any|nil
function Manager:_ensureTreeView(x, y, w, h)
    if prettyui == nil or prettyui.SimpleView == nil then
        if log ~= nil then log("Watchdog: prettyui.SimpleView unavailable, Manager tree aborted") end
        return nil
    end
    if self.treeView ~= nil then
        pcall(function()
            self.treeView.root:SetPos(x, y)
            self.treeView:SetSize(w, h)
        end)
        return self.treeView
    end
    local view
    local ok = pcall(function()
        view = prettyui.SimpleView.new(self.contentParent, {
            x = x,
            y = y,
            width = w,
            height = h,
        })
    end)
    if not ok or view == nil then
        if log ~= nil then log("Watchdog: prettyui.SimpleView Mount failed") end
        return nil
    end
    -- Window overlay sync asks the scroll core whether the thumb should show.
    -- Tie that to the manager surface so the thumb does not sit on the editor.
    view.isVisible = function()
        return self.visible
    end
    if view.Refresh ~= nil then
        pcall(function() view:Refresh() end)
    end
    self.treeView = view
    return view
end

---@param contentParent ui.ComponentCollection
---@param layoutHost any  # prettyui.Window (Add* host); required for PrettyUI chrome
function Manager:Mount(contentParent, layoutHost)
    if ui == nil or ui.Panel == nil then
        if log ~= nil then log("Watchdog: ui.Panel unavailable, Manager Mount aborted") end
        return
    end
    if layoutHost == nil or layoutHost.AddTabs == nil then
        if log ~= nil then log("Watchdog: layoutHost.AddTabs unavailable, Manager Mount aborted") end
        return
    end

    self.contentParent = contentParent
    self.layoutHost = layoutHost
    local w, h = contentSize(contentParent)
    self.window.w, self.window.h = w, h

    if not self:_ensureTabs() then
        self.contentParent = nil
        self.layoutHost = nil
        return
    end

    self:SetVisible(self.visible)
    self:_rebuild()
end

---@return boolean
function Manager:IsMounted()
    return self.tabs ~= nil
end

--- Tear down the manager progress line and slider.
---@return nil
function Manager:_destroyMigrationStrip()
    local label = self.migrationLabel
    local slider = self.migrationSlider
    self.migrationLabel = nil
    self.migrationSlider = nil
    if label ~= nil then pcall(function() label:Destroy() end) end
    if slider ~= nil then
        local root = slider.root or slider
        pcall(function() root:Destroy() end)
    end
end

function Manager:_clearChildren()
    self:_destroyToolbar()
    self:_destroyBulkBar()
    self:_destroyMigrationStrip()
    self:_destroyTree()
end

local function migrationPercent(done, total)
    if total <= 0 then return 0 end
    return math.floor(done / total * 100 + 0.5)
end

local function migrationProgressLabel(done, total)
    return string.format("%d of %d", done, total)
end

--- Mount the manager progress line and disabled slider when a batch is open.
---@return nil
function Manager:_mountMigrationStrip()
    local message, done, total = self:ProgressNotice()
    if message == nil or self.layoutHost == nil then return end
    local y = Theme.MANAGER_TAB_BASELINE + 8 + Theme.MANAGER_TOOLBAR_H + 4
    pcall(function()
        self.migrationLabel = self.layoutHost:AddText({
            text = message .. " " .. migrationProgressLabel(done, total),
            maxLines = 1,
        })
        if self.migrationLabel ~= nil then
            self.migrationLabel:SetPos(Theme.MANAGER_PAGE_PAD, y)
        end
    end)
    pcall(function()
        self.migrationSlider = self.layoutHost:AddSlider({
            min = 0,
            max = 100,
            value = migrationPercent(done, total),
            step = 1,
            disabled = true,
        })
        if self.migrationSlider ~= nil and self.migrationSlider.SetPos ~= nil then
            self.migrationSlider:SetPos(Theme.MANAGER_PAGE_PAD, y + 16)
        end
    end)
end

--- Update the progress line and slider while a batch is still open.
---@return nil
function Manager:RefreshDiskMigrationProgress()
    local message, done, total = self:ProgressNotice()
    if message == nil then return end
    if self.migrationLabel ~= nil then
        self.migrationLabel.content = message .. " " .. migrationProgressLabel(done, total)
    end
    if self.migrationSlider ~= nil and self.migrationSlider.SetValue ~= nil then
        self.migrationSlider:SetValue(migrationPercent(done, total), false)
    end
end

---@param rowW number
---@param depth integer|nil
---@return number baseNameW
---@return number nameW
---@return number moveW
---@return number actionsW
local function managerColumnWidths(rowW, depth, moving)
    local count = moving and Theme.MANAGER_REORDER_COUNT or 0
    local baseNameW = math.max(40, rowW - Theme.MANAGER_ENABLE_W - Theme.MANAGER_SELECT_W
        - count * Theme.MANAGER_REORDER_W - Theme.MANAGER_ACT_COUNT * Theme.MANAGER_ACT_W
        - (Theme.MANAGER_ACT_COUNT + count + 2) * Theme.MANAGER_ROW_GAP)
    local nameW = math.max(40, baseNameW - (depth or 0) * Theme.MANAGER_ROW_INDENT)
    local moveW = count > 0 and count * Theme.MANAGER_REORDER_W + (count - 1) * Theme.MANAGER_ROW_GAP or 0
    local actionsW = Theme.MANAGER_ACT_COUNT * Theme.MANAGER_ACT_W + (Theme.MANAGER_ACT_COUNT - 1) * Theme.MANAGER_ROW_GAP
    return baseNameW, nameW, moveW, actionsW
end

---@param parent ui.ComponentCollection
---@param w number
---@param h number
---@param text string
---@param center boolean|nil
local function mountHeaderCell(parent, w, h, text, center)
    local label
    local ok = pcall(function() label = ui.Text.new(parent) end)
    if not ok or label == nil then return end
    pcall(function()
        label:SetSize(w, h)
        label.content = text
        label.clickthrough = true
        label.isShadowed = true
        label.maxLines = 1
        if id ~= nil and id.Font ~= nil then
            label.font = id.Font.MUSEO_SANS_15PT_REGULAR
        end
        -- ui.Text defaults to no visible colour without rgb/rgba (DevTools / LibUIToolkit pattern).
        local c = Theme.COL_PALETTE_TEXT_DIM
        local function ch(v) return math.floor((v or 1) * 255 + 0.5) end
        local rgb = ch(c.r) * 0x1000000 + ch(c.g) * 0x10000 + ch(c.b) * 0x100 + ch(c.a)
        label.rgb = rgb
        label.rgba = rgb
        if ui.AlignMode ~= nil then
            label.alignHorizontal = center and ui.AlignMode.CENTRE or ui.AlignMode.TOPLEFT
            label.alignVertical = ui.AlignMode.CENTRE
        end
        label:MoveToFront()
    end)
end

---@param parent ui.ComponentCollection
---@param spriteName string
---@param onPress fun()
---@param size integer
---@param disabled boolean|nil
---@param tooltip string|nil
---@param onScrollWheel (fun(component: any, delta: number): boolean)|nil
local function mountRowSprite(parent, spriteName, onPress, size, disabled, tooltip, onScrollWheel)
    local btn = prettyui.SpriteButton.new(parent, spriteName, onPress, {
        size = size,
        tooltip = tooltip,
        _onScrollWheel = onScrollWheel,
    })
    if disabled then btn:SetDisabled(true) end
    return btn
end

---@param parent ui.ComponentCollection
---@param cellW number
---@param checked boolean
---@param onPress fun()
---@param onScrollWheel (fun(component: any, delta: number): boolean)|nil
---@param disabled boolean|nil
local function mountCheckbox(parent, cellW, checked, onPress, onScrollWheel, disabled)
    local cellH = Theme.MANAGER_ROW_H
    local cell = ui.Layer.new(parent)
    cell:SetSize(cellW, cellH)
    cell.clickthrough = true
    local hitSize = 28
    local check = prettyui.CheckboxButton.new(cell, {
        { text = "", value = "checked", selected = checked == true },
    }, {
        width = hitSize,
        x = math.floor((cellW - hitSize) / 2),
        y = math.floor((cellH - hitSize) / 2),
        onChange = onPress,
        _onScrollWheel = onScrollWheel,
    })
    check.kind = "checkbox"
    check.root:SetSize(hitSize, hitSize)
    local item = check.items[1]
    item.row:SetSize(hitSize, hitSize)
    item.box:SetPos(7, 7)
    item.label.hidden = true
    if disabled and check.SetDisabled ~= nil then check:SetDisabled(true) end
    return check
end

---@param id integer
function Manager:_openRename(id)
    if self:ActionsBlocked() then return end
    local entry = self:_entryById(id)
    if entry == nil then return end
    local parent = self:_dialogParent()
    if parent == nil then return end
    local group = entry.kind == "group"
    local field, feedback
    local initial = entry.name or ""
    Dialog.mount(parent, {
        title = group and "Rename group" or "Rename alert",
        width = 380,
        height = 200,
        content = function(win)
            win:AddText(group and "Group name" or "Alert name")
            field = win:AddTextField({ text = initial, maxLength = 80, height = 30 })
            feedback = win:AddText("")
        end,
        actions = {
            { label = "Cancel" },
            {
                label = "Save",
                variant = "positive",
                onClick = function()
                    local name = Text.StripTags(field:GetText() or ""):match("^%s*(.-)%s*$")
                    if name == "" then
                        feedback.content = group and "Enter a group name." or "Enter an alert name."
                        return false
                    end
                    if not self:Rename(id, name) then
                        feedback.content = "Could not save the name. Try again."
                        return false
                    end
                    self:_rebuild()
                    return true
                end,
            },
        },
    })
end

---@param id integer
function Manager:_onDeletePress(id)
    if self:ActionsBlocked() then return end
    self:_openConfirm({
        title = DELETE_CONFIRM_TITLE,
        confirmLabel = DELETE_CONFIRM_LABEL,
        confirmVariant = 'negative',
        body = self:_deleteConfirmBody(id),
        onConfirm = function()
            self:Delete(id)
            self:_rebuild()
        end,
    })
end

---@param id integer
---@return Watchdog.Entry|nil
function Manager:_entryById(id)
    local scope = self:ActiveScope()
    if scope == nil or scope.doc == nil then return nil end
    local entry = findInTree(scope.doc.entries, id, nil)
    return entry
end

---@param id integer
---@return integer
function Manager:_descendantCount(id)
    local entry = self:_entryById(id)
    if entry == nil or entry.kind ~= "group" then return 0 end
    local n = 0
    local function count(children)
        for _, c in ipairs(children or {}) do
            n = n + 1
            if c.children ~= nil then count(c.children) end
        end
    end
    count(entry.children)
    return n
end

---@param id integer
---@return string
function Manager:_deleteConfirmBody(id)
    local entry = self:_entryById(id)
    local name = entry and entry.name or ""
    local n = self:_descendantCount(id)
    if n > 0 then
        local noun = n == 1 and "item inside it" or "items inside it"
        return string.format('Delete "%s" and %d %s? This cannot be undone.', name, n, noun)
    end
    return string.format('Delete "%s"? This cannot be undone.', name)
end

---@param ids integer[]|nil
---@return integer
function Manager:_bulkRideAlongCount(ids)
    local n = 0
    for _, id in ipairs(ids or self:SelectedIds()) do
        n = n + self:_descendantCount(id)
    end
    return n
end

---@param ids integer[]|nil
---@return string
function Manager:_bulkDeleteConfirmBody(ids)
    ids = ids or self:SelectedIds()
    local body = string.format("Delete %d selected?", #ids)
    local n = self:_bulkRideAlongCount(ids)
    if n > 0 then
        body = body .. string.format(" This also deletes %d %s.", n, n == 1 and "contained item" or "contained items")
    end
    return body
end

---@param opts Watchdog.ConfirmOpts
function Manager:_openConfirm(opts)
    local parent = self:_dialogParent()
    if parent == nil then return end
    Confirm.mount(parent, opts)
end

---@return boolean
local function isShiftDown()
    local shift = false
    pcall(function()
        if Keyboard ~= nil and Keyboard.IsShiftDown ~= nil then
            shift = Keyboard.IsShiftDown() and true or false
        end
    end)
    return shift
end

local function addButtonIcon(button, spriteID)
    button.content:SetPos(30, 0)
    button.content:SetSize(-38, 0, 1.0, 1.0)
    local icon = ui.Sprite.new(button.root)
    icon.spriteID = spriteID
    icon:SetSize(18, 18)
    icon:SetPos(8, -9, 0, 0.5)
    icon.clickthrough = true
end

-- Tabs has no trailing-actions API (only TabPage is a ContentMethods host) - AddFancyButton + abs coords.
function Manager:_mountToolbar()
    local y = Theme.MANAGER_TAB_BASELINE + 8
    local function add(text, x, action, primary, width, spriteID)
        local options = { x = x, y = y, width = width, height = Theme.MANAGER_TOOLBAR_H,
            variant = primary and "positive" or "neutral" }
        local button
        if primary then
            button = self.layoutHost:AddFancyButton(text, action, options)
            PrimaryButton.fit(button, text)
        else
            button = self.layoutHost:AddSimpleButton(text, action, options)
        end
        if spriteID then addButtonIcon(button, spriteID) end
        if self:ActionsBlocked() and button ~= nil and button.SetDisabled ~= nil then
            pcall(function() button:SetDisabled(true) end)
        end
        self.toolbarButtons[#self.toolbarButtons + 1] = button
        return button
    end
    local x = Theme.MANAGER_PAGE_PAD
    local create = add("+ New alert", x, function() self:CreateAlert(); self:_rebuild() end, true)
    -- Hidden until rows can be moved into an existing group. Uncomment to restore.
    -- local gap = Theme.MANAGER_TOOLBAR_GAP
    -- local createW = create.root.width
    -- add("+ New group", x + createW + gap, function()
    --     local id = self:CreateGroup()
    --     self:_rebuild()
    --     if type(id) == "number" then self:_openRename(id) end
    -- end, false, 112)
    if self:HasSelection() then
        self:_mountBulkActions(y)
        return
    end
    local right = self.window.w - Theme.MANAGER_PAGE_PAD
    add("Export", right - 100, function() self:ExportScope() end, false, 100,
        id.Sprite.RS3_ICON_EXTERNAL_LINK_24PX_2)
    add("Import", right - 208, function() self:OpenImport() end, false, 100,
        id.Sprite.RS3_ICON_RUNEMETRICS_NEW_2)
    local move = add(self.moveMode and "Done moving" or "Move", right - 328, function()
        self:ToggleMoveMode(); self:_rebuild()
    end, false, 112)
    move:SetActive(self.moveMode)
end

function Manager:_mountBulkActions(y)
    local ids = self:SelectedIds()
    local gap = Theme.MANAGER_TOOLBAR_GAP
    local specs = {
        { "Clear (" .. #ids .. ")", function() self:ClearSelection(); self:_rebuild() end },
        { "Group", function()
            local newId = self:BulkNewGroup(ids)
            self:_rebuild()
            if type(newId) == "number" then self:_openRename(newId) end
        end },
    }
    local scopes = self:ScopeList()
    local activeKey = self:ActiveScopeKey()
    local other
    for _, scope in ipairs(scopes) do
        if scope.key ~= activeKey then other = scope break end
    end
    if other ~= nil then
        specs[#specs + 1] = { "Move to " .. (other.label or other.key), function()
            self:BulkMove(other.key, ids)
            self:_rebuild()
        end }
    end
    specs[#specs + 1] = { "Export", function() self:BulkExport(ids) end, id.Sprite.RS3_ICON_EXTERNAL_LINK_24PX_2 }
    specs[#specs + 1] = { "Delete", function()
        if self:ActionsBlocked() then return end
        self:_openConfirm({
            title = DELETE_CONFIRM_TITLE,
            confirmLabel = DELETE_CONFIRM_LABEL,
            confirmVariant = 'negative',
            body = self:_bulkDeleteConfirmBody(ids),
            onConfirm = function()
                self:BulkDelete(ids)
                self:_rebuild()
            end,
        })
    end, id.Sprite.HUD_COMBAT_BTN_BIN }

    local right = self.window.w - Theme.MANAGER_PAGE_PAD
    for i = #specs, 1, -1 do
        local spec = specs[i]
        local label, onPress, spriteID = spec[1], spec[2], spec[3]
        local measuredW = select(1, prettyui.SimpleButton.getSize(label))
        local w = math.max(70, measuredW + 16) + (spriteID and 24 or 0)
        right = right - w
        local btn
        pcall(function()
            btn = self.layoutHost:AddSimpleButton(label, onPress, {
                x = right, y = y, width = w, height = Theme.MANAGER_TOOLBAR_H,
            })
        end)
        if btn ~= nil then
            if spriteID then addButtonIcon(btn, spriteID) end
            if self:ActionsBlocked() and btn.SetDisabled ~= nil then
                pcall(function() btn:SetDisabled(true) end)
            end
            self.bulkBarButtons[#self.bulkBarButtons + 1] = btn
        end
        right = right - gap
    end
end

function Manager:_rebuild()
    if self.contentParent == nil or ui == nil then
        return
    end
    if not self:_ensureTabs() then
        self:_destroyTrackingHint()
        return
    end
    self:_syncTrackingHint()
    self:_clearChildren()
    self.lastSignature = self:_signature()

    local w, h = contentSize(self.contentParent)
    self.window.w, self.window.h = w, h

    self:_mountToolbar()
    self:_mountMigrationStrip()

    local treeTop = Theme.ManagerTreeTop()
    if self:ProgressNotice() ~= nil then
        treeTop = treeTop + Theme.MANAGER_MIGRATION_H
    end
    self:_syncBlockedTabs()
    self.treeTop = treeTop

    -- SimpleView owns scrolling. Native ComponentCollection.scrollable is read-only;
    -- writing it aborts the pcall and leaves no tree. The column header sits above
    -- the view so it stays put while the rows scroll.
    local outerW = math.max(40, w - 2 * Theme.MANAGER_PAGE_PAD)
    local treeH = math.max(40, h - treeTop - Theme.MANAGER_PAGE_PAD)
    local listTop = treeTop + Theme.MANAGER_HEADER_H
    local listH = math.max(40, treeH - Theme.MANAGER_HEADER_H)
    local view = self:_ensureTreeView(Theme.MANAGER_PAGE_PAD, listTop, outerW, listH)
    if view == nil then
        return
    end

    local rows = self:VisibleRows()
    local contentH = #rows == 0 and 40 or #rows * Theme.MANAGER_ROW_H
    pcall(function() view:SetContentHeight(contentH) end)
    -- contentWidth shrinks by the scrollbar gutter only while the list overflows.
    local rowW = outerW
    if type(view.contentWidth) == "number" and view.contentWidth > 0 then
        rowW = math.max(40, view.contentWidth)
    end
    local onWheel = view._onScrollWheel

    local treeOk = pcall(function()
        self.treePanel = ui.Panel.new(view.content)
        self.treePanel.isVertical = true
        self.treePanel.spacing = 0
        self.treePanel.clickthrough = false
        self.treePanel:SetPos(0, 0)
        self.treePanel:SetSize(rowW, contentH)
        self.treePanel:MoveToFront()
    end)
    if not treeOk or self.treePanel == nil then
        self.treePanel = nil
        return
    end
    bindWheel(self.treePanel, onWheel)

    local treeParent = self.treePanel
    local baseNameW, headerNameW, headerMoveW, headerActionsW = managerColumnWidths(rowW, 0, self.moveMode)
    if #rows == 0 then
        mountHeaderCell(treeParent, rowW, Theme.MANAGER_HEADER_H, "Create your first alert by clicking + New alert. Get started with a preset!", false)
    else
        pcall(function()
            local header = ui.Panel.new(self.contentParent)
            header.isVertical = false
            header.spacing = Theme.MANAGER_ROW_GAP
            header.clickthrough = true
            header:SetPos(Theme.MANAGER_PAGE_PAD, treeTop)
            header:SetSize(rowW, Theme.MANAGER_HEADER_H)
            header:MoveToFront()
            mountHeaderCell(header, Theme.MANAGER_ENABLE_W, Theme.MANAGER_HEADER_H, "Enabled", true)
            if self.moveMode then mountHeaderCell(header, headerMoveW, Theme.MANAGER_HEADER_H, "Move", true) end
            mountHeaderCell(header, headerNameW, Theme.MANAGER_HEADER_H, "Alert", false)
            mountHeaderCell(header, Theme.MANAGER_SELECT_W, Theme.MANAGER_HEADER_H, "Select", true)
            mountHeaderCell(header, headerActionsW, Theme.MANAGER_HEADER_H, "Actions", true)
            bindWheel(header, onWheel)
            self.headerPanel = header
        end)
    end
    for _, row in ipairs(rows) do
        local capturedRow = row
        local rowPanel = treeParent
        local okRow = pcall(function()
            rowPanel = ui.Panel.new(treeParent)
            rowPanel.isVertical = false
            rowPanel.spacing = Theme.MANAGER_ROW_GAP
            rowPanel.clickthrough = true
            rowPanel:SetSize(rowW, Theme.MANAGER_ROW_H)
        end)
        if not okRow or rowPanel == nil then
            rowPanel = treeParent
        else
            self:_bindRowTooltipContext(rowPanel)
            bindWheel(rowPanel, onWheel)
        end

        -- Horizontal ui.Panel auto-layouts children (ADR-0007) - SetPos X is ignored. Indent by
        -- inserting a spacer before the name button; size it so spacer + layout gap + nameW
        -- equals baseNameW and the Actions cluster stays put across depths.
        local indent = (row.depth or 0) * Theme.MANAGER_ROW_INDENT
        local _, nameW = managerColumnWidths(rowW, row.depth, self.moveMode)
        local canUp, canDown, canLift = self:RowMoveCaps(row.id)

        self.rowSpriteButtons[#self.rowSpriteButtons + 1] = mountCheckbox(rowPanel, Theme.MANAGER_ENABLE_W, row.enabled, function()
            self:ToggleEnabled(capturedRow.id)
            self:_rebuild()
        end, onWheel, self:ActionsBlocked())

        -- Illegal moves stay mounted, disabled.
        if self.moveMode then
            self.rowSpriteButtons[#self.rowSpriteButtons + 1] = mountRowSprite(
                rowPanel, "ARROW_UP", function()
                    self:ReorderSibling(capturedRow.id, -1)
                    self:_rebuild()
                end, Theme.MANAGER_REORDER_W, self:ActionsBlocked() or not canUp, "Move up", onWheel)
            self.rowSpriteButtons[#self.rowSpriteButtons + 1] = mountRowSprite(
                rowPanel, "ARROW_DOWN", function()
                    self:ReorderSibling(capturedRow.id, 1)
                    self:_rebuild()
                end, Theme.MANAGER_REORDER_W, self:ActionsBlocked() or not canDown, "Move down", onWheel)
            self.rowSpriteButtons[#self.rowSpriteButtons + 1] = mountRowSprite(
                rowPanel, "ARROW_LEFT", function()
                    self:Lift(capturedRow.id)
                    self:_rebuild()
                end, Theme.MANAGER_REORDER_W, self:ActionsBlocked() or not canLift, "Move out of group", onWheel)
        end

        -- Nesting indent: empty Panel so horizontal auto-layout shifts the name button right.
        -- spacerW + Theme.MANAGER_ROW_GAP + nameW == baseNameW keeps action columns aligned.
        if indent > Theme.MANAGER_ROW_GAP then
            local spacerW = indent - Theme.MANAGER_ROW_GAP
            local spacer
            local okSp = pcall(function()
                spacer = ui.Panel.new(rowPanel)
                spacer.isVertical = false
                spacer.spacing = 0
                spacer.clickthrough = true
                spacer:SetSize(spacerW, Theme.MANAGER_ROW_H)
            end)
        end

        local titleButton = prettyui.SimpleButton.new(rowPanel, self:RowLabel(row), function()
            self:_onRowPress(capturedRow)
            if capturedRow.kind == "group" then self:_rebuild() end
        end, {
            width = nameW,
            height = Theme.MANAGER_ROW_H,
            colour = (not row.enabled or row.pausedByGroup) and 0xA49C8EFF or 0xE7D7B0FF,
            tooltip = row.kind == "group" and "Expand or collapse group" or "Open alert editor",
            hoverCursor = config.Cursor.CURSOR_OPEN,
            active = self.selected[row.id] == true,
            _onScrollWheel = onWheel,
        })

        titleButton.content.alignHorizontal = ui.AlignMode.TOPLEFT
        titleButton.content:SetPos(10, 0)
        titleButton.content:SetSize(-20, 0, 1.0, 1.0)
        if self:ActionsBlocked() and titleButton.SetDisabled ~= nil then
            titleButton:SetDisabled(true)
        end
        self.rowSpriteButtons[#self.rowSpriteButtons + 1] = titleButton
        self.rowSpriteButtons[#self.rowSpriteButtons + 1] = mountCheckbox(rowPanel, Theme.MANAGER_SELECT_W, self.selected[row.id], function()
            self:ToggleSelection(capturedRow.id, isShiftDown())
            self:_rebuild()
        end, onWheel, self:ActionsBlocked())

        local rowBlocked = self:ActionsBlocked()
        self.rowSpriteButtons[#self.rowSpriteButtons + 1] = mountRowSprite(
            rowPanel, "PENCIL", function()
            self:_openRename(capturedRow.id)
        end, Theme.MANAGER_ACT_W, rowBlocked, "Rename", onWheel)

        self.rowSpriteButtons[#self.rowSpriteButtons + 1] = mountRowSprite(
            rowPanel, "EXPORT", function()
            self:ExportRow(capturedRow.id)
        end, Theme.MANAGER_ACT_W, rowBlocked, "Export", onWheel)

        self.rowSpriteButtons[#self.rowSpriteButtons + 1] = mountRowSprite(
            rowPanel, "TRASH", function()
            self:_onDeletePress(capturedRow.id)
        end, Theme.MANAGER_ACT_W, rowBlocked, "Delete", onWheel)
    end

    if not self.visible then
        setChildVisible(componentRoot(self.tabs), false)
        for _, b in ipairs(self.toolbarButtons) do
            setChildVisible(componentRoot(b), false)
        end
        for _, b in ipairs(self.bulkBarButtons) do
            setChildVisible(componentRoot(b), false)
        end
        setChildVisible(self.treePanel, false)
        setChildVisible(self.headerPanel, false)
        syncTreeViewVisibility(self.treeView, false)
    end
end

---@param row Watchdog.ManagerRow
function Manager:_onRowPress(row)
    local scopeKey = self:ActiveScopeKey()
    if scopeKey == nil then return end
    self:_activateRow(scopeKey, row)
end

function Manager:Update()
    if not self.visible or self.tabs == nil then return end
    local width, height = contentSize(self.contentParent)
    if width ~= self.window.w or height ~= self.window.h or self:_signature() ~= self.lastSignature then
        self:_rebuild()
    end
    self:_syncTrackingHint()
    self:RefreshDiskMigrationProgress()
end

--- Client view: visibility / lifecycle ----------------------------------------------------

---@return boolean
function Manager:IsVisible()
    return self.visible
end

---@param v boolean
function Manager:SetVisible(v)
    local becomingVisible = v and not self.visible
    self.visible = v and true or false
    setChildVisible(componentRoot(self.tabs), self.visible)
    setChildVisible(self.trackingHint, self.visible)
    for _, b in ipairs(self.toolbarButtons) do
        setChildVisible(componentRoot(b), self.visible)
    end
    for _, b in ipairs(self.bulkBarButtons) do
        setChildVisible(componentRoot(b), self.visible)
    end
    setChildVisible(self.treePanel, self.visible)
    setChildVisible(self.headerPanel, self.visible)
    setChildVisible(self.migrationLabel, self.visible)
    setChildVisible(componentRoot(self.migrationSlider), self.visible)
    syncTreeViewVisibility(self.treeView, self.visible)
    -- Dialogs live under the mux root - dismiss the stack when Manager tucks away.
    if not self.visible then
        self:_hideRowTooltips()
        for _, b in ipairs(self.toolbarButtons or {}) do hideBoundTooltip(b) end
        for _, b in ipairs(self.bulkBarButtons or {}) do hideBoundTooltip(b) end
        self:DismissDialogs()
    end
    if becomingVisible and self.tabs ~= nil then
        self:_rebuild()
    end
end

function Manager:Toggle()
    self:SetVisible(not self.visible)
end

function Manager:RaiseToFront()
end

-- Stop/Unmount must NOT :Destroy() Tabs/tree/toolbar. Those are children of the mux
-- prettyui.Window content; api.Stop then calls mux:Destroy() which Destroy()s the window
-- and its content tree. Destroying Tabs first, then the window, double-frees realized
-- components and freezes/crashes after the window has been shown. Clear Lua refs only -
-- the window Destroy owns native teardown. Mid-session rebuild still uses _destroyTree /
-- _destroyToolbar / _destroyTabs while the window stays alive.
function Manager:Unmount()
    -- Overlay-parented row tooltips are not in the window content tree.
    self:_releaseRowTooltips()
    -- Dialogs live under the mux root (not mux content) - Destroy on Stop.
    self:DismissDialogs()
    self.toolbarButtons = {}
    self.bulkBarButtons = {}
    self.treePanel = nil
    self.headerPanel = nil
    self.treeView = nil
    self.treeTop = 0
    self.tabs = nil
    self.tabsScopeSig = nil
    self.trackingHint = nil
    self.trackingHintParent = nil
    self.migrationLabel = nil
    self.migrationSlider = nil
    self.contentParent = nil
    self.layoutHost = nil
end

return Manager
