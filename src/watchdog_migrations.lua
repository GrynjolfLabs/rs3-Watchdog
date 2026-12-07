-- Watchdog's cursor on a saved graph. Registered beside the node types,
-- so LibNodeGraph runs it with every other migrate function.
-- The only key this file writes is migrations.Watchdog.

local DropDismissOn = require("src/drop_dismiss_on")
local RewriteEntitySpawn = require("src/rewrite_entity_spawn")
local Util = require("src/util")

local WatchdogMigrations = {}

local KEY = "Watchdog"
local CURRENT = 2

---@type LibNodeGraph.Registry|nil
local bound

-- A missing key is 0, same as LibNodeGraph's contract for a plugin cursor.
-- The comparison is the plugin's. LibNodeGraph does not read the integer.
---@param data LibNodeGraph.SerializedGraph
---@return number
local function stored(data)
    if type(data.migrations) == "table" and data.migrations[KEY] ~= nil then
        return data.migrations[KEY]
    end
    return 0
end

---@class Watchdog.WalkContext
---@field variables Watchdog.PresetVariable[]|nil

-- A refusal must not leave a half-applied rewrite in the caller's table.
-- This does not write PersistentDB. The caller decides whether to save.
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

-- 1 reads Dismiss On off the saved node. 2 reads a fixed Entity Spawn kind.
-- AddNode would otherwise fill Sticky false and drop a control whose pin is
-- gone. An integer above current refuses before either step writes.
---@param data LibNodeGraph.SerializedGraph
---@param layout Watchdog.LayoutArray|nil
---@param context table|nil
---@return boolean|nil
local function migrate(data, layout, context)
    if type(data) ~= "table" then
        return false
    end
    local cursor = stored(data)
    if cursor > CURRENT then
        return false
    end
    if cursor < CURRENT then
        if type(data.migrations) ~= "table" then
            data.migrations = {}
        end
        for n = cursor + 1, CURRENT do
            if n == 1 then
                DropDismissOn.Apply(data, layout)
            elseif n == 2 then
                -- An Alert key and a pasted Entry pass no context, so this
                -- step has no Variable list to edit.
                ---@type Watchdog.PresetVariable[]|nil
                local variables
                if type(context) == "table" then
                    ---@cast context Watchdog.WalkContext
                    variables = context.variables
                end
                RewriteEntitySpawn.Apply(data, variables)
            end
        end
        data.migrations[KEY] = CURRENT
    end
    return true
end

---@param registry LibNodeGraph.Registry
function WatchdogMigrations.Register(registry)
    registry:RegisterMigrate(migrate)
end

-- Scope load and preset load do not take a registry. They use this binding.
-- main binds the same registry it registers node types on.
---@param registry LibNodeGraph.Registry|nil
function WatchdogMigrations.Bind(registry)
    bound = registry
end

---@return LibNodeGraph.Registry|nil
function WatchdogMigrations.Bound()
    return bound
end

-- "refused" puts graph and layout back. "changed" means a step wrote.
-- "same" means the saved integer was already current. "skipped" means
-- there was no registry or no graph.
---@param registry LibNodeGraph.Registry|nil
---@param graph LibNodeGraph.SerializedGraph|nil
---@param layout Watchdog.LayoutArray|nil
---@param context Watchdog.WalkContext|nil
---@return "skipped"|"refused"|"changed"|"same"
function WatchdogMigrations.Walk(registry, graph, layout, context)
    if registry == nil or type(graph) ~= "table" then
        return "skipped"
    end
    local beforeGraph = Util.Clone(graph)
    local beforeLayout = Util.Clone(layout)
    local accepted = registry:Migrate(graph, layout, context)
    if accepted == false then
        restore(graph, beforeGraph)
        if type(layout) == "table" and type(beforeLayout) == "table" then
            restore(layout, beforeLayout)
        end
        return "refused"
    end
    if Util.Same(graph, beforeGraph) and Util.Same(layout, beforeLayout) then
        return "same"
    end
    return "changed"
end

return WatchdogMigrations
