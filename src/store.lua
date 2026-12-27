-- store.lua - PersistentDB Buckets and the Entry tree (LibNodeGraph never touches persistentdb).
--
-- One Bucket per scope: `{ version, entries }` under an un-prefixed key
-- (`global` or `player_<tracking id>` - PersistentDB is already plugin-scoped).
--
-- A scope that has moved keeps the tree at `scope_global` or `scope_player_<tracking id>`
-- and each alert graph at `..._alert_<id>`. Those values are WD1 tokens. Callers still
-- pass the scope identity. This module maps it to the stored name. While the new key is
-- absent, load still reads the un-prefixed document. Saves write the new keys and leave
-- that document where it is, so a later edit cannot copy a deleted alert back.
-- With the write budget on, startup lists keys and enqueues the copies:
-- global, then the preset library, then each numeric character key. A logic
-- tick then decodes one document or writes two keys. The load queue stays
-- idle until that batch finishes or fails.
--
-- `id` is identity: every op keys on `id`, never `name` (display text, not unique). Alerts
-- carry Serialize `graph` + `layout`; groups carry `children`. Layout is an array of
-- `{ id, x, y }` because JSON object keys must be strings; it round-trips to a nodeId-keyed
-- map on load (valid because Deserialize preserves node ids).

local Util = require("src/util")
local Text = require("src/text")
local WatchdogMigrations = require("src/watchdog_migrations")
local Compress = require("src/compress")
local DocIntegers = require("src/doc_integers")

local Store = {}

local DB_KEY = "global"
local DOC_VERSION = 2

-- `player_<tracking id>`, not display-name folded. `player_` distinguishes these from `global`.
---@param trackingId string
---@return string
function Store.PlayerKey(trackingId)
    return "player_" .. trackingId
end

--- Persisted schema -----------------------------------------------------------------------

---@class Watchdog.Entry
---@field id integer                               # minted identity - the key every op uses
---@field kind "alert"|"group"                     # leaf (alert) vs branch (group)
---@field name string                              # display text; NOT unique
---@field enabled boolean                          # whether this entry fires (alert) / its subtree (group)
---@field graph LibNodeGraph.SerializedGraph|nil   # alert only: LibNodeGraph.Serialize output
---@field layout Watchdog.LayoutArray|nil          # alert only: node positions, on-disk array form
---@field children Watchdog.Entry[]|nil            # group only: nested entries, in order

---@class Watchdog.Bucket
---@field version integer                          # schema version (DOC_VERSION), for migrations
---@field entries Watchdog.Entry[]                 # root-level entries, in order

---@class Watchdog.RestoredAlert
---@field id integer
---@field name string
---@field graph LibNodeGraph.Graph
---@field layout Watchdog.Layout
---@field enabled boolean

-- Lazy: this module must load even if LibNodeGraph is not injected yet.
---@return LibNodeGraph.Codec|nil
local function codec()
    if LibNodeGraph ~= nil and LibNodeGraph.Json ~= nil then
        return LibNodeGraph.Json.Default
    end
    return nil
end

--- Layout <-> JSON-safe shapes ------------------------------------------------------------

---@class Watchdog.Point
---@field x number
---@field y number

---@alias Watchdog.Layout table<integer, Watchdog.Point>

---On-disk Layout: array of { id, x, y } (JSON object keys must be strings). Sorted by id for diffs.
---@alias Watchdog.LayoutArray { id: integer, x: number, y: number }[]

