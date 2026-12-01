-- Player Spawn (`trigger.player_spawn`) through the real dispatcher and a fake
-- event source. RestrictedAreas is installed as not restricted here. Firing
-- while restricted lives in test_restricted.

local luaunit = require("luaunit")
local Registry = require("registry")
local Graph = require("graph")
local Runtime = require("src/runtime")
local newFakeEventSource = require("fake_event_source")
local PlayerSpawn = require("src/nodes/triggers/player_spawn")
local Location = require("src/nodes/triggers/location")

TestPlayerSpawn = {}

function TestPlayerSpawn:setUp()
    self.savedRestrictedAreas = _G.RestrictedAreas
    _G.RestrictedAreas = {
        IsRestricted = function()
            return false
        end,
    }

    self.registry = Registry.new()
    self.source = newFakeEventSource()
    self.runtime = Runtime.new(self.source.source)
    self.graph = Graph.new(self.registry)
    self.runtime:SetGraph(self.graph)

    PlayerSpawn.Register(self.registry, self.runtime)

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

function TestPlayerSpawn:tearDown()
    _G.RestrictedAreas = self.savedRestrictedAreas
end

function TestPlayerSpawn:addTrigger(controls)
    local id = self.graph:AddNode("trigger.player_spawn", controls)
    self.graph:Connect(id, "Spawned", self.graph:AddNode("fixture.spawned"), "in")
    self.graph:Connect(id, "Despawned", self.graph:AddNode("fixture.despawned"), "in")
    return id
end

function TestPlayerSpawn:testPlayerAddedFiresSpawnedAndPublishesThePlayer()
    local entity = { displayName = "Zezima", coordGrid = { x = 3, z = 4, level = 1 } }
    local id = self:addTrigger({})
    self.source:Push("PlayerEntityAdded", { playerEntity = entity })
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(self.counts.despawned, 0)
    luaunit.assertEquals(self.graph:GetLastValue(id, "name"), "Zezima")
    luaunit.assertEquals(self.graph:GetLastValue(id, "coordGrid"), { x = 3, z = 4, level = 1 })
    luaunit.assertEquals(self.graph:GetLastValue(id, "entity"), entity)
end

function TestPlayerSpawn:testPlayerRemovedFiresDespawned()
    self:addTrigger({})
    self.source:Push("PlayerEntityRemoved", {
        playerEntity = { displayName = "Zezima", coordGrid = { x = 3, z = 4, level = 1 } },
    })
    luaunit.assertEquals(self.counts.spawned, 0)
    luaunit.assertEquals(self.counts.despawned, 1)
end

function TestPlayerSpawn:testNpcAndGroundItemDoNotFire()
    self:addTrigger({})
    self.source:Push("NPCEntityAdded", {
        npcEntity = { displayName = "Goblin", coordGrid = { x = 1, z = 2, level = 0 } },
    })
    self.source:Push("NPCEntityRemoved", {
        npcEntity = { displayName = "Goblin", coordGrid = { x = 1, z = 2, level = 0 } },
    })
    self.source:Push("ObjStackEntityAdded", {
        objStackEntity = { coordGrid = { x = 5, z = 5, level = 0 } },
        objType = { name = "Coins" },
        count = 100,
    })
    self.source:Push("ObjStackEntityRemoved", {
        objStackEntity = { coordGrid = { x = 5, z = 5, level = 0 } },
        objType = { name = "Coins" },
        count = 100,
    })
    luaunit.assertEquals(self.counts.spawned, 0)
    luaunit.assertEquals(self.counts.despawned, 0)
end

function TestPlayerSpawn:testNameMatchSkipsADifferentName()
    self:addTrigger({ nameMatch = { needle = "Zez", mode = "substring" } })
    self.source:Push("PlayerEntityAdded", {
        playerEntity = { displayName = "Cow1337", coordGrid = { x = 0, z = 0, level = 0 } },
    })
    luaunit.assertEquals(self.counts.spawned, 0)
    self.source:Push("PlayerEntityAdded", {
        playerEntity = { displayName = "Zezima", coordGrid = { x = 0, z = 0, level = 0 } },
    })
    luaunit.assertEquals(self.counts.spawned, 1)
end

function TestPlayerSpawn:testEmptyNameMatchMatchesEveryName()
    self:addTrigger({ nameMatch = { needle = "", mode = "substring" } })
    self.source:Push("PlayerEntityAdded", {
        playerEntity = { displayName = "Cow1337", coordGrid = { x = 0, z = 0, level = 0 } },
    })
    self.source:Push("PlayerEntityAdded", {
        playerEntity = { displayName = "Zezima", coordGrid = { x = 1, z = 1, level = 0 } },
    })
    luaunit.assertEquals(self.counts.spawned, 2)
end

function TestPlayerSpawn:testPaletteRowAndTileLabel()
    local nt = self.registry:GetNodeType("trigger.player_spawn")
    luaunit.assertEquals(nt.category, "trigger")
    luaunit.assertEquals(nt.displayName, "Player Spawn")
    luaunit.assertEquals(nt.description, "Player spawns or despawns nearby.")
    luaunit.assertEquals(nt.pins.coordGrid.name, "coordGrid")
    luaunit.assertEquals(nt.pins.coordGrid.dataType, "coordgrid")
    luaunit.assertEquals(nt.pins.coordGrid.label, "Tile")
    luaunit.assertNil(nt.pins.kind)
    luaunit.assertNil(nt.pins.entityKind)
    luaunit.assertNil(nt.pins.mineOnly)
    luaunit.assertNil(nt.pins.count)
    luaunit.assertNil(nt.pins.owned)
end

function TestPlayerSpawn:testTileWireConnectsToALocationTarget()
    Location.Register(self.registry, self.runtime)
    local spawnId = self.graph:AddNode("trigger.player_spawn", {})
    local locationId = self.graph:AddNode("trigger.location", {})
    local wireId, reason = self.graph:Connect(spawnId, "coordGrid", locationId, "target")
    luaunit.assertNotNil(wireId)
    luaunit.assertNil(reason)
end

return TestPlayerSpawn
