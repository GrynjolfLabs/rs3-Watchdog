-- Ground Item (`trigger.ground_item`, #189) through the real dispatcher and a fake
-- event source. RestrictedAreas is a fake global. This suite does not load that plugin.

local luaunit = require("luaunit")
local Registry = require("registry")
local Graph = require("graph")
local Runtime = require("src/runtime")
local newFakeEventSource = require("fake_event_source")
local GroundItem = require("src/nodes/triggers/ground_item")
local Location = require("src/nodes/triggers/location")

TestGroundItem = {}

function TestGroundItem:setUp()
    self.savedRestrictedAreas = _G.RestrictedAreas
    self.restricted = false
    local test = self
    _G.RestrictedAreas = {
        IsRestricted = function()
            return test.restricted
        end,
    }

    self.registry = Registry.new()
    self.source = newFakeEventSource()
    self.runtime = Runtime.new(self.source.source)
    self.graph = Graph.new(self.registry)
    self.runtime:SetGraph(self.graph)

    GroundItem.Register(self.registry, self.runtime)

    self.counts = { spawned = 0, despawned = 0 }
    local counts = self.counts
    self.registry:RegisterNodeType("fixture.spawned", {
        category = "action",
        pins = { { name = "in", kind = "exec", direction = "in" } },
        run = function() counts.spawned = counts.spawned + 1 end,
    })
    self.registry:RegisterNodeType("fixture.despawned", {
        category = "action",
        pins = { { name = "in", kind = "exec", direction = "in" } },
        run = function() counts.despawned = counts.despawned + 1 end,
    })
end

function TestGroundItem:tearDown()
    _G.RestrictedAreas = self.savedRestrictedAreas
end

function TestGroundItem:addTrigger(controls)
    local id = self.graph:AddNode("trigger.ground_item", controls)
    local spawnedWire = self.graph:Connect(id, "Spawned", self.graph:AddNode("fixture.spawned"), "in")
    local despawnedWire = self.graph:Connect(id, "Despawned", self.graph:AddNode("fixture.despawned"), "in")
    luaunit.assertNotNil(spawnedWire)
    luaunit.assertNotNil(despawnedWire)
    return id
end

local function groundAdded(name, coord, count, isOwner)
    return {
        objStackEntity = { coordGrid = coord },
        objType = { name = name },
        count = count,
        isOwner = isOwner,
    }
end

local function groundChanged(name, coord, oldCount, newCount, isOwner)
    return {
        objStackEntity = { coordGrid = coord },
        objType = { name = name },
        oldCount = oldCount,
        newCount = newCount,
        isOwner = isOwner,
    }
end

local function groundRemoved(name, coord, count, isOwner)
    return {
        objStackEntity = { coordGrid = coord },
        objType = { name = name },
        count = count,
        isOwner = isOwner,
    }
end

function TestGroundItem:testAppearingFiresSpawned()
    self:addTrigger({})
    self.source:Push("ObjStackEntityAdded", groundAdded("Coins", { x = 5, z = 5, level = 0 }, 100, false))
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(self.counts.despawned, 0)
end

function TestGroundItem:testAppearingFiresSpawnedWhileRestricted()
    self.restricted = true
    self:addTrigger({})
    self.source:Push("ObjStackEntityAdded", groundAdded("Coins", { x = 5, z = 5, level = 0 }, 100, false))
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(self.counts.despawned, 0)
end

function TestGroundItem:testAppearingPublishesNameCountOwnedTileAndEntity()
    local entity = { coordGrid = { x = 1, z = 2, level = 0 } }
    local id = self:addTrigger({})
    self.source:Push("ObjStackEntityAdded", {
        objStackEntity = entity,
        objType = { name = "Coins" },
        count = 42,
        isOwner = true,
    })
    luaunit.assertEquals(self.graph:GetLastValue(id, "name"), "Coins")
    luaunit.assertEquals(self.graph:GetLastValue(id, "count"), 42)
    luaunit.assertEquals(self.graph:GetLastValue(id, "owned"), true)
    luaunit.assertEquals(self.graph:GetLastValue(id, "coordGrid"), { x = 1, z = 2, level = 0 })
    luaunit.assertEquals(self.graph:GetLastValue(id, "entity"), entity)

    self.source:Push("ObjStackEntityAdded", groundAdded("Bones", { x = 3, z = 4, level = 1 }, 7, false))
    luaunit.assertEquals(self.graph:GetLastValue(id, "name"), "Bones")
    luaunit.assertEquals(self.graph:GetLastValue(id, "count"), 7)
    luaunit.assertEquals(self.graph:GetLastValue(id, "owned"), false)
end

function TestGroundItem:testStackChangePublishesCountAfterTheEvent()
    local id = self:addTrigger({})
    self.source:Push("ObjStackEntityChanged", groundChanged("Coins", { x = 1, z = 1, level = 0 }, 10, 30, true))
    luaunit.assertEquals(self.graph:GetLastValue(id, "name"), "Coins")
    luaunit.assertEquals(self.graph:GetLastValue(id, "count"), 30)
    luaunit.assertEquals(self.graph:GetLastValue(id, "owned"), true)
    luaunit.assertEquals(self.graph:GetLastValue(id, "coordGrid"), { x = 1, z = 1, level = 0 })

    self.source:Push("ObjStackEntityChanged", groundChanged("Coins", { x = 1, z = 1, level = 0 }, 30, 12, false))
    luaunit.assertEquals(self.graph:GetLastValue(id, "count"), 12)
    luaunit.assertEquals(self.graph:GetLastValue(id, "owned"), false)
end

function TestGroundItem:testLargerStackFiresSpawned()
    self:addTrigger({})
    self.source:Push("ObjStackEntityChanged", groundChanged("Coins", { x = 5, z = 5, level = 0 }, 100, 250, false))
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(self.counts.despawned, 0)
end

function TestGroundItem:testSmallerStackFiresDespawned()
    self:addTrigger({})
    self.source:Push("ObjStackEntityChanged", groundChanged("Coins", { x = 5, z = 5, level = 0 }, 250, 100, false))
    luaunit.assertEquals(self.counts.spawned, 0)
    luaunit.assertEquals(self.counts.despawned, 1)
end

function TestGroundItem:testDespawnPublishesCountAfterTheEvent()
    local entity = { coordGrid = { x = 8, z = 9, level = 2 } }
    local id = self:addTrigger({})
    self.source:Push("ObjStackEntityRemoved", {
        objStackEntity = entity,
        objType = { name = "Bones" },
        count = 4,
        isOwner = true,
    })
    luaunit.assertEquals(self.graph:GetLastValue(id, "name"), "Bones")
    luaunit.assertEquals(self.graph:GetLastValue(id, "count"), 4)
    luaunit.assertEquals(self.graph:GetLastValue(id, "owned"), true)
    luaunit.assertEquals(self.graph:GetLastValue(id, "coordGrid"), { x = 8, z = 9, level = 2 })
    luaunit.assertEquals(self.graph:GetLastValue(id, "entity"), entity)
end

function TestGroundItem:testDespawnFiresDespawned()
    self:addTrigger({})
    self.source:Push("ObjStackEntityRemoved", groundRemoved("Coins", { x = 5, z = 5, level = 0 }, 100, false))
    luaunit.assertEquals(self.counts.spawned, 0)
    luaunit.assertEquals(self.counts.despawned, 1)
end

function TestGroundItem:testZeroStackChangeDoesNotFire()
    self:addTrigger({})
    self.source:Push("ObjStackEntityChanged", groundChanged("Coins", { x = 5, z = 5, level = 0 }, 100, 100, false))
    luaunit.assertEquals(self.counts.spawned, 0)
    luaunit.assertEquals(self.counts.despawned, 0)
end

function TestGroundItem:testStackChangeAndDespawnFireWhileRestricted()
    self.restricted = true
    self:addTrigger({})
    self.source:Push("ObjStackEntityChanged", groundChanged("Coins", { x = 5, z = 5, level = 0 }, 100, 250, true))
    self.source:Push("ObjStackEntityChanged", groundChanged("Coins", { x = 5, z = 5, level = 0 }, 250, 100, true))
    self.source:Push("ObjStackEntityRemoved", groundRemoved("Coins", { x = 5, z = 5, level = 0 }, 100, true))
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(self.counts.despawned, 2)
end

function TestGroundItem:testTileLabelWiresToALocationTarget()
    local nt = self.registry:GetNodeType("trigger.ground_item")
    luaunit.assertEquals(nt.pins.coordGrid.label, "Tile")

    Location.Register(self.registry, self.runtime)
    local groundId = self.graph:AddNode("trigger.ground_item", {})
    local locationId = self.graph:AddNode("trigger.location", {})
    local wire = self.graph:Connect(groundId, "coordGrid", locationId, "target")
    luaunit.assertNotNil(wire)
end

function TestGroundItem:testMineOnlyDefaultsOff()
    local nt = self.registry:GetNodeType("trigger.ground_item")
    luaunit.assertEquals(nt.pins.mineOnly.default, false)
    luaunit.assertEquals(nt.pins.mineOnly.label, "Mine only")
    self:addTrigger({})
    self.source:Push("ObjStackEntityAdded", groundAdded("Coins", { x = 1, z = 1, level = 0 }, 1, false))
    luaunit.assertEquals(self.counts.spawned, 1)
end

function TestGroundItem:testMineOnlyDropsUnownedAndKeepsOwned()
    self:addTrigger({ mineOnly = true })
    self.source:Push("ObjStackEntityAdded", groundAdded("Coins", { x = 1, z = 1, level = 0 }, 1, false))
    self.source:Push("ObjStackEntityChanged", groundChanged("Coins", { x = 1, z = 1, level = 0 }, 1, 3, false))
    self.source:Push("ObjStackEntityRemoved", groundRemoved("Coins", { x = 1, z = 1, level = 0 }, 3, false))
    luaunit.assertEquals(self.counts.spawned, 0)
    luaunit.assertEquals(self.counts.despawned, 0)
    self.source:Push("ObjStackEntityAdded", groundAdded("Bones", { x = 1, z = 1, level = 0 }, 1, true))
    self.source:Push("ObjStackEntityChanged", groundChanged("Bones", { x = 1, z = 1, level = 0 }, 1, 4, true))
    self.source:Push("ObjStackEntityRemoved", groundRemoved("Bones", { x = 1, z = 1, level = 0 }, 4, true))
    luaunit.assertEquals(self.counts.spawned, 2)
    luaunit.assertEquals(self.counts.despawned, 1)
end

function TestGroundItem:testEmptyNameMatchMatchesEveryName()
    local nt = self.registry:GetNodeType("trigger.ground_item")
    luaunit.assertEquals(nt.pins.nameMatch.default, { needle = "", mode = "substring" })
    self:addTrigger({})
    self.source:Push("ObjStackEntityAdded", groundAdded("Coins", { x = 0, z = 0, level = 0 }, 1, false))
    self.source:Push("ObjStackEntityAdded", groundAdded("Bones", { x = 0, z = 0, level = 0 }, 1, false))
    luaunit.assertEquals(self.counts.spawned, 2)
end

function TestGroundItem:testHasNoKindDropdownOrEntityKindOutput()
    local nt = self.registry:GetNodeType("trigger.ground_item")
    luaunit.assertNil(nt.pins.kind)
    luaunit.assertNil(nt.pins.entityKind)
end

function TestGroundItem:testNpcAndPlayerEventsDoNotFire()
    self:addTrigger({})
    self.source:Push("NPCEntityAdded", {
        npcEntity = { displayName = "Goblin", coordGrid = { x = 0, z = 0, level = 0 } },
    })
    self.source:Push("NPCEntityRemoved", {
        npcEntity = { displayName = "Goblin", coordGrid = { x = 0, z = 0, level = 0 } },
    })
    self.source:Push("PlayerEntityAdded", {
        playerEntity = { displayName = "Zezima", coordGrid = { x = 0, z = 0, level = 0 } },
    })
    self.source:Push("PlayerEntityRemoved", {
        playerEntity = { displayName = "Zezima", coordGrid = { x = 0, z = 0, level = 0 } },
    })
    luaunit.assertEquals(self.counts.spawned, 0)
    luaunit.assertEquals(self.counts.despawned, 0)
end

function TestGroundItem:testPaletteRow()
    local nt = self.registry:GetNodeType("trigger.ground_item")
    luaunit.assertEquals(nt.category, "trigger")
    luaunit.assertEquals(nt.displayName, "Ground Item")
    luaunit.assertEquals(nt.description, "Ground item appears, changes, or despawns.")
end

return TestGroundItem
