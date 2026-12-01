local Matcher = require("src/matcher")

local PlayerSpawn = {}

---@class Watchdog.Payload.PlayerSpawn
---@field transition "Spawned"|"Despawned"
---@field entity any
---@field name string|nil
---@field coordGrid CoordGrid|nil

-- A player arriving or leaving still Fires while Restricted, so this does not ask RestrictedAreas.
local function passesFilter(payload, node)
    local name = payload ~= nil and payload.name or nil
    return Matcher.Test(node.GetControl("nameMatch"), name)
end

local function playerEvent(transition)
    return function(raw)
        local entity = raw ~= nil and raw.playerEntity or nil
        return {
            transition = transition,
            entity = entity,
            name = entity ~= nil and entity.displayName or nil,
            coordGrid = entity ~= nil and entity.coordGrid or nil,
        }
    end
end

---@param registry LibNodeGraph.Registry
---@param runtime Watchdog.Runtime
function PlayerSpawn.Register(registry, runtime)
    registry:RegisterNodeType("trigger.player_spawn", {
        category = "trigger",
        displayName = "Player Spawn",
        description = "Player spawns or despawns nearby.",
        pins = {
            { name = "nameMatch", kind = "data", direction = "in", dataType = "matcher",
              default = { needle = "", mode = "substring" } },
            { name = "Spawned", kind = "exec", direction = "out" },
            { name = "Despawned", kind = "exec", direction = "out" },
            { name = "name", kind = "data", direction = "out", dataType = "string" },
            { name = "coordGrid", kind = "data", direction = "out", dataType = "coordgrid",
              label = "Tile" },
            { name = "entity", kind = "data", direction = "out", dataType = "any" },
        },
        run = function(ctx)
            local payload = ctx.payload
            ctx:Out("name", payload.name)
            ctx:Out("coordGrid", payload.coordGrid)
            ctx:Out("entity", payload.entity)
            ctx:Fire(payload.transition)
        end,
    })

    runtime:BindTrigger("trigger.player_spawn", {
        { event = "PlayerEntityAdded", transform = playerEvent("Spawned"), filter = passesFilter },
        { event = "PlayerEntityRemoved", transform = playerEvent("Despawned"), filter = passesFilter },
    })
end

return PlayerSpawn