-- The copy is a new number so a mid-drag save cannot snap the live point.
---@param layout Watchdog.Layout|nil
---@return Watchdog.LayoutArray
local function layoutToArray(layout)
    local arr = {}
    for id, pos in pairs(layout or {}) do
        arr[#arr + 1] = { id = id, x = Util.RoundHalfAway(pos.x), y = Util.RoundHalfAway(pos.y) }
    end
    table.sort(arr, function(a, b) return a.id < b.id end)
    return arr
end

---@param arr Watchdog.LayoutArray|nil
---@return Watchdog.Layout
local function layoutFromArray(arr)
    local layout = {}
    for _, e in ipairs(arr or {}) do
        if e.id ~= nil then
            layout[e.id] = { x = e.x or 0, y = e.y or 0 }
        end
    end
    return layout
end

-- nil (pre-flag entries / omitted arg) counts as enabled.
---@param enabled boolean|nil
---@return boolean
local function normalizeEnabled(enabled)
    return enabled ~= false
end

--- Document construction ------------------------------------------------------------------

---@return Watchdog.Bucket
function Store.Empty()
    return { version = DOC_VERSION, entries = {} }
end

--- Entry-tree helpers (id-keyed) ----------------------------------------------------------

---@param entries Watchdog.Entry[]|nil
---@param fn fun(entry: Watchdog.Entry, siblings: Watchdog.Entry[], index: integer)
local function walk(entries, fn)
    for i, entry in ipairs(entries or {}) do
        fn(entry, entries, i)
        if entry.children ~= nil then
            walk(entry.children, fn)
        end
    end
end

-- max(id)+1. Mint, then insert, before minting again - two mints on the same tree collide.
---@param doc Watchdog.Bucket
---@return integer
function Store.MintId(doc)
    local max = 0
    walk((doc or {}).entries, function(e)
        if type(e.id) == "number" and e.id > max then max = e.id end
    end)
    return max + 1
end

---@param doc Watchdog.Bucket
---@return Watchdog.Entry[]
function Store.Leaves(doc)
    local leaves = {}
    walk((doc or {}).entries, function(e)
        if e.kind == "alert" then leaves[#leaves + 1] = e end
    end)
    return leaves
end

---@param doc Watchdog.Bucket
---@param id integer
---@return Watchdog.Entry|nil entry
---@return Watchdog.Entry[]|nil siblings
---@return integer|nil index
function Store.FindById(doc, id)
    local found, foundSiblings, foundIndex
    walk((doc or {}).entries, function(e, siblings, index)
        if e.id == id then
            found, foundSiblings, foundIndex = e, siblings, index
        end
    end)
    return found, foundSiblings, foundIndex
end

---@param doc Watchdog.Bucket
---@param entry Watchdog.Entry
---@param parentId integer|nil                     # nil ⇒ root; else a group entry's id
---@return boolean
function Store.InsertEntry(doc, entry, parentId)
    doc.entries = doc.entries or {}
    if parentId == nil then
        doc.entries[#doc.entries + 1] = entry
        return true
    end
    local parent = Store.FindById(doc, parentId)
    if parent == nil or parent.kind ~= "group" then
        return false
    end
    parent.children = parent.children or {}
    parent.children[#parent.children + 1] = entry
    return true
end

---@param doc Watchdog.Bucket
---@param id integer
---@return Watchdog.Entry|nil
function Store.DeleteById(doc, id)
    local entry, siblings, index = Store.FindById(doc, id)
    if entry == nil then return nil end
    table.remove(siblings, index)
    return entry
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

---@param doc Watchdog.Bucket
---@param id integer
---@param newParentId integer|nil                  # nil ⇒ root; else a group entry's id
---@return boolean
function Store.MoveSubtree(doc, id, newParentId)
    local entry, siblings, index = Store.FindById(doc, id)
    if entry == nil then return false end
    -- Validate destination before detach so a refused move is a no-op.
    if newParentId ~= nil then
        if subtreeContains(entry, newParentId) then return false end
        local parent = Store.FindById(doc, newParentId)
        if parent == nil or parent.kind ~= "group" then return false end
    end
    table.remove(siblings, index)
    return Store.InsertEntry(doc, entry, newParentId)
end

-- Same-parent sibling swap only (does not reparent; see LiftEntry).
---@param doc Watchdog.Bucket
---@param id integer
---@param delta integer                            # -1 = toward index 1; +1 = toward end
---@return boolean
function Store.ReorderSibling(doc, id, delta)
    if type(delta) ~= "number" or delta == 0 then return false end
    local entry, siblings, index = Store.FindById(doc, id)
    if entry == nil or siblings == nil or index == nil then return false end
    local newIndex = index + delta
    if newIndex < 1 or newIndex > #siblings then return false end
    siblings[index], siblings[newIndex] = siblings[newIndex], siblings[index]
    return true
end

-- Lift one level; insert immediately before the former parent (MoveSubtree appends instead).
---@param doc Watchdog.Bucket
---@param id integer
---@return boolean
function Store.LiftEntry(doc, id)
    local entry, siblings, index = Store.FindById(doc, id)
    if entry == nil or siblings == nil or index == nil then return false end
    local ancestors = Store.AncestorIds(doc, id)
    if #ancestors == 0 then return false end
    local parentId = ancestors[#ancestors]
    local newParentId = (#ancestors >= 2) and ancestors[#ancestors - 1] or nil
    table.remove(siblings, index)
    ---@type Watchdog.Entry[]
    local dest
    if newParentId == nil then
        doc.entries = doc.entries or {}
        dest = doc.entries
    else
        local grand = Store.FindById(doc, newParentId)
        if grand == nil or grand.kind ~= "group" then
            -- Destination vanished mid-op - put the entry back where it was.
            table.insert(siblings, index, entry)
            return false
        end
        grand.children = grand.children or {}
        dest = grand.children
    end
    local insertAt = nil
    for i, e in ipairs(dest) do
        if e.id == parentId then
            insertAt = i
            break
        end
    end
    if insertAt == nil then
        table.insert(siblings, index, entry)
        return false
    end
    table.insert(dest, insertAt, entry)
    return true
end

--- Enabled-chain --------------------------------------------------------------------------
-- Alert fires iff own `enabled` AND every ancestor group's `enabled`. Disabling a group does
-- not touch descendant flags; re-enable restores prior per-alert state. Resolved live (no cache).

---@param entries Watchdog.Entry[]|nil
---@param id integer
---@return Watchdog.Entry[]|nil
local function ancestorsOf(entries, id)
    local function rec(list, acc)
        for _, entry in ipairs(list or {}) do
            if entry.id == id then
                return acc
            end
            if entry.children ~= nil then
                acc[#acc + 1] = entry
                local found = rec(entry.children, acc)
                if found ~= nil then return found end
                acc[#acc] = nil
            end
        end
        return nil
    end
    return rec(entries, {})
end

---@param doc Watchdog.Bucket
---@param id integer
---@return integer[]
function Store.AncestorIds(doc, id)
    local chain = ancestorsOf((doc or {}).entries, id)
    if chain == nil then return {} end
    local ids = {}
    for _, g in ipairs(chain) do ids[#ids + 1] = g.id end
    return ids
end

-- Deepest group containing every id as a descendant; nil when the common parent is the Bucket root.
---@param doc Watchdog.Bucket
---@param ids integer[]
---@return integer|nil
function Store.NearestCommonAncestor(doc, ids)
    if ids == nil or #ids == 0 then return nil end
    local prefix = Store.AncestorIds(doc, ids[1])
    for i = 2, #ids do
        local chain = Store.AncestorIds(doc, ids[i])
        local n = math.min(#prefix, #chain)
        local kept = 0
        for j = 1, n do
            if prefix[j] ~= chain[j] then break end
            kept = j
        end
        for j = #prefix, kept + 1, -1 do prefix[j] = nil end
    end
    if #prefix == 0 then return nil end
    return prefix[#prefix]
end

-- Caller persists.
---@param doc Watchdog.Bucket
---@param ids integer[]
---@param name string|nil
---@return integer|nil
function Store.GroupSelected(doc, ids, name)
    if ids == nil or #ids == 0 then return nil end
    local parentId = Store.NearestCommonAncestor(doc, ids)
    local newId = Store.MintId(doc)
    local group = Store.NewGroupEntry(newId, name or "New Group", true, {})
    if not Store.InsertEntry(doc, group, parentId) then return nil end
    for _, id in ipairs(ids) do
        Store.MoveSubtree(doc, id, newId)
    end
    return newId
end

-- Remint colliding ids in `entry`'s subtree; free ids in dest are preserved.
---@param entry Watchdog.Entry
---@param destDoc Watchdog.Bucket
local function remintCollidingIds(entry, destDoc)
    local used = {}
    walk((destDoc or {}).entries, function(e)
        if type(e.id) == "number" then used[e.id] = true end
    end)
    -- Reserve free ids from the moved subtree so remints don't steal them.
    local function reserve(e)
        if used[e.id] == nil then used[e.id] = "keep" end
        for _, c in ipairs(e.children or {}) do reserve(c) end
    end
    reserve(entry)
    local function nextFree()
        local n = 1
        while used[n] ~= nil do n = n + 1 end
        return n
    end
    local function fix(e)
        if used[e.id] ~= "keep" then
            local newId = nextFree()
            used[newId] = "keep"
            e.id = newId
        end
        for _, c in ipairs(e.children or {}) do fix(c) end
    end
    fix(entry)
end

---@param srcDoc Watchdog.Bucket
---@param destDoc Watchdog.Bucket
---@param id integer
---@return Watchdog.Entry|nil
function Store.MoveEntryToBucket(srcDoc, destDoc, id)
    local entry = Store.DeleteById(srcDoc, id)
    if entry == nil then return nil end
    remintCollidingIds(entry, destDoc)
    Store.InsertEntry(destDoc, entry, nil)
    return entry
end

-- Upstream half of the enabled-chain (excludes own flag). Root / missing id → true.
---@param doc Watchdog.Bucket
---@param id integer
---@return boolean
function Store.AncestorsEnabled(doc, id)
    local ancestors = ancestorsOf((doc or {}).entries, id)
    if ancestors == nil then return true end
    for _, group in ipairs(ancestors) do
        if not normalizeEnabled(group.enabled) then return false end
    end
    return true
end

---@param doc Watchdog.Bucket
---@param id integer
---@return boolean
function Store.EnabledChain(doc, id)
    local entry = Store.FindById(doc, id)
    if entry == nil then return false end
    return normalizeEnabled(entry.enabled) and Store.AncestorsEnabled(doc, id)
end

--- Entry construction ---------------------------------------------------------------------

---@param id integer
---@param name string
---@param graph LibNodeGraph.Graph                 # a live graph; serialized into the entry here
---@param layout Watchdog.Layout|nil
---@param enabled boolean|nil
---@return Watchdog.Entry
function Store.NewAlertEntry(id, name, graph, layout, enabled)
    Text.StripGraphText(graph)
    return {
        id = id,
        kind = "alert",
        name = Text.StripTags(name),
        enabled = normalizeEnabled(enabled),
        graph = LibNodeGraph.Serialize(graph),
        layout = layoutToArray(layout),
    }
end

---@param id integer
---@param name string
---@param enabled boolean|nil
---@param children Watchdog.Entry[]|nil
---@return Watchdog.Entry
function Store.NewGroupEntry(id, name, enabled, children)
    return {
        id = id,
        kind = "group",
        name = Text.StripTags(name),
        enabled = normalizeEnabled(enabled),
        children = children or {},
    }
end

--- Mutation by id -------------------------------------------------------------------------

-- Keyed by `id`. Does not persist; caller Save.
---@param doc Watchdog.Bucket
---@param id integer
---@param enabled boolean
---@return boolean
function Store.SetEnabled(doc, id, enabled)
    local entry = Store.FindById(doc, id)
    if entry == nil then return false end
    entry.enabled = normalizeEnabled(enabled)
    return true
end

-- Names are not unique; this only mutates the targeted id. Does not persist; caller Save.
---@param doc Watchdog.Bucket
---@param id integer
---@param name string
---@return boolean
function Store.SetName(doc, id, name)
    local entry = Store.FindById(doc, id)
    if entry == nil then return false end
    name = Text.StripTags(name)
    -- A tag-only rename would store a blank label. Leave the previous name.
    if name == "" then return false end
    entry.name = name
    return true
end

---@param doc Watchdog.Bucket
---@param id integer
---@param graph LibNodeGraph.Graph
---@param layout Watchdog.Layout|nil
---@return boolean
function Store.UpdateAlertGraph(doc, id, graph, layout)
    local entry = Store.FindById(doc, id)
    if entry == nil or entry.kind ~= "alert" then return false end
    Text.StripGraphText(graph)
    entry.graph = LibNodeGraph.Serialize(graph)
    entry.layout = layoutToArray(layout)
    return true
end

--- InfoBox strip position -----------------------------------------------------------------
-- Its own plain JSON string, like the toast anchor. The legacy `global`
-- document is the last scope that stores it. The migration onto `scope_global`
-- copies the point here and does not write the field onto the new scope.

local INFOBOX_ANCHOR_KEY = "watchdog_infobox_anchor"

---@param value any
---@return Watchdog.Point|nil
local function anchorPoint(value)
    if type(value) ~= "table" or type(value.x) ~= "number" or type(value.y) ~= "number" then
        return nil
    end
    return { x = value.x, y = value.y }
end

---@return number|nil x
---@return number|nil y
function Store.LoadInfoBoxAnchor()
    if PersistentDB == nil then return nil, nil end
    local c = codec()
    if c == nil then return nil, nil end
    local text
    local got = pcall(function() text = PersistentDB:GetString(INFOBOX_ANCHOR_KEY) end)
    if not got or type(text) ~= "string" or text == "" then return nil, nil end
    local ok, pos = pcall(function() return c.decode(text) end)
    local point = ok and anchorPoint(pos) or nil
    if point == nil then return nil, nil end
    return point.x, point.y
end

---@param x number
---@param y number
---@return boolean
function Store.SaveInfoBoxAnchor(x, y)
    if type(x) ~= "number" or type(y) ~= "number" then return false end
    if PersistentDB == nil then return false end
    local c = codec()
    if c == nil then return false end
    local ok, text = pcall(function() return c.encode({ x = x, y = y }) end)
    if not ok or text == nil then return false end
    local setOk, stored = pcall(function()
        return PersistentDB:SetString(INFOBOX_ANCHOR_KEY, text)
    end)
    if not setOk or stored ~= true then
        if log ~= nil then
            log("Watchdog: infobox anchor could not be saved - " .. tostring(stored))
        end
        return false
    end
    return true
end

-- Called while `scope_global` is still absent. A point already on the plain
-- key wins. A failed write leaves the legacy field in place and reports
-- failure, so the new scope key stays absent and the next startup tries again.
---@param doc Watchdog.Bucket
---@return boolean
local function moveInfoboxAnchor(doc)
    local point = anchorPoint(doc.infoboxAnchor)
    if point == nil then return true end
    local x = Store.LoadInfoBoxAnchor()
    if x == nil and not Store.SaveInfoBoxAnchor(point.x, point.y) then
        return false
    end
    doc.infoboxAnchor = nil
    return true
end

-- Dismiss On and a fixed Entity Spawn kind run inside Deserialize, on the
-- saved document. A data load writes the alert key only when that table
-- changed. When identity is set, a nil graph is dropped so that alert does
-- not fire, and a kept live graph is appended for arming. The previous
-- bytes stay. A throw is that same nil graph. When identity is nil this
-- does not save or arm. That path is the legacy bucket. The startup copy
-- saves the new alert keys.
--
-- A snapshot integer below current is recorded in pendingSnapshotStamp.
-- It is written as current only when Deserialize keeps the graph. A refusal
-- leaves the previous bytes, including that integer.
local pendingSnapshotStamp = setmetatable({}, { __mode = "k" })
local writeToken
---@param entries Watchdog.Entry[]|nil
---@param identity string|nil
---@param restored Watchdog.RestoredAlert[]|nil
local function migrateSavedGraphs(entries, identity, restored)
    local registry = WatchdogMigrations.Bound()
    if registry == nil then return end
    local function migrateEntries(list)
        for _, entry in ipairs(list or {}) do
            if type(entry) == "table" then
                if entry.kind == "alert" and type(entry.graph) == "table" then
                    local pending = pendingSnapshotStamp[entry]
                    pendingSnapshotStamp[entry] = nil
                    local ran = LibNodeGraph ~= nil and LibNodeGraph.Deserialize ~= nil
                    local live, changed, err
                    if ran then
                        live, changed, err = WatchdogMigrations.TryDeserialize(entry.graph, registry, {
                            onUnknown = "placeholder",
                            layout = entry.layout,
                        })
                    end
                    if ran and live == nil and identity ~= nil then
                        entry.graph = nil
                        entry.layout = nil
                        if log ~= nil then
                            log("Watchdog: skipping unrestorable alert '" .. tostring(entry.name) .. "' - " .. tostring(err))
                        end
                    elseif ran and changed and identity ~= nil then
                        local ok = Store.SaveAlert(identity, entry)
                        if not ok then
                            entry.graph = nil
                            entry.layout = nil
                        end
                    elseif pending ~= nil and identity ~= nil then
                        pending.payload.version = DocIntegers.snapshot
                        if not writeToken(pending.key, pending.payload) then
                            entry.graph = nil
                            entry.layout = nil
                        end
                    end
                    if restored ~= nil and identity ~= nil and live ~= nil and type(entry.graph) == "table" then
                        Text.StripGraphText(live)
                        restored[#restored + 1] = {
                            id = entry.id,
                            name = entry.name,
                            graph = live,
                            layout = layoutFromArray(entry.layout),
                            enabled = normalizeEnabled(entry.enabled),
                        }
                    end
                end
                if entry.children ~= nil then
                    migrateEntries(entry.children)
                end
            end
        end
    end
    migrateEntries(entries)
end

-- A tag-only name would draw a blank row.
---@param entries Watchdog.Entry[]|nil
local function stripEntryNames(entries)
    for _, entry in ipairs(entries or {}) do
        if type(entry) == "table" then
            if type(entry.name) == "string" then
                local stripped = Text.StripTags(entry.name)
                if stripped == "" then
                    entry.name = entry.kind == "group" and "Group" or "Alert"
                else
                    entry.name = stripped
                end
            end
            stripEntryNames(entry.children)
        end
    end
end

--- persistentdb I/O -----------------------------------------------------------------------

-- Callers that used to talk to PersistentDB read and write raw strings here.
-- Encoding stays with the caller. A missing database is not a successful read.
---@return boolean
function Store.HasDatabase()
    return PersistentDB ~= nil
end

-- Tests replace the database object. A new identity drops a frozen unreadable index.
---@return any
function Store.DatabaseIdentity()
    return PersistentDB
end

---@param key string
---@return boolean got
---@return string|nil text
---@return any err
function Store.ReadString(key)
    if PersistentDB == nil then return false, nil, "no PersistentDB" end
    local text
    local got, err = pcall(function() text = PersistentDB:GetString(key) end)
    if not got then return false, nil, err end
    return true, text, nil
end

-- True only when SetString returns true. The second value is the throw or the
-- SetString return, so a caller can keep its own log line.
---@param key string
---@param value string
---@return boolean
---@return any stored
function Store.WriteString(key, value)
    if PersistentDB == nil then return false, "no PersistentDB" end
    local ok, stored = pcall(function() return PersistentDB:SetString(key, value) end)
    if not ok then return false, stored end
    return stored == true, stored
end

---@param key string
---@return boolean
---@return any deleted
function Store.DeleteString(key)
    if PersistentDB == nil then return false, "no PersistentDB" end
    local ok, deleted = pcall(function() return PersistentDB:Delete(key) end)
    if not ok then return false, deleted end
    return deleted == true, deleted
end

---@param doc Watchdog.Bucket
---@return string|nil  # the JSON text, or nil if no codec is available / encoding failed
function Store.Encode(doc)
    local c = codec()
    if c == nil then return nil end
    local ok, text = pcall(function() return c.encode(doc) end)
    if ok then return text end
    return nil
end

---@param key string
---@return Watchdog.Bucket doc  # the same shape Store.SaveTo persists (the round-trip contract)
function Store.LoadKey(key)
    if PersistentDB == nil then return Store.Empty() end
    local text
    pcall(function() text = PersistentDB:GetString(key) end)
    if type(text) ~= "string" or text == "" then
        return Store.Empty()
    end
    local c = codec()
    if c == nil then return Store.Empty() end
    local ok, doc = pcall(function() return c.decode(text) end)
    if not ok or type(doc) ~= "table" then
        if log ~= nil then log("Watchdog: saved bucket '" .. tostring(key) .. "' unreadable, left on disk - " .. tostring(doc)) end
        return Store.Empty()
    end
    doc.version = doc.version or DOC_VERSION
    doc.entries = doc.entries or {}
    stripEntryNames(doc.entries)
    migrateSavedGraphs(doc.entries)
    return doc
end

---@return Watchdog.Bucket doc  # the same shape Store.Save persists (the round-trip contract)
function Store.Load()
    return Store.LoadKey(DB_KEY)
end

---@param key string
---@param doc Watchdog.Bucket  # the same shape Store.LoadKey returns (the round-trip contract)
---@return boolean  # true if the document was encoded and written
function Store.SaveTo(key, doc)
    if PersistentDB == nil then return false end
    local text = Store.Encode(doc)
    if text == nil then
        if log ~= nil then log("Watchdog: failed to encode bucket for save") end
        return false
    end
    -- Reading the key back would treat a stale read as a second answer.
    local ok, stored = pcall(function() return PersistentDB:SetString(key, text) end)
    if not ok or stored ~= true then
        if log ~= nil then
            log("Watchdog: failed to save bucket '" .. tostring(key) .. "'")
        end
        return false
    end
    return true
end

---@param doc Watchdog.Bucket  # the same shape Store.Load returns (the round-trip contract)
---@return boolean  # true if the document was encoded and written
function Store.Save(doc)
    return Store.SaveTo(DB_KEY, doc)
end

--- Split keys -------------------------------------------------------------------------------
-- Document versions sit inside the JSON, after WD1 is removed. The scope tree is
-- version 3. An alert key is version 1 and the graph keeps the version Serialize wrote.

local SCOPE_DOC_VERSION = DocIntegers.scope
local ALERT_DOC_VERSION = DocIntegers.snapshot

-- PersistentDB leaves the previous bytes when the value is longer than this.
-- The cap is the stored WD1 token, not the JSON. Refuse before SetString so
-- there is no raw JSON fallback and the caller can say it is too big.
local STORED_TOKEN_CAP = 131070

-- An unreadable key stays blocked for this PersistentDB. A swapped database
-- starts clear, so a test that replaces PersistentDB is not stuck on the old one.
local blockedDb
local blocked = {}

---@return table<string, boolean>
local function blockedSet()
    if blockedDb ~= PersistentDB then
        blockedDb = PersistentDB
        blocked = {}
    end
    return blocked
end

---@param storageKey string
local function blockKey(storageKey)
    blockedSet()[storageKey] = true
end

---@param storageKey string
---@return boolean
local function keyBlocked(storageKey)
    return blockedSet()[storageKey] == true
end

-- Callers pass `global` or `player_<tracking id>`. The stored name is the
-- scope key, not that identity.
---@param identity string
---@return string|nil
local function scopeStorageKey(identity)
    if identity == "global" then return "scope_global" end
    if type(identity) == "string" and identity:match("^player_.+") ~= nil then
        return "scope_" .. identity
    end
    return nil
end

---@param identity string
---@param id integer
---@return string|nil
local function alertStorageKey(identity, id)
    local scopeKey = scopeStorageKey(identity)
    if scopeKey == nil or type(id) ~= "number" then return nil end
    return scopeKey .. "_alert_" .. id
end

---@param text string|nil
---@return table|nil
local function decodeToken(text)
    if type(text) ~= "string" or text == "" then return nil end
    if text:sub(1, #Compress.PREFIX) ~= Compress.PREFIX then return nil end
    local inflated, json = pcall(Compress.decompress, text)
    if not inflated or type(json) ~= "string" then return nil end
    local c = codec()
    if c == nil then return nil end
    local ok, doc = pcall(function() return c.decode(json) end)
    if not ok or type(doc) ~= "table" then return nil end
    return doc
end

-- The tree is id, kind, name, enabled, and children. Graph and layout stay on
-- the alert key even when the in-memory entry still has them.
---@param entry Watchdog.Entry
---@return table
local function treeEntry(entry)
    local copy = {
        id = entry.id,
        kind = entry.kind,
        name = entry.name,
        enabled = entry.enabled ~= false,
    }
    if entry.kind == "group" then
        local children = {}
        for i, child in ipairs(entry.children or {}) do
            children[i] = treeEntry(child)
        end
        copy.children = children
    end
    return copy
end

---@param storageKey string
---@param payload table
---@return boolean
function writeToken(storageKey, payload)
    if PersistentDB == nil then return false end
    local c = codec()
    if c == nil then
        if log ~= nil then log("Watchdog: failed to encode bucket for save") end
        return false, "failed"
    end
    local encoded, json = pcall(function() return c.encode(payload) end)
    if not encoded or type(json) ~= "string" then
        if log ~= nil then log("Watchdog: failed to encode bucket for save") end
        return false, "failed"
    end
    local compressed, token = pcall(Compress.compress, json)
    if not compressed or type(token) ~= "string" then
        if log ~= nil then
            log("Watchdog: failed to save bucket '" .. storageKey .. "': " .. tostring(token))
        end
        return false, "failed"
    end
    if #token > STORED_TOKEN_CAP then
        if log ~= nil then log("Watchdog: failed to save bucket '" .. storageKey .. "'") end
        return false, "size"
    end
    -- False, nil, and a throw leave the previous bytes. A true return is the save.
    -- The log keeps the throw text or the false return, so a timeout and a
    -- stuck INSERT are not the same line.
    local ok, stored = pcall(function() return PersistentDB:SetString(storageKey, token) end)
    if not ok or stored ~= true then
        if log ~= nil then
            local why = ok and ("SetString returned " .. tostring(stored)) or tostring(stored)
            log("Watchdog: failed to save bucket '" .. storageKey .. "': " .. why)
        end
        return false, "failed"
    end
    return true
end

---@param identity string
---@param entries Watchdog.Entry[]|nil
local function attachAlertGraphs(identity, entries)
    local registry = WatchdogMigrations.Bound()
    for _, entry in ipairs(entries or {}) do
        if type(entry) == "table" and entry.kind == "alert" then
            -- A version-3 row that still carries a graph is ignored. The alert key wins.
            entry.graph = nil
            entry.layout = nil
            local key = alertStorageKey(identity, entry.id)
            local text
            local got = true
            if key ~= nil and PersistentDB ~= nil then
                got = pcall(function() text = PersistentDB:GetString(key) end)
            end
            local payload = got and decodeToken(text) or nil
            if payload ~= nil then
                local relation = DocIntegers.classify(payload.version, ALERT_DOC_VERSION)
                -- No graph, or no registry bound: a lower integer can be saved now.
                -- A graph waits for Deserialize, which may refuse it.
                if relation == "below" and key ~= nil
                    and (registry == nil or type(payload.graph) ~= "table") then
                    payload.version = ALERT_DOC_VERSION
                    if writeToken(key, payload) then
                        relation = "current"
                    end
                end
                -- Deserialize stamps a lower integer only after it keeps the
                -- graph. Attaching first lets that call see the saved table.
                if (relation == "current" or (relation == "below" and registry ~= nil))
                    and type(payload.graph) == "table" then
                    entry.graph = payload.graph
                    entry.layout = payload.layout
                    if relation == "below" and key ~= nil then
                        pendingSnapshotStamp[entry] = { key = key, payload = payload }
                    end
                elseif key ~= nil then
                    blockKey(key)
                end
            elseif key ~= nil and (not got or (type(text) == "string" and text ~= "")) then
                -- An absent key is not frozen: a later save may create it.
                -- Bytes that are present but not a current snapshot stay.
                blockKey(key)
            end
        elseif type(entry) == "table" and entry.children ~= nil then
            attachAlertGraphs(identity, entry.children)
        end
    end
end

-- A new key that is not a version-3 tree must not be replaced. An absent key
-- is not frozen: that is still the legacy document, or a scope not saved yet.
---@param key string
---@return boolean
local function scopeIsFrozen(key)
    if keyBlocked(key) then return true end
    if PersistentDB == nil then return false end
    local text
    local got = pcall(function() text = PersistentDB:GetString(key) end)
    if not got then
        blockKey(key)
        return true
    end
    if type(text) ~= "string" or text == "" then return false end
    local payload = decodeToken(text)
    if payload ~= nil and payload.version == SCOPE_DOC_VERSION and type(payload.entries) == "table" then
        return false
    end
    blockKey(key)
    return true
end

-- True is the only success. False, nil, and a throw leave the key.
---@param identity string
---@param id integer
---@return boolean
local function deleteStoredAlert(identity, id)
    local key = alertStorageKey(identity, id)
    if key == nil or PersistentDB == nil then return false end
    local ok, deleted = pcall(function() return PersistentDB:Delete(key) end)
    if not ok or deleted ~= true then
        if log ~= nil then
            local why = ok and ("Delete returned " .. tostring(deleted)) or tostring(deleted)
            log("Watchdog: failed to delete alert key '" .. key .. "': " .. why)
        end
        return false
    end
    blockedSet()[key] = nil
    return true
end

-- The queue in ScopeEdits deletes one key per step. A failed delete leaves
-- the key and still counts as finished: the tree write already dropped the row.
---@param identity string
---@param id integer
---@return boolean
function Store.DeleteAlertKey(identity, id)
    deleteStoredAlert(identity, id)
    return true
end

---@param identity string
---@param entry Watchdog.Entry
---@return boolean
---@return "size"|"failed"|nil reason
function Store.SaveAlert(identity, entry)
    if type(entry) ~= "table" or entry.kind ~= "alert" then return false, "failed" end
    local scopeKey = scopeStorageKey(identity)
    if scopeKey ~= nil and scopeIsFrozen(scopeKey) then return false, "failed" end
    local key = alertStorageKey(identity, entry.id)
    if key == nil or keyBlocked(key) then return false, "failed" end
    return writeToken(key, {
        version = ALERT_DOC_VERSION,
        graph = entry.graph,
        layout = entry.layout or {},
    })
end

---@param identity string
---@param doc Watchdog.Bucket
---@return boolean
---@return "size"|"failed"|nil reason
function Store.SaveScope(identity, doc)
    local key = scopeStorageKey(identity)
    if key == nil or type(doc) ~= "table" then return false, "failed" end
    if scopeIsFrozen(key) then return false, "failed" end
    local entries = {}
    for i, entry in ipairs(doc.entries or {}) do
        entries[i] = treeEntry(entry)
    end
    local payload = {
        version = SCOPE_DOC_VERSION,
        entries = entries,
    }
    return writeToken(key, payload)
end

-- One alert changed. A scope that already has its key writes that alert and
-- leaves every other graph alone. While the new key is still absent, every
-- alert has to be stored before the tree, or the next load would list a graph
-- that was never written.
---@param identity string
---@param doc Watchdog.Bucket
---@param entry Watchdog.Entry
---@return boolean
---@return "size"|"failed"|nil reason
---@return string|nil name
function Store.SaveEditedAlert(identity, doc, entry)
    if Store.ScopeStorage(identity) ~= "split" then
        return Store.PersistScope(identity, doc)
    end
    return Store.SaveAlert(identity, entry)
end

-- The tree changed and no graph did. Same split: the scope key alone. A scope
-- still on the legacy document stores every alert first, then the tree.
-- While a batch owns the disk, queue the tree behind the alert keys it names.
---@param identity string
---@param doc Watchdog.Bucket
---@return boolean
---@return "size"|"failed"|nil reason
---@return string|nil name
function Store.SaveTree(identity, doc)
    if Store.ScopeStorage(identity) ~= "split" then
        return Store.PersistScope(identity, doc)
    end
    if Store.WriteBusy() then
        local ok, reason = Store.CommitWrites({
            alerts = {},
            scopes = { { key = identity, doc = doc } },
            deletes = {},
        })
        return ok == true, reason
    end
    return Store.SaveScope(identity, doc)
end

-- The tree no longer names these alerts. Write that tree first. Only a scope
-- that already had its key has alert keys to delete, and only after the tree
-- write returns true. A failed delete leaves the key. The alert stays out of
-- the tree either way.
---@param identity string
---@param doc Watchdog.Bucket
---@param ids integer[]
---@return boolean
---@return "size"|"failed"|nil reason
---@return string|nil name
function Store.RemoveAlerts(identity, doc, ids)
    if Store.ScopeStorage(identity) ~= "split" then
        return Store.PersistScope(identity, doc)
    end
    local ok, reason = Store.SaveScope(identity, doc)
    if not ok then return false, reason end
    for _, id in ipairs(ids or {}) do
        deleteStoredAlert(identity, id)
    end
    return true
end

-- Destination alert keys first, then the destination tree, then the source
-- tree, then each source key. A failed write stops before the delete, so the
-- source tree still names a graph that is still stored. A failed delete leaves
-- the source key. The same id in two scopes is two keys.
---@param srcIdentity string
---@param srcDoc Watchdog.Bucket
---@param destIdentity string
---@param destDoc Watchdog.Bucket
---@param destEntries Watchdog.Entry[]
---@param srcIds integer[]
---@return boolean
---@return "size"|"failed"|nil reason
---@return string|nil name
function Store.TransferAlerts(srcIdentity, srcDoc, destIdentity, destDoc, destEntries, srcIds)
    if Store.ScopeStorage(destIdentity) == "split" then
        for _, entry in ipairs(destEntries or {}) do
            local ok, reason = Store.SaveAlert(destIdentity, entry)
            if not ok then return false, reason, entry.name end
        end
        local ok, reason = Store.SaveScope(destIdentity, destDoc)
        if not ok then return false, reason end
    else
        local ok, reason, name = Store.PersistScope(destIdentity, destDoc)
        if not ok then return false, reason, name end
    end
    if Store.ScopeStorage(srcIdentity) ~= "split" then
        return Store.PersistScope(srcIdentity, srcDoc)
    end
    local ok, reason = Store.SaveScope(srcIdentity, srcDoc)
    if not ok then return false, reason end
    for _, id in ipairs(srcIds or {}) do
        deleteStoredAlert(srcIdentity, id)
    end
    return true
end

-- Off in tests, so a save still finishes inside the call. main turns it on.
-- Disk migration reads this too: with the budget on, startup only enqueues.
local writeBudget = false

-- Only the old numeric character keys are still documents. A display-name
-- `player_*` key is not a scope.
---@param identity string
---@return boolean
local function legacyIdentity(identity)
    return identity == "global" or (type(identity) == "string" and identity:match("^player_%d+$") ~= nil)
end

-- "split" is a version-3 tree already on disk. "unreadable" must not be written.
-- "legacy" is the old document. "absent" has neither.
---@param identity string
---@return "split"|"legacy"|"unreadable"|"absent"
function Store.ScopeStorage(identity)
    local key = scopeStorageKey(identity)
    if key == nil or PersistentDB == nil then return "absent" end
    if scopeIsFrozen(key) then return "unreadable" end
    local text
    local got = pcall(function() text = PersistentDB:GetString(key) end)
    if not got then return "unreadable" end
    if type(text) == "string" and text ~= "" then return "split" end
    if legacyIdentity(identity) then return "legacy" end
    return "absent"
end

-- Decoding every alert graph in the plugin script can cross the client's
-- 1000ms callback limit. The tree is one token. Graphs wait for logic ticks.
Store.LOADS_PER_TICK = 2

local loadQueue = {}

---@param entries Watchdog.Entry[]|nil
---@param names string[]
local function collectUnread(entries, names)
    for _, entry in ipairs(entries or {}) do
        if type(entry) == "table" and entry.kind == "alert" and type(entry.graph) ~= "table" then
            names[#names + 1] = entry.name or "Alert"
        elseif type(entry) == "table" and entry.children ~= nil then
            collectUnread(entry.children, names)
        end
    end
end

---@param identity string
---@param entry Watchdog.Entry
---@return Watchdog.RestoredAlert|nil alert
---@return string|nil unreadName
local function restoreQueuedAlert(identity, entry)
    attachAlertGraphs(identity, { entry })
    local restored = {}
    migrateSavedGraphs({ entry }, identity, restored)
    if type(entry.graph) ~= "table" then
        return nil, entry.name or "Alert"
    end
    return restored[1], nil
end

---@param job table
---@param alert Watchdog.RestoredAlert|nil
---@param unreadName string|nil
local function finishLoadJob(job, alert, unreadName)
    local batch = job.batch
    batch.left = batch.left - 1
    if unreadName ~= nil then
        batch.unread[#batch.unread + 1] = unreadName
    end
    if alert ~= nil and job.onOne ~= nil then
        job.onOne(alert)
    end
    if batch.left == 0 and batch.onDone ~= nil then
        batch.onDone(batch.unread)
    end
end

---@param job table
---@return boolean armed
---@return boolean skipped
local function runLoadJob(job)
    if job.alive ~= nil and not job.alive() then
        finishLoadJob(job, nil, nil)
        return false, true
    end
    local alert, unreadName = restoreQueuedAlert(job.identity, job.entry)
    finishLoadJob(job, alert, unreadName)
    return alert ~= nil, false
end

---@param identity string
local function cancelLoadIdentity(identity)
    local kept = {}
    local dropped = {}
    for _, job in ipairs(loadQueue) do
        if job.identity == identity then
            dropped[#dropped + 1] = job
        else
            kept[#kept + 1] = job
        end
    end
    loadQueue = kept
    for _, job in ipairs(dropped) do
        finishLoadJob(job, nil, nil)
    end
end

--- Tree only. The fourth value is true when alert graphs are still on their
--- own keys. `LoadScope` restores those immediately. The client load queues
--- them and pumps two per logic tick.
---@param identity string
---@return Watchdog.Bucket doc
---@return string[]|nil unreadNames
---@return "unreadable"|nil problem
---@return boolean split
function Store.ReadScopeTree(identity)
    if PersistentDB == nil then return Store.Empty(), nil, nil, false end
    local key = scopeStorageKey(identity)
    if key == nil then return Store.Empty(), nil, nil, false end
    local text
    local got = pcall(function() text = PersistentDB:GetString(key) end)
    if not got then
        blockKey(key)
        return Store.Empty(), nil, "unreadable", false
    end
    if type(text) ~= "string" or text == "" then
        if legacyIdentity(identity) then
            local doc = Store.LoadKey(identity)
            -- LoadKey already ran Deserialize. Drop the graphs it left in
            -- memory. The startup copy did not save the split keys, so the
            -- next launch will not arm them. These graphs would fire if they stayed.
            if WatchdogMigrations.Bound() ~= nil then
                local unread = {}
                local function disarm(entries)
                    for _, entry in ipairs(entries or {}) do
                        if type(entry) == "table" then
                            if entry.kind == "alert" and type(entry.graph) == "table" then
                                unread[#unread + 1] = entry.name or "Alert"
                                entry.graph = nil
                                entry.layout = nil
                            end
                            if entry.children ~= nil then
                                disarm(entry.children)
                            end
                        end
                    end
                end
                disarm(doc.entries)
                if #unread > 0 then
                    return doc, unread, nil, false
                end
            end
            return doc, nil, nil, false
        end
        return Store.Empty(), nil, nil, false
    end
    local payload = decodeToken(text)
    if payload == nil or type(payload.entries) ~= "table" then
        blockKey(key)
        return Store.Empty(), nil, "unreadable", false
    end
    local relation = DocIntegers.classify(payload.version, SCOPE_DOC_VERSION)
    if relation == "above" or relation == "missing" then
        blockKey(key)
        return Store.Empty(), nil, "unreadable", false
    end
    -- Stamp before a later attach clears graphs on the same tables. The write
    -- is the integer only. Entries are already the ones that were on disk.
    if relation == "below" then
        payload.version = SCOPE_DOC_VERSION
        writeToken(key, payload)
    end
    stripEntryNames(payload.entries)
    -- Not part of this document. The legacy migration is what copies it.
    payload.infoboxAnchor = nil
    return payload, nil, nil, true
end

---@param identity string
---@return Watchdog.Bucket doc
---@return string[]|nil unreadNames
---@return "unreadable"|nil problem
---@return Watchdog.RestoredAlert[] restored  # live graphs from this load, in tree order
function Store.LoadScope(identity)
    local doc, unread, problem, split = Store.ReadScopeTree(identity)
    if not split then
        return doc, unread, problem, {}
    end
    attachAlertGraphs(identity, doc.entries)
    local restored = {}
    migrateSavedGraphs(doc.entries, identity, restored)
    local names = {}
    collectUnread(doc.entries, names)
    return doc, names, nil, restored
end

--- Queue one restore per alert leaf. A character queue replaces any other
--- character still waiting. An alert removed from `doc` before its turn is
--- skipped. `onDone` receives the names that decoded as unreadable.
---@param identity string
---@param doc Watchdog.Bucket
---@param onOne (fun(alert: Watchdog.RestoredAlert))|nil
---@param onDone (fun(unread: string[]))|nil
---@param alive (fun(): boolean)|nil
function Store.QueueAlertLoads(identity, doc, onOne, onDone, alive)
    if identity ~= "global" then
        local seen = {}
        for _, job in ipairs(loadQueue) do
            if job.identity ~= "global" then
                seen[job.identity] = true
            end
        end
        for id in pairs(seen) do
            cancelLoadIdentity(id)
        end
    end
    local jobs = {}
    local function walk(entries)
        for _, entry in ipairs(entries or {}) do
            if type(entry) == "table" and entry.kind == "alert" then
                jobs[#jobs + 1] = entry
            elseif type(entry) == "table" and entry.children ~= nil then
                walk(entry.children)
            end
        end
    end
    walk(doc.entries)
    if #jobs == 0 then
        if onDone ~= nil then onDone({}) end
        return
    end
    local batch = { left = #jobs, unread = {}, onDone = onDone }
    for _, entry in ipairs(jobs) do
        loadQueue[#loadQueue + 1] = {
            identity = identity,
            entry = entry,
            onOne = onOne,
            batch = batch,
            alive = function()
                if alive ~= nil and not alive() then return false end
                return Store.FindById(doc, entry.id) ~= nil
            end,
        }
    end
end

--- Restore up to `limit` queued graphs. A skipped alert (gone, or its scope
--- discarded) does not use a slot. Returns how many graphs were decoded.
---@param limit integer|nil
---@return integer
function Store.PumpAlertLoads(limit)
    -- Deserialize and migration writes must not share a tick. The copy
    -- batch finishes or fails before any queued graph is restored.
    if Store.DiskMigrationBusy() then return 0 end
    local cap = limit or Store.LOADS_PER_TICK
    local decoded = 0
    while decoded < cap and loadQueue[1] ~= nil do
        local job = table.remove(loadQueue, 1)
        local _, skipped = runLoadJob(job)
        if not skipped then
            decoded = decoded + 1
        end
    end
    return decoded
end

--- Decode one queued alert now. A click uses this so that row opens without
--- waiting for its turn. One graph stays inside the click's second.
---@param identity string
---@param id integer
---@return boolean armed
function Store.RunQueuedAlert(identity, id)
    if Store.DiskMigrationBusy() then return false end
    for i, job in ipairs(loadQueue) do
        if job.identity == identity and job.entry.id == id then
            table.remove(loadQueue, i)
            return runLoadJob(job)
        end
    end
    return false
end

--- Drop queued restores without decoding them. Tests use this between cases.
---@param identity string|nil
function Store.CancelAlertLoads(identity)
    if identity == nil then
        local jobs = loadQueue
        loadQueue = {}
        for _, job in ipairs(jobs) do
            finishLoadJob(job, nil, nil)
        end
        return
    end
    cancelLoadIdentity(identity)
end

-- The new key is absent, so this scope still lives on the legacy document.
-- An unreadable new key is not absent: nothing here may replace it.
---@param identity string
---@return boolean
local function newScopeAbsent(identity)
    local key = scopeStorageKey(identity)
    if key == nil or PersistentDB == nil or scopeIsFrozen(key) then return false end
    local got, text = Store.ReadString(key)
    if not got then return false end
    return type(text) ~= "string" or text == ""
end

-- Alert tokens first. The scope key is written only after every one of them
-- is stored, so a later load never lists an alert whose graph was not written.
-- The legacy key is not written or deleted. It stays the pre-migration snapshot.
---@param identity string
---@return { identity: string, reason: "size"|"failed", name: string|nil }|nil
local function migrateIdentity(identity)
    if not legacyIdentity(identity) or not newScopeAbsent(identity) then return nil end
    local got, text = Store.ReadString(identity)
    if not got or type(text) ~= "string" or text == "" then return nil end
    -- Bytes that do not decode are not an empty tree. Creating the new key
    -- would hide them, and the next startup would not try again.
    local c = codec()
    local decodedOk, decoded = false, nil
    if c ~= nil then
        decodedOk, decoded = pcall(function() return c.decode(text) end)
    end
    if not decodedOk or type(decoded) ~= "table" then
        if log ~= nil then
            log("Watchdog: saved bucket '" .. identity .. "' unreadable, left on disk - " .. tostring(decoded))
        end
        return nil
    end
    local doc = Store.LoadKey(identity)
    local ok, reason, name = Store.PersistScope(identity, doc)
    if not ok then
        return { identity = identity, reason = reason or "failed", name = name }
    end
    return nil
end

-- A non-empty legacy value that does not decode must not gain a new key.
-- An empty in-memory tree with no legacy document is not a save: writing one
-- would make the next startup skip migration. The infobox position has its
-- own key, so it is not a reason to create the scope.
---@param identity string
---@param doc Watchdog.Bucket
---@return boolean blocked
---@return boolean inventing
local function emptyWriteGuard(identity, doc)
    if not newScopeAbsent(identity) or not legacyIdentity(identity) then
        return false, false
    end
    local got, text = Store.ReadString(identity)
    if not got then return true, false end
    if type(text) ~= "string" or text == "" then
        local hasEntries = type(doc.entries) == "table" and #doc.entries > 0
        return false, not hasEntries
    end
    local c = codec()
    local decodedOk, decoded = false, nil
    if c ~= nil then
        decodedOk, decoded = pcall(function() return c.decode(text) end)
    end
    if not decodedOk or type(decoded) ~= "table" then
        return true, false
    end
    return false, false
end

-- Writes every alert key, then the scope key. While the scope key is absent
-- this is the migration: one alert that does not fit leaves that key absent
-- and does not touch the legacy document. A later save of a scope that already
-- has its key uses the same writes and still does not touch the legacy key.
---@param identity string
---@param doc Watchdog.Bucket
---@return boolean
---@return "size"|"failed"|nil reason
---@return string|nil name
function Store.PersistScope(identity, doc)
    if type(doc) ~= "table" then return false, "failed" end
    local key = scopeStorageKey(identity)
    if key == nil or scopeIsFrozen(key) then return false, "failed" end
    local blocked, inventing = emptyWriteGuard(identity, doc)
    if blocked then return false, "failed" end
    if inventing then return true end
    if identity == "global" and newScopeAbsent(identity) then
        if not moveInfoboxAnchor(doc) then
            return false, "failed"
        end
    end
    for _, entry in ipairs(Store.Leaves(doc)) do
        local ok, reason = Store.SaveAlert(identity, entry)
        if not ok then
            return false, reason or "failed", entry.name
        end
    end
    local ok, reason = Store.SaveScope(identity, doc)
    if not ok then
        return false, reason or "failed"
    end
    return true
end

-- Nil means the list itself failed. Callers still migrate `global`, and the
-- current character once the bucket loader knows the tracking id.
---@return string[]|nil
local function listStorageKeys()
    if PersistentDB == nil or type(PersistentDB.IterateEntries) ~= "function" then
        return nil
    end
    local keys = {}
    local ok = pcall(function()
        PersistentDB:IterateEntries(function(key)
            if type(key) == "string" then
                keys[#keys + 1] = key
            end
        end)
    end)
    if not ok then return nil end
    return keys
end

-- Disk-migration jobs waiting for a logic tick. Startup only lists and
-- enqueues. A later tick decodes one document or writes two keys.
local diskJobs = {}
local diskJobAt = 1
local diskDecoded = nil
local diskWrites = {}
local diskFailures = {}
local diskQueued = 0
local diskFinished = 0
-- Identities whose copy already failed this session. The load that arms
-- that character shows the dialog. The next startup retries.
local diskFailedIds = {}

local function resetDiskMigration()
    diskJobs = {}
    diskJobAt = 1
    diskDecoded = nil
    diskWrites = {}
    diskFailures = {}
    diskQueued = 0
    diskFinished = 0
    diskFailedIds = {}
end

-- True while a listed copy is still waiting to decode or write. The load
-- queue stays idle until this is false.
---@return boolean
function Store.DiskMigrationBusy()
    return diskJobs[diskJobAt] ~= nil or diskDecoded ~= nil or diskWrites[1] ~= nil
end

---@return integer done
---@return integer total
function Store.DiskMigrationProgress()
    return diskFinished, diskQueued
end

-- Failures from jobs that already finished. The caller shows a global
-- failure and logs a character failure.
---@return { identity: string, reason: "size"|"failed", name: string|nil }[]
function Store.TakeDiskMigrationFailures()
    local failures = diskFailures
    diskFailures = {}
    return failures
end

-- A missing new key plus a non-empty legacy value is work. The bytes are
-- not decoded here.
---@param identity string
---@return boolean
local function diskCopyNeeded(identity)
    if not legacyIdentity(identity) or not newScopeAbsent(identity) then return false end
    local got, text = Store.ReadString(identity)
    return got and type(text) == "string" and text ~= ""
end

---@param identity string
---@return boolean
local function diskJobQueued(identity)
    if diskDecoded ~= nil and diskDecoded.identity == identity then return true end
    for i = diskJobAt, #diskJobs do
        if diskJobs[i].identity == identity then return true end
    end
    return false
end

---@param identity string
local function enqueueDiskJob(identity)
    if diskJobQueued(identity) or not diskCopyNeeded(identity) then return end
    diskJobs[#diskJobs + 1] = { kind = "scope", identity = identity }
    diskQueued = diskQueued + 1
end

-- presets.lua requires Store, so this module cannot require it at load.
-- The helper is fetched on the first preset job.
local function presetsModule()
    return require("src/presets")
end

local function enqueuePresetJob()
    if diskJobQueued("presets") then return end
    if not presetsModule().NeedsLegacyCopy() then return end
    diskJobs[#diskJobs + 1] = { kind = "presets", identity = "presets" }
    diskQueued = diskQueued + 1
end

-- The client ends a callback at 1000ms. pcall catches that error string.
---@param err any
---@return boolean
local function isCallbackTimeout(err)
    local text = tostring(err)
    return text:find("Maximum function execution time", 1, true) ~= nil
        or text:find("1000 ms", 1, true) ~= nil
end

-- JSON only. Graphs and Layout stay as they sit. Deserialize waits for the
-- load queue after the copy batch.
---@param identity string
---@return Watchdog.Bucket|nil doc
---@return "unreadable"|"timeout"|nil problem
local function decodeLegacyDocument(identity)
    -- A GetString throw is a callback failure of the read, same as a timeout.
    local got, text = Store.ReadString(identity)
    if not got then return nil, "timeout" end
    if type(text) ~= "string" or text == "" then return nil, "unreadable" end
    local c = codec()
    if c == nil then return nil, "unreadable" end
    local decodedOk, decoded = pcall(function() return c.decode(text) end)
    if not decodedOk then
        -- A 1000ms kill during decode is a failed copy of this job.
        -- Invalid JSON is an unreadable document: log, create no new key.
        if isCallbackTimeout(decoded) then
            if log ~= nil then
                log("Watchdog: saved bucket '" .. identity .. "' decode failed - " .. tostring(decoded))
            end
            return nil, "timeout"
        end
        if log ~= nil then
            log("Watchdog: saved bucket '" .. identity .. "' unreadable, left on disk - " .. tostring(decoded))
        end
        return nil, "unreadable"
    end
    if type(decoded) ~= "table" then
        if log ~= nil then
            log("Watchdog: saved bucket '" .. identity .. "' unreadable, left on disk - " .. tostring(decoded))
        end
        return nil, "unreadable"
    end
    decoded.version = decoded.version or DOC_VERSION
    decoded.entries = decoded.entries or {}
    stripEntryNames(decoded.entries)
    return decoded, nil
end

---@param identity string
---@param reason "size"|"failed"
---@param name string|nil
local function noteDiskFailure(identity, reason, name)
    diskFailures[#diskFailures + 1] = { identity = identity, reason = reason, name = name }
    diskFailedIds[identity] = true
    if log ~= nil then
        log("Watchdog: could not migrate scope '" .. tostring(identity) .. "'")
    end
end

local function finishDiskJob()
    diskDecoded = nil
    diskWrites = {}
    diskJobAt = diskJobAt + 1
    diskFinished = diskFinished + 1
end

-- Writes for one scope: infobox when this is global, then each alert key,
-- then the scope key. The scope key is last so a later load never lists an
-- alert whose graph was not written.
---@param identity string
---@param doc Watchdog.Bucket
local function queueDiskWrites(identity, doc)
    diskWrites = {}
    if identity == "global" then
        diskWrites[#diskWrites + 1] = function()
            if not moveInfoboxAnchor(doc) then
                return false, "failed"
            end
            return true
        end
    end
    for _, entry in ipairs(Store.Leaves(doc)) do
        local saved = entry
        diskWrites[#diskWrites + 1] = function()
            local ok, reason = Store.SaveAlert(identity, saved)
            if not ok then return false, reason or "failed", saved.name end
            return true
        end
    end
    diskWrites[#diskWrites + 1] = function()
        local ok, reason = Store.SaveScope(identity, doc)
        if not ok then return false, reason or "failed" end
        return true
    end
end

-- Payload keys first. The index is written only after every payload is
-- stored, so the library never lists a preset whose graph was not written.
---@param doc Watchdog.PresetDoc
local function queuePresetWrites(doc)
    diskWrites = {}
    for _, preset in ipairs(doc.presets or {}) do
        local saved = preset
        diskWrites[#diskWrites + 1] = function()
            local ok, reason = presetsModule().WriteCopiedPayload(saved)
            if not ok then return false, reason or "failed", saved.name end
            return true
        end
    end
    diskWrites[#diskWrites + 1] = function()
        local ok, reason = presetsModule().WriteCopiedIndex(doc)
        if not ok then return false, reason or "failed" end
        return true
    end
end

-- One tick: decode the next document, or write two keys. Never both.
local function pumpDiskMigration()
    if diskDecoded == nil and diskWrites[1] == nil then
        local job = diskJobs[diskJobAt]
        if job == nil then return end
        local doc, problem
        if job.kind == "presets" then
            doc, problem = presetsModule().DecodeLegacyCopy()
        else
            doc, problem = decodeLegacyDocument(job.identity)
        end
        if doc == nil then
            -- An unreadable scope stays a log line and creates no new key.
            -- An unreadable preset library is a failed copy, matching the
            -- save dialog the synchronous library copy already showed.
            if problem == "timeout" or job.kind == "presets" then
                noteDiskFailure(job.identity, "failed", nil)
            end
            finishDiskJob()
            return
        end
        diskDecoded = { identity = job.identity, doc = doc }
        if job.kind == "presets" then
            queuePresetWrites(doc)
        else
            queueDiskWrites(job.identity, doc)
        end
        return
    end
    local wrote = 0
    while wrote < Store.WRITES_PER_TICK and diskWrites[1] ~= nil do
        local step = table.remove(diskWrites, 1)
        local ok, reason, name = step()
        if not ok then
            local identity = diskDecoded and diskDecoded.identity or (diskJobs[diskJobAt] and diskJobs[diskJobAt].identity)
            noteDiskFailure(identity, reason or "failed", name)
            finishDiskJob()
            return
        end
        wrote = wrote + 1
    end
    if diskWrites[1] == nil then
        finishDiskJob()
    end
end

-- Keys are copied out of IterateEntries before any migration write. A failed
-- list still migrates `global` and presets. Numeric character keys are
-- migrated from that copy. A display-name `player_*` key is not read.
-- Tracking permission is not consulted: the id is already in the key.
-- With the write budget on, the copies are only enqueued, in that order.
---@return { identity: string, reason: "size"|"failed", name: string|nil }[]
function Store.MigrateListed()
    local listed = listStorageKeys()
    local failures = {}
    local function take(identity)
        local fail = migrateIdentity(identity)
        if fail ~= nil then
            failures[#failures + 1] = fail
            -- This character is not armed yet. The load that arms it shows
            -- the dialog. Until then the failure is only a log line, and the
            -- next key in the list still migrates.
            if log ~= nil then
                log("Watchdog: could not migrate scope '" .. tostring(identity) .. "'")
            end
        end
    end
    if writeBudget == true then
        enqueueDiskJob("global")
        enqueuePresetJob()
        if listed ~= nil then
            for _, key in ipairs(listed) do
                if key:match("^player_%d+$") ~= nil then
                    enqueueDiskJob(key)
                end
            end
        end
        return failures
    end
    take("global")
    if listed ~= nil then
        for _, key in ipairs(listed) do
            if key:match("^player_%d+$") ~= nil then
                take(key)
            end
        end
    end
    return failures
end

-- The bucket loader calls this once it knows the tracking id. A character the
-- startup list never saw still moves here. An identity that already has its
-- new key is left alone. With the budget on, a needed copy is only enqueued
-- when it is not already in the batch. The loader waits for that batch.
---@param identity string
---@return { identity: string, reason: "size"|"failed", name: string|nil }|nil
function Store.MigrateScope(identity)
    if writeBudget == true then
        if diskFailedIds[identity] then return nil end
        enqueueDiskJob(identity)
        return nil
    end
    return migrateIdentity(identity)
end

-- The client ends a Lua callback at 1000ms, and time inside SetString counts.
-- Import, bulk delete, and a large move used to commit every key in that click.
-- Two commits per tick stay under the second. Shutdown is the only full drain.
Store.WRITES_PER_TICK = 2
local writeAlerts = {}
local writeAlertIds = {}
local writeScopes = {}
local writeDeletes = {}
local writeWaiters = {}
local writeError = nil
local writeErrorWaiters = nil
-- Steps added to the current disk batch, and how many of those ran.
-- The import dialog reads these while the queue drains.
local writeQueued = 0
local writeFinished = 0

--- Turn on the two-commits-per-tick budget. Client startup does this.
function Store.EnableWriteBudget()
    writeBudget = true
end

--- Tests share this module. Drop the budget and any leftover batch so the
--- next case still finishes a save inside the call.
function Store.ResetWriteQueue()
    writeBudget = false
    writeAlerts = {}
    writeAlertIds = {}
    writeScopes = {}
    writeDeletes = {}
    writeWaiters = {}
    writeError = nil
    writeErrorWaiters = nil
    writeQueued = 0
    writeFinished = 0
    resetDiskMigration()
end

local function writePending()
    return writeAlerts[1] ~= nil
        or writeScopes[1] ~= nil
        or writeDeletes[1] ~= nil
end

-- True while a batch still owns the disk, including the tick that only
-- delivers the finished callback. Autosave must not commit on that tick.
---@return boolean
function Store.WriteBusy()
    return writeError ~= nil or writePending() or writeWaiters[1] ~= nil
        or Store.DiskMigrationBusy()
end

local function resetWriteProgress()
    writeQueued = 0
    writeFinished = 0
end

local function noteWriteQueued()
    writeQueued = writeQueued + 1
end

-- Idle is 0, 0. The import dialog reads this while the queue drains.
---@return integer done
---@return integer total
function Store.WriteProgress()
    return writeFinished, writeQueued
end

---@param key string
---@param id integer|nil
---@param step fun(): boolean, string|nil
function Store.EnqueueAlertWrite(key, id, step)
    local token = nil
    if id ~= nil then
        token = tostring(key) .. "\0" .. tostring(id)
        if writeAlertIds[token] then return end
        writeAlertIds[token] = true
    end
    writeAlerts[#writeAlerts + 1] = function()
        if token ~= nil then writeAlertIds[token] = nil end
        return step()
    end
    noteWriteQueued()
end

-- Latest tree wins. A scope already waiting keeps its place so a destination
-- scope still lands before the source scope, and before any key delete.
---@param key string
---@param doc Watchdog.Bucket
---@param after fun()|nil
local function markWriteScope(key, doc, after)
    for _, item in ipairs(writeScopes) do
        if item.key == key then
            item.doc = doc
            if after ~= nil then item.after = after end
            return
        end
    end
    writeScopes[#writeScopes + 1] = { key = key, doc = doc, after = after }
    noteWriteQueued()
end

-- Alerts, then scope trees, then deletes. A crash can leave an orphan key.
-- It cannot leave a tree row whose key was already deleted, and it cannot
-- leave a new row whose key was never written: the scope step runs only
-- after the alert steps queued ahead of it.
---@param opts { alerts: { key: string, id: integer|nil, run: fun(): boolean, string|nil }[], scopes: { key: string, doc: Watchdog.Bucket, after: fun()|nil }[], deletes: (fun(): boolean)[], onDone: (fun(ok: boolean, reason: string|nil))? }
---@return boolean ok
---@return string|nil reason
---@return boolean|string mode  # true when the scope write failed, "queued" when the tick budget took it
function Store.CommitWrites(opts)
    opts = opts or {}
    local alerts = opts.alerts or {}
    local scopes = opts.scopes or {}
    local deletes = opts.deletes or {}
    local total = #alerts + #scopes + #deletes
    local defer = writeBudget == true and (Store.WriteBusy() or total > Store.WRITES_PER_TICK)
    if defer then
        for _, item in ipairs(alerts) do
            Store.EnqueueAlertWrite(item.key, item.id, item.run)
        end
        for _, scope in ipairs(scopes) do
            markWriteScope(scope.key, scope.doc, scope.after)
        end
        for _, step in ipairs(deletes) do
            writeDeletes[#writeDeletes + 1] = step
            noteWriteQueued()
        end
        if opts.onDone ~= nil then
            writeWaiters[#writeWaiters + 1] = opts.onDone
        end
        return true, nil, "queued"
    end
    for _, item in ipairs(alerts) do
        local ok, reason = item.run()
        if not ok then return false, reason, false end
    end
    for _, scope in ipairs(scopes) do
        local ok, reason = Store.SaveScope(scope.key, scope.doc)
        if not ok then return false, reason, true end
        if scope.after ~= nil then scope.after() end
    end
    for _, step in ipairs(deletes) do
        step()
    end
    return true, nil, false
end

---@param ok boolean
---@param reason string|nil
local function finishWriteWaiters(ok, reason)
    local waiters = writeWaiters
    writeWaiters = {}
    resetWriteProgress()
    for _, fn in ipairs(waiters) do
        fn(ok, reason)
    end
end

local function failWrites(reason)
    writeAlerts = {}
    writeAlertIds = {}
    writeScopes = {}
    writeDeletes = {}
    -- Snapshot the waiters that belong to this batch. A save that arrives
    -- before the dialog tick must not be told this batch failed.
    writeError = reason or "failed"
    writeErrorWaiters = writeWaiters
    writeWaiters = {}
end

local function runOneWriteStep()
    local step = table.remove(writeAlerts, 1)
    if step ~= nil then
        local ok, reason = step()
        if not ok then
            failWrites(reason)
            return false
        end
        writeFinished = writeFinished + 1
        return true
    end
    local scope = table.remove(writeScopes, 1)
    if scope ~= nil then
        local ok, reason = Store.SaveScope(scope.key, scope.doc)
        if not ok then
            failWrites(reason)
            return false
        end
        if scope.after ~= nil then scope.after() end
        writeFinished = writeFinished + 1
        return true
    end
    local deleteStep = table.remove(writeDeletes, 1)
    if deleteStep ~= nil then
        deleteStep()
        writeFinished = writeFinished + 1
        return true
    end
    return false
end

--- A few commits, then return. The callback that finishes a batch does no
--- sqlite of its own; the dialog and the manager rebuild land on the next tick.
function Store.PumpWrites()
    if Store.DiskMigrationBusy() then
        pumpDiskMigration()
        return
    end
    if writeError ~= nil then
        local reason = writeError
        local waiters = writeErrorWaiters or {}
        writeError = nil
        writeErrorWaiters = nil
        resetWriteProgress()
        for _, fn in ipairs(waiters) do
            fn(false, reason)
        end
        return
    end
    if not writePending() then
        if writeWaiters[1] ~= nil then
            finishWriteWaiters(true)
        else
            resetWriteProgress()
        end
        return
    end
    local wrote = 0
    while wrote < Store.WRITES_PER_TICK and writePending() do
        if not runOneWriteStep() then return end
        wrote = wrote + 1
    end
end

--- Process exit. The one-second hook can still fire if a lot is queued; the
--- caller pcalls this. Waiters are dropped so shutdown does not rebuild UI.
function Store.FlushWrites()
    local guard = 0
    while Store.DiskMigrationBusy() and guard < 100000 do
        guard = guard + 1
        pumpDiskMigration()
    end
    guard = 0
    while writePending() and guard < 100000 do
        guard = guard + 1
        if not runOneWriteStep() then break end
    end
    writeWaiters = {}
    writeErrorWaiters = nil
    writeError = nil
    writeAlertIds = {}
    resetWriteProgress()
end

return Store
