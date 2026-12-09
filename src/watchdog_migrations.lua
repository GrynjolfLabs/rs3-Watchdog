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

---@class Watchdog.MigrateContext
---@field variables Watchdog.PresetVariable[]|nil
---@field layout Watchdog.LayoutArray|nil

-- 1 reads Dismiss On off the saved node. 2 reads a fixed Entity Spawn kind.
-- AddNode would otherwise fill Sticky false and drop a control whose pin is
-- gone. An integer above current refuses before either step writes.
---@param data LibNodeGraph.SerializedGraph
---@param context table|nil
---@return boolean|nil
local function migrate(data, context)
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
        ---@type Watchdog.LayoutArray|nil
        local layout
        ---@type Watchdog.PresetVariable[]|nil
        local variables
        if type(context) == "table" then
            ---@cast context Watchdog.MigrateContext
            layout = context.layout
            variables = context.variables
        end
        for n = cursor + 1, CURRENT do
            if n == 1 then
                DropDismissOn.Apply(data, layout)
            elseif n == 2 then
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

-- The caller's array identity stays.
---@param live table
---@param snapshot table
local function restore(live, snapshot)
    for key in pairs(live) do
        live[key] = nil
    end
    for key, value in pairs(snapshot) do
        live[key] = value
    end
end

-- Dismiss On writes into the position array. A nil graph puts that array back.
---@param data LibNodeGraph.SerializedGraph
---@param registry LibNodeGraph.Registry
---@param opts { onUnknown: LibNodeGraph.OnUnknown|nil, layout: Watchdog.LayoutArray|nil, context: table|nil }|nil
---@return LibNodeGraph.Graph|nil graph
---@return boolean changed
function WatchdogMigrations.Deserialize(data, registry, opts)
    opts = opts or {}
    local layout = opts.layout
    local snapshot = nil
    if type(layout) == "table" then
        snapshot = Util.Clone(layout)
    end
    local context = opts.context
    if layout ~= nil then
        context = {}
        if type(opts.context) == "table" then
            for key, value in pairs(opts.context) do
                context[key] = value
            end
        end
        context.layout = layout
    end
    local graph, changed = LibNodeGraph.Deserialize(data, registry, {
        onUnknown = opts.onUnknown,
        context = context,
    })
    if graph == nil and snapshot ~= nil then
        restore(layout, snapshot)
    end
    return graph, changed
end

-- A refusal or a throw puts the saved table back. Callers that keep walking
-- treat nil as one graph that does not load. Import still calls Deserialize,
-- so one bad paste still aborts before anything is inserted.
---@param data LibNodeGraph.SerializedGraph
---@param registry LibNodeGraph.Registry
---@param opts { onUnknown: LibNodeGraph.OnUnknown|nil, layout: Watchdog.LayoutArray|nil, context: table|nil }|nil
---@return LibNodeGraph.Graph|nil graph
---@return boolean changed
---@return string|nil err
function WatchdogMigrations.TryDeserialize(data, registry, opts)
    opts = opts or {}
    local dataSnapshot = type(data) == "table" and Util.Clone(data) or nil
    local layout = opts.layout
    local layoutSnapshot = type(layout) == "table" and Util.Clone(layout) or nil
    local variables = type(opts.context) == "table" and opts.context.variables or nil
    local variableSnapshot = type(variables) == "table" and Util.Clone(variables) or nil
    local ok, graph, changed = pcall(function()
        return WatchdogMigrations.Deserialize(data, registry, opts)
    end)
    if ok and graph ~= nil then
        return graph, changed == true, nil
    end
    if dataSnapshot ~= nil then restore(data, dataSnapshot) end
    if layoutSnapshot ~= nil then restore(layout, layoutSnapshot) end
    if variableSnapshot ~= nil then restore(variables, variableSnapshot) end
    local err = nil
    if not ok then
        err = tostring(graph)
        if type(log) == "function" then
            log("Watchdog: could not read a saved graph - " .. err)
        end
    end
    return nil, false, err
end

return WatchdogMigrations
