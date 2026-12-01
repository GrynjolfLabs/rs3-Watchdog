local Matcher = require("src/matcher")

local GroundItem = {}

---@class Watchdog.Payload.GroundItem
---@field transition "Spawned"|"Despawned"|nil
---@field entity any
---@field name string|nil
---@field coordGrid CoordGrid|nil
---@field count number|nil
---@field owned boolean

local function shape(transition, entity, name, count, owned)
    local coordGrid = nil
    if entity ~= nil then
        coordGrid = entity.coordGrid
    end
    return {
        transition = transition,
        entity = entity,
        name = name,
        coordGrid = coordGrid,
        count = count,
        owned = owned == true,
    }
end

local function objFields(raw)
    local entity = raw ~= nil and raw.objStackEntity or nil
    local objType = raw ~= nil and raw.objType or nil
    local name = objType ~= nil and objType.name or nil
    return entity, name
end

local function objTransform(transition)
    return function(raw)
        local entity, name = objFields(raw)
        local count = raw ~= nil and raw.count or nil
        local owned = raw ~= nil and raw.isOwner == true
        return shape(transition, entity, name, count, owned)
    end
end

local function passesFilter(payload, node)
    if payload == nil or payload.transition == nil then
        return false
    end
    if not Matcher.Test(node.GetControl("nameMatch"), payload.name) then
        return false
    end
    -- Nil and false both mean off, so a saved alert with no control still fires.
    if node.GetControl("mineOnly") == true and payload.owned ~= true then
        return false
    end
    return true
end

-- A zero stack-count change has no transition, so the filter drops it. A larger
-- stack is Spawned. A smaller stack is Despawned.
local function changedTransform(raw)
    local oldCount = raw ~= nil and raw.oldCount or 0
    local newCount = raw ~= nil and raw.newCount or 0
    local transition = nil
    if newCount > oldCount then
        transition = "Spawned"
    elseif newCount < oldCount then
        transition = "Despawned"
    end
    local entity, name = objFields(raw)
    local owned = raw ~= nil and raw.isOwner == true
    return shape(transition, entity, name, newCount, owned)
end

---@param registry LibNodeGraph.Registry
---@param runtime Watchdog.Runtime
function GroundItem.Register(registry, runtime)
    registry:RegisterNodeType("trigger.ground_item", {
        category = "trigger",
        displayName = "Ground Item",
        description = "Ground item appears, changes, or despawns.",
        pins = {
            { name = "nameMatch", kind = "data", direction = "in", dataType = "matcher",
              default = { needle = "", mode = "substring" } },
            { name = "mineOnly", kind = "data", direction = "in", dataType = "bool",
              label = "Mine only", default = false },
            { name = "Spawned", kind = "exec", direction = "out" },
            { name = "Despawned", kind = "exec", direction = "out" },
            { name = "name", kind = "data", direction = "out", dataType = "string" },
            { name = "coordGrid", kind = "data", direction = "out", dataType = "coordgrid", label = "Tile" },
            { name = "count", kind = "data", direction = "out", dataType = "number" },
            { name = "owned", kind = "data", direction = "out", dataType = "bool" },
            { name = "entity", kind = "data", direction = "out", dataType = "any" },
        },
        run = function(ctx)
            local payload = ctx.payload
            ctx:Out("name", payload.name)
            ctx:Out("coordGrid", payload.coordGrid)
            ctx:Out("count", payload.count)
            ctx:Out("owned", payload.owned == true)
            ctx:Out("entity", payload.entity)
            ctx:Fire(payload.transition)
        end,
    })

    runtime:BindTrigger("trigger.ground_item", {
        {
            event = "ObjStackEntityAdded",
            transform = objTransform("Spawned"),
            filter = passesFilter,
        },
        {
            event = "ObjStackEntityRemoved",
            transform = objTransform("Despawned"),
            filter = passesFilter,
        },
        {
            event = "ObjStackEntityChanged",
            transform = changedTransform,
            filter = passesFilter,
        },
    })
end

return GroundItem
