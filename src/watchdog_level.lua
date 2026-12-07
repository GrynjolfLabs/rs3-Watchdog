-- Watchdog's cursor on a saved graph. Registered beside the node types.
-- LibNodeGraph runs every registered function, including Std's when Std has
-- one. This file never names Std and never writes a LibNodeGraphStd key.

local DropDismissOn = require("src/drop_dismiss_on")
local RewriteEntitySpawn = require("src/rewrite_entity_spawn")

local WatchdogLevel = {}

local KEY = "Watchdog"
local CURRENT = 2

---@type LibNodeGraph.Registry|nil
local bound

-- A missing key is level 0, same as LibNodeGraph's contract for a plugin cursor.
-- The comparison is the plugin's. LibNodeGraph does not read the integer.
---@param data LibNodeGraph.SerializedGraph
---@return number
local function savedLevel(data)
    if type(data.migrations) == "table" and data.migrations[KEY] ~= nil then
        return data.migrations[KEY]
    end
    return 0
end

---@param value any
---@return any
local function clone(value)
    if type(value) ~= "table" then return value end
    local copy = {}
    for k, v in pairs(value) do
        copy[k] = clone(v)
    end
    return copy
end

---@param a any
---@param b any
---@return boolean
local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do
        if not same(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end

-- Put the snapshot back. A refusal must not leave a half-applied rewrite in
-- the table the caller still holds. The bytes on disk are a separate question.
-- The caller decides not to save.
---@param dest table
---@param src table
local function restore(dest, src)
    for k in pairs(dest) do
        dest[k] = nil
    end
    for k, v in pairs(src) do
        dest[k] = v
    end
end

-- Level 1 reads Dismiss On off the saved node. Level 2 reads a fixed Entity
-- Spawn kind. AddNode would otherwise fill Sticky false and drop a control
-- whose pin is gone. A level above current refuses before either step writes.
---@param data LibNodeGraph.SerializedGraph
---@param layout table|nil
---@param context table|nil
---@return boolean|nil
local function migrate(data, layout, context)
    if type(data) ~= "table" then
        return false
    end
    local saved = savedLevel(data)
    if saved > CURRENT then
        return false
    end
    if saved < CURRENT then
        if type(data.migrations) ~= "table" then
            data.migrations = {}
        end
        for n = saved + 1, CURRENT do
            if n == 1 then
                DropDismissOn.Apply(data, layout)
            elseif n == 2 then
                -- Only a Preset or a pack Alert Preset passes its Variable list.
                -- An Alert key and a pasted Entry pass no context, so no list
                -- is invented for them.
                local variables = type(context) == "table" and context.variables or nil
                RewriteEntitySpawn.Apply(data, variables)
            end
        end
        data.migrations[KEY] = CURRENT
    end
    return true
end

---@param registry LibNodeGraph.Registry
function WatchdogLevel.Register(registry)
    registry:RegisterMigrate(migrate)
end

-- Doors that do not take a registry (scope load, preset load) use this one.
-- main binds the same registry it registers node types on.
---@param registry LibNodeGraph.Registry|nil
function WatchdogLevel.Bind(registry)
    bound = registry
end

---@return LibNodeGraph.Registry|nil
function WatchdogLevel.Bound()
    return bound
end

--- Runs the shared walk on one saved graph.
--- "refused" restores `graph` and `layout` to the values passed in.
--- "changed" means a step wrote. "same" means the saved level was already current.
---@param registry LibNodeGraph.Registry|nil
---@param graph LibNodeGraph.SerializedGraph|nil
---@param layout table|nil
---@param context table|nil
---@return "skipped"|"refused"|"changed"|"same"
function WatchdogLevel.Walk(registry, graph, layout, context)
    if registry == nil or type(graph) ~= "table" then
        return "skipped"
    end
    local beforeGraph = clone(graph)
    local beforeLayout = clone(layout)
    local accepted = registry:Migrate(graph, layout, context)
    if accepted == false then
        restore(graph, beforeGraph)
        if type(layout) == "table" and type(beforeLayout) == "table" then
            restore(layout, beforeLayout)
        end
        return "refused"
    end
    if same(graph, beforeGraph) and same(layout, beforeLayout) then
        return "same"
    end
    return "changed"
end

return WatchdogLevel
