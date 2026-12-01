local Matcher = require("src/matcher")
local Util = require("src/util")

local NpcSpawn = {}

---@class Watchdog.Payload.NpcSpawn
---@field transition "Spawned"|"Despawned"
---@field entity any
---@field name string|nil
---@field coordGrid CoordGrid|nil

-- Same RestrictedAreas answer Entity Spawn asks. Silence is this trigger's own rule.
local function passesFilter(payload, node)
    if Util.PlayerIsRestricted() then
        return false
    end
    local name = payload ~= nil and payload.name or nil
    return Matcher.Test(node.GetControl("nameMatch"), name)
end

local function npcEvent(transition)
    return function(raw)
        local entity = raw ~= nil and raw.npcEntity or nil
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
function NpcSpawn.Register(registry, runtime)
    registry:RegisterNodeType("trigger.npc_spawn", {
        category = "trigger",
        displayName = "NPC Spawn",
        description = "NPC spawns or despawns nearby.",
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

    runtime:BindTrigger("trigger.npc_spawn", {
        { event = "NPCEntityAdded", transform = npcEvent("Spawned"), filter = passesFilter },
        { event = "NPCEntityRemoved", transform = npcEvent("Despawned"), filter = passesFilter },
    })
end

return NpcSpawn
