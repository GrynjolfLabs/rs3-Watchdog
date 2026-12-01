-- A saved Entity Spawn is rewritten before the graph is built. One function
-- owns the rules. The loaders call it; this suite does not re-prove them
-- once per loader.

local luaunit = require("luaunit")
local Registry = require("registry")
local Runtime = require("src/runtime")
local Serialize = require("serialize")
local newFakeEventSource = require("fake_event_source")
local EntitySpawn = require("src/nodes/triggers/entity_spawn")
local NpcSpawn = require("src/nodes/triggers/npc_spawn")
local PlayerSpawn = require("src/nodes/triggers/player_spawn")
local GroundItem = require("src/nodes/triggers/ground_item")
local RewriteEntitySpawn = require("src/rewrite_entity_spawn")

TestRewriteEntitySpawn = {}

function TestRewriteEntitySpawn:setUp()
    self.savedRestrictedAreas = _G.RestrictedAreas
    _G.RestrictedAreas = {
        IsRestricted = function()
            return false
        end,
    }

    self.registry = Registry.new()
    self.source = newFakeEventSource()
    self.runtime = Runtime.new(self.source.source)
    EntitySpawn.Register(self.registry, self.runtime)
    NpcSpawn.Register(self.registry, self.runtime)
    PlayerSpawn.Register(self.registry, self.runtime)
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
    self.registry:RegisterNodeType("fixture.string_in", {
        category = "action",
        pins = { { name = "in", kind = "data", direction = "in", dataType = "string" } },
        run = function() end,
    })
    self.registry:RegisterNodeType("fixture.string_out", {
        category = "action",
        pins = { { name = "out", kind = "data", direction = "out", dataType = "string" } },
        run = function() end,
    })
    self.registry:RegisterNodeType("fixture.tile_in", {
        category = "action",
        pins = { { name = "in", kind = "data", direction = "in", dataType = "coordgrid" } },
        run = function() end,
    })
    self.registry:RegisterNodeType("fixture.any_in", {
        category = "action",
        pins = { { name = "in", kind = "data", direction = "in", dataType = "any" } },
        run = function() end,
    })
    self.registry:RegisterNodeType("fixture.number_in", {
        category = "action",
        pins = { { name = "in", kind = "data", direction = "in", dataType = "number" } },
        run = function() end,
    })
    self.registry:RegisterNodeType("fixture.bool_in", {
        category = "action",
        pins = { { name = "in", kind = "data", direction = "in", dataType = "bool" } },
        run = function() end,
    })
    self.registry:RegisterNodeType("fixture.bool_out", {
        category = "action",
        pins = { { name = "out", kind = "data", direction = "out", dataType = "bool" } },
        run = function() end,
    })
    self.registry:RegisterNodeType("fixture.matcher_out", {
        category = "action",
        pins = { { name = "out", kind = "data", direction = "out", dataType = "matcher" } },
        run = function() end,
    })
    self.registry:RegisterNodeType("fixture.kind_out", {
        category = "action",
        pins = { { name = "out", kind = "data", direction = "out", dataType = "entity_spawn.kind" } },
        run = function() end,
    })
end

function TestRewriteEntitySpawn:tearDown()
    _G.RestrictedAreas = self.savedRestrictedAreas
end

function TestRewriteEntitySpawn:build(saved)
    local graph = Serialize.Deserialize(saved, self.registry)
    self.runtime:SetGraph(graph)
    return graph
end

-- Kind npc, pin not wired. The caller's layout is not passed in: the node id
-- is what keeps the tile at x=120, y=40.
function TestRewriteEntitySpawn:testUnwiredNpcBecomesNpcSpawnAndFiresTheNpc()
    local saved = {
        version = 1,
        nodes = {
            { id = 4, type = "trigger.entity_spawn", controls = { kind = "npc" } },
            { id = 5, type = "fixture.spawned", controls = {} },
        },
        connections = {
            { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
        },
    }
    local layout = { { id = 4, x = 120, y = 40 } }
    local entity = { displayName = "Goblin", coordGrid = { x = 7, z = 8, level = 0 } }

    RewriteEntitySpawn.Apply(saved)

    luaunit.assertEquals(saved.nodes[1].id, 4)
    luaunit.assertEquals(saved.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(#saved.nodes, 2)
    luaunit.assertEquals(layout, { { id = 4, x = 120, y = 40 } })

    local graph = self:build(saved)
    self.source:Push("NPCEntityAdded", { npcEntity = entity })
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(graph:GetLastValue(4, "name"), "Goblin")
    luaunit.assertEquals(graph:GetLastValue(4, "coordGrid"), { x = 7, z = 8, level = 0 })
    luaunit.assertEquals(graph:GetLastValue(4, "entity"), entity)

    self.source:Push("PlayerEntityAdded", {
        playerEntity = { displayName = "Zezima", coordGrid = { x = 3, z = 4, level = 1 } },
    })
    luaunit.assertEquals(self.counts.spawned, 1)
end

function TestRewriteEntitySpawn:testUnwiredPlayerBecomesPlayerSpawnAndFiresThePlayer()
    local saved = {
        version = 1,
        nodes = {
            { id = 4, type = "trigger.entity_spawn", controls = { kind = "player" } },
            { id = 5, type = "fixture.spawned", controls = {} },
            { id = 6, type = "fixture.despawned", controls = {} },
        },
        connections = {
            { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
            { fromNode = 4, fromPin = "Despawned", toNode = 6, toPin = "in" },
        },
    }
    local entity = { displayName = "Zezima", coordGrid = { x = 3, z = 4, level = 1 } }

    RewriteEntitySpawn.Apply(saved)

    luaunit.assertEquals(saved.nodes[1].id, 4)
    luaunit.assertEquals(saved.nodes[1].type, "trigger.player_spawn")

    local graph = self:build(saved)
    self.source:Push("PlayerEntityAdded", { playerEntity = entity })
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(self.counts.despawned, 0)
    luaunit.assertEquals(graph:GetLastValue(4, "name"), "Zezima")
    luaunit.assertEquals(graph:GetLastValue(4, "coordGrid"), { x = 3, z = 4, level = 1 })
    luaunit.assertEquals(graph:GetLastValue(4, "entity"), entity)

    self.source:Push("PlayerEntityRemoved", { playerEntity = entity })
    luaunit.assertEquals(self.counts.despawned, 1)

    self.source:Push("NPCEntityAdded", {
        npcEntity = { displayName = "Goblin", coordGrid = { x = 1, z = 2, level = 0 } },
    })
    luaunit.assertEquals(self.counts.spawned, 1)
end

function TestRewriteEntitySpawn:testUnwiredObjectBecomesGroundItemAndFiresTheStack()
    local saved = {
        version = 1,
        nodes = {
            { id = 4, type = "trigger.entity_spawn", controls = { kind = "object" } },
            { id = 5, type = "fixture.spawned", controls = {} },
            { id = 6, type = "fixture.despawned", controls = {} },
        },
        connections = {
            { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
            { fromNode = 4, fromPin = "Despawned", toNode = 6, toPin = "in" },
        },
    }
    local entity = { coordGrid = { x = 5, z = 6, level = 0 } }

    RewriteEntitySpawn.Apply(saved)

    luaunit.assertEquals(saved.nodes[1].id, 4)
    luaunit.assertEquals(saved.nodes[1].type, "trigger.ground_item")

    local graph = self:build(saved)
    self.source:Push("ObjStackEntityAdded", {
        objStackEntity = entity,
        objType = { name = "Coins" },
        count = 42,
        isOwner = true,
    })
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(self.counts.despawned, 0)
    luaunit.assertEquals(graph:GetLastValue(4, "name"), "Coins")
    luaunit.assertEquals(graph:GetLastValue(4, "coordGrid"), { x = 5, z = 6, level = 0 })
    luaunit.assertEquals(graph:GetLastValue(4, "count"), 42)
    luaunit.assertEquals(graph:GetLastValue(4, "owned"), true)
    luaunit.assertEquals(graph:GetLastValue(4, "entity"), entity)

    self.source:Push("ObjStackEntityChanged", {
        objStackEntity = entity,
        objType = { name = "Coins" },
        oldCount = 42,
        newCount = 10,
        isOwner = true,
    })
    luaunit.assertEquals(self.counts.despawned, 1)
    luaunit.assertEquals(graph:GetLastValue(4, "count"), 10)

    self.source:Push("NPCEntityAdded", {
        npcEntity = { displayName = "Goblin", coordGrid = { x = 1, z = 2, level = 0 } },
    })
    luaunit.assertEquals(self.counts.spawned, 1)
end

-- Spawned, Despawned, name, Tile, entity, and the name match stay on node 4.
-- entityKind, Mine only, count, and owned do not exist on NPC Spawn.
function TestRewriteEntitySpawn:testNpcRewriteKeepsSharedWiresAndDropsTheRest()
    local saved = {
        version = 1,
        nodes = {
            {
                id = 4,
                type = "trigger.entity_spawn",
                controls = {
                    kind = "npc",
                    mineOnly = true,
                    nameMatch = { needle = "Gob", mode = "substring" },
                },
            },
            { id = 5, type = "fixture.spawned", controls = {} },
            { id = 6, type = "fixture.despawned", controls = {} },
            { id = 7, type = "fixture.string_in", controls = {} },
            { id = 8, type = "fixture.tile_in", controls = {} },
            { id = 9, type = "fixture.any_in", controls = {} },
            { id = 10, type = "fixture.string_in", controls = {} },
            { id = 11, type = "fixture.number_in", controls = {} },
            { id = 12, type = "fixture.bool_in", controls = {} },
            { id = 13, type = "fixture.bool_out", controls = {} },
            { id = 14, type = "fixture.matcher_out", controls = {} },
            { id = 15, type = "fixture.string_out", controls = {} },
            { id = 16, type = "fixture.string_in", controls = {} },
        },
        connections = {
            { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
            { fromNode = 4, fromPin = "Despawned", toNode = 6, toPin = "in" },
            { fromNode = 4, fromPin = "name", toNode = 7, toPin = "in" },
            { fromNode = 4, fromPin = "coordGrid", toNode = 8, toPin = "in" },
            { fromNode = 4, fromPin = "entity", toNode = 9, toPin = "in" },
            { fromNode = 14, fromPin = "out", toNode = 4, toPin = "nameMatch" },
            { fromNode = 4, fromPin = "entityKind", toNode = 10, toPin = "in" },
            { fromNode = 4, fromPin = "count", toNode = 11, toPin = "in" },
            { fromNode = 4, fromPin = "owned", toNode = 12, toPin = "in" },
            { fromNode = 13, fromPin = "out", toNode = 4, toPin = "mineOnly" },
            { fromNode = 15, fromPin = "out", toNode = 16, toPin = "in" },
        },
    }

    RewriteEntitySpawn.Apply(saved)

    luaunit.assertEquals(saved.nodes[1].id, 4)
    luaunit.assertEquals(saved.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(saved.nodes[1].controls, {
        nameMatch = { needle = "Gob", mode = "substring" },
    })
    luaunit.assertEquals(saved.connections, {
        { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
        { fromNode = 4, fromPin = "Despawned", toNode = 6, toPin = "in" },
        { fromNode = 4, fromPin = "name", toNode = 7, toPin = "in" },
        { fromNode = 4, fromPin = "coordGrid", toNode = 8, toPin = "in" },
        { fromNode = 4, fromPin = "entity", toNode = 9, toPin = "in" },
        { fromNode = 14, fromPin = "out", toNode = 4, toPin = "nameMatch" },
        { fromNode = 15, fromPin = "out", toNode = 16, toPin = "in" },
    })

    local graph = self:build(saved)
    self.source:Push("NPCEntityAdded", {
        npcEntity = { displayName = "Goblin", coordGrid = { x = 7, z = 8, level = 0 } },
    })
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(graph:GetLastValue(4, "name"), "Goblin")
    luaunit.assertEquals(graph:GetLastValue(4, "coordGrid"), { x = 7, z = 8, level = 0 })
end

-- Ground Item keeps Mine only, count, and owned. Kind and entityKind still go.
function TestRewriteEntitySpawn:testGroundItemRewriteKeepsMineOnlyCountAndOwned()
    local saved = {
        version = 1,
        nodes = {
            {
                id = 4,
                type = "trigger.entity_spawn",
                controls = {
                    kind = "object",
                    mineOnly = true,
                    nameMatch = { needle = "", mode = "substring" },
                },
            },
            { id = 5, type = "fixture.spawned", controls = {} },
            { id = 6, type = "fixture.number_in", controls = {} },
            { id = 7, type = "fixture.bool_in", controls = {} },
            { id = 8, type = "fixture.bool_out", controls = {} },
            { id = 9, type = "fixture.string_in", controls = {} },
        },
        connections = {
            { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
            { fromNode = 4, fromPin = "count", toNode = 6, toPin = "in" },
            { fromNode = 4, fromPin = "owned", toNode = 7, toPin = "in" },
            { fromNode = 8, fromPin = "out", toNode = 4, toPin = "mineOnly" },
            { fromNode = 4, fromPin = "entityKind", toNode = 9, toPin = "in" },
        },
    }

    RewriteEntitySpawn.Apply(saved)

    luaunit.assertEquals(saved.nodes[1].type, "trigger.ground_item")
    luaunit.assertEquals(saved.nodes[1].controls, {
        mineOnly = true,
        nameMatch = { needle = "", mode = "substring" },
    })
    luaunit.assertEquals(saved.connections, {
        { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
        { fromNode = 4, fromPin = "count", toNode = 6, toPin = "in" },
        { fromNode = 4, fromPin = "owned", toNode = 7, toPin = "in" },
        { fromNode = 8, fromPin = "out", toNode = 4, toPin = "mineOnly" },
    })

    local graph = self:build(saved)
    self.source:Push("ObjStackEntityAdded", {
        objStackEntity = { coordGrid = { x = 1, z = 1, level = 0 } },
        objType = { name = "Bones" },
        count = 3,
        isOwner = false,
    })
    luaunit.assertEquals(self.counts.spawned, 0)
    self.source:Push("ObjStackEntityAdded", {
        objStackEntity = { coordGrid = { x = 2, z = 2, level = 0 } },
        objType = { name = "Bones" },
        count = 3,
        isOwner = true,
    })
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(graph:GetLastValue(4, "count"), 3)
    luaunit.assertEquals(graph:GetLastValue(4, "owned"), true)
end

-- A mark is a node id plus a pin name. The list is filtered in the same pass.
function TestRewriteEntitySpawn:testPresetMarkOnARemovedPinIsDroppedAndAKeptMarkStays()
    local saved = {
        version = 1,
        nodes = {
            {
                id = 4,
                type = "trigger.entity_spawn",
                controls = {
                    kind = "npc",
                    mineOnly = true,
                    nameMatch = { needle = "", mode = "substring" },
                },
            },
            {
                id = 8,
                type = "trigger.entity_spawn",
                controls = { kind = "object", mineOnly = true },
            },
        },
        connections = {},
    }
    local variables = {
        { nodeId = 4, pinName = "nameMatch" },
        { nodeId = 4, pinName = "mineOnly" },
        { nodeId = 4, pinName = "kind" },
        { nodeId = 8, pinName = "mineOnly" },
        { nodeId = 8, pinName = "kind" },
        { nodeId = 9, pinName = "text" },
    }

    RewriteEntitySpawn.Apply(saved, variables)

    luaunit.assertEquals(saved.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(saved.nodes[2].type, "trigger.ground_item")
    luaunit.assertEquals(variables, {
        { nodeId = 4, pinName = "nameMatch" },
        { nodeId = 8, pinName = "mineOnly" },
        { nodeId = 9, pinName = "text" },
    })
end

-- A wire into kind wins over a stored npc. The kind pin, entityKind, and
-- Mine only all stay, and the node still publishes entityKind.
function TestRewriteEntitySpawn:testWiredKindStaysEntitySpawnEvenWhenNpcIsStored()
    local saved = {
        version = 1,
        nodes = {
            {
                id = 4,
                type = "trigger.entity_spawn",
                controls = { kind = "npc", mineOnly = true },
            },
            { id = 5, type = "fixture.spawned", controls = {} },
            { id = 6, type = "fixture.kind_out", controls = {} },
            { id = 7, type = "fixture.string_in", controls = {} },
        },
        connections = {
            { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
            { fromNode = 6, fromPin = "out", toNode = 4, toPin = "kind" },
            { fromNode = 4, fromPin = "entityKind", toNode = 7, toPin = "in" },
        },
    }
    local variables = {
        { nodeId = 4, pinName = "kind" },
        { nodeId = 4, pinName = "mineOnly" },
    }

    RewriteEntitySpawn.Apply(saved, variables)

    luaunit.assertEquals(saved.nodes[1].id, 4)
    luaunit.assertEquals(saved.nodes[1].type, "trigger.entity_spawn")
    luaunit.assertEquals(saved.nodes[1].controls.kind, "npc")
    luaunit.assertEquals(saved.nodes[1].controls.mineOnly, true)
    luaunit.assertEquals(saved.connections, {
        { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
        { fromNode = 6, fromPin = "out", toNode = 4, toPin = "kind" },
        { fromNode = 4, fromPin = "entityKind", toNode = 7, toPin = "in" },
    })
    luaunit.assertEquals(variables, {
        { nodeId = 4, pinName = "kind" },
        { nodeId = 4, pinName = "mineOnly" },
    })

    local graph = self:build(saved)
    self.source:Push("NPCEntityAdded", {
        npcEntity = { displayName = "Goblin", coordGrid = { x = 7, z = 8, level = 0 } },
    })
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(graph:GetLastValue(4, "entityKind"), "npc")
end

-- Any, a missing kind, and any other stored value are not frozen into one trigger.
function TestRewriteEntitySpawn:testAnyMissingAndOtherKindsStayEntitySpawn()
    local saved = {
        version = 1,
        nodes = {
            { id = 4, type = "trigger.entity_spawn", controls = { kind = "any", mineOnly = true } },
            { id = 8, type = "trigger.entity_spawn", controls = { mineOnly = false } },
            { id = 9, type = "trigger.entity_spawn", controls = { kind = "loc" } },
            { id = 10, type = "trigger.entity_spawn", controls = { kind = "NPC" } },
            { id = 5, type = "fixture.spawned", controls = {} },
            { id = 6, type = "fixture.spawned", controls = {} },
        },
        connections = {
            { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
            { fromNode = 8, fromPin = "Spawned", toNode = 6, toPin = "in" },
        },
    }

    RewriteEntitySpawn.Apply(saved)

    luaunit.assertEquals(saved.nodes[1].type, "trigger.entity_spawn")
    luaunit.assertEquals(saved.nodes[1].controls.kind, "any")
    luaunit.assertEquals(saved.nodes[1].controls.mineOnly, true)
    luaunit.assertEquals(saved.nodes[2].type, "trigger.entity_spawn")
    luaunit.assertNil(saved.nodes[2].controls.kind)
    luaunit.assertEquals(saved.nodes[3].type, "trigger.entity_spawn")
    luaunit.assertEquals(saved.nodes[3].controls.kind, "loc")
    luaunit.assertEquals(saved.nodes[4].type, "trigger.entity_spawn")
    luaunit.assertEquals(saved.nodes[4].controls.kind, "NPC")

    local graph = self:build(saved)
    self.source:Push("NPCEntityAdded", {
        npcEntity = { displayName = "Goblin", coordGrid = { x = 1, z = 2, level = 0 } },
    })
    self.source:Push("PlayerEntityAdded", {
        playerEntity = { displayName = "Zezima", coordGrid = { x = 3, z = 4, level = 1 } },
    })
    self.source:Push("ObjStackEntityAdded", {
        objStackEntity = { coordGrid = { x = 5, z = 5, level = 0 } },
        objType = { name = "Coins" },
        count = 100,
        isOwner = false,
    })
    -- Any and a missing kind both still hear every channel. Mine only on the
    -- Any node does not drop the NPC or the player, and it does drop the
    -- unowned stack, so that node contributes two fires and the missing-kind
    -- node contributes three.
    luaunit.assertEquals(self.counts.spawned, 5)
    luaunit.assertEquals(graph:GetLastValue(4, "entityKind"), "player")
    luaunit.assertEquals(graph:GetLastValue(8, "name"), "Coins")
    luaunit.assertEquals(graph:GetLastValue(8, "owned"), false)
end

-- One alert can hold an NPC node, a player node, a ground item, an Any, and
-- a wired kind. Each is rewritten or kept on its own.
function TestRewriteEntitySpawn:testEachEntitySpawnIsJudgedOnItsOwn()
    local saved = {
        version = 1,
        nodes = {
            { id = 4, type = "trigger.entity_spawn", controls = { kind = "npc", mineOnly = true } },
            { id = 8, type = "trigger.entity_spawn", controls = { kind = "player", mineOnly = true } },
            { id = 12, type = "trigger.entity_spawn", controls = { kind = "object", mineOnly = true } },
            { id = 16, type = "trigger.entity_spawn", controls = { kind = "any" } },
            { id = 20, type = "trigger.entity_spawn", controls = { kind = "object", mineOnly = true } },
            { id = 21, type = "fixture.kind_out", controls = {} },
            { id = 5, type = "fixture.spawned", controls = {} },
            { id = 6, type = "fixture.spawned", controls = {} },
        },
        connections = {
            { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
            { fromNode = 16, fromPin = "Spawned", toNode = 6, toPin = "in" },
            { fromNode = 21, fromPin = "out", toNode = 20, toPin = "kind" },
            { fromNode = 8, fromPin = "count", toNode = 6, toPin = "in" },
        },
    }

    RewriteEntitySpawn.Apply(saved)

    luaunit.assertEquals(saved.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertNil(saved.nodes[1].controls.mineOnly)
    luaunit.assertEquals(saved.nodes[2].type, "trigger.player_spawn")
    luaunit.assertNil(saved.nodes[2].controls.mineOnly)
    luaunit.assertEquals(saved.nodes[3].type, "trigger.ground_item")
    luaunit.assertEquals(saved.nodes[3].controls.mineOnly, true)
    luaunit.assertEquals(saved.nodes[4].type, "trigger.entity_spawn")
    luaunit.assertEquals(saved.nodes[5].type, "trigger.entity_spawn")
    luaunit.assertEquals(saved.nodes[5].controls.kind, "object")
    luaunit.assertEquals(saved.connections, {
        { fromNode = 4, fromPin = "Spawned", toNode = 5, toPin = "in" },
        { fromNode = 16, fromPin = "Spawned", toNode = 6, toPin = "in" },
        { fromNode = 21, fromPin = "out", toNode = 20, toPin = "kind" },
    })

    local graph = self:build(saved)
    self.source:Push("PlayerEntityAdded", {
        playerEntity = { displayName = "Zezima", coordGrid = { x = 3, z = 4, level = 1 } },
    })
    luaunit.assertEquals(self.counts.spawned, 1)
    luaunit.assertEquals(graph:GetLastValue(8, "name"), "Zezima")
    luaunit.assertNil(graph:GetLastValue(4, "name"))
    luaunit.assertEquals(graph:GetLastValue(16, "entityKind"), "player")
end

function TestRewriteEntitySpawn:testAlreadySplitSpawnTypesAreLeftAlone()
    local saved = {
        version = 1,
        nodes = {
            {
                id = 1,
                type = "trigger.npc_spawn",
                controls = { nameMatch = { needle = "Gob", mode = "substring" } },
            },
            { id = 2, type = "trigger.player_spawn", controls = {} },
            { id = 3, type = "trigger.ground_item", controls = { mineOnly = true } },
            { id = 4, type = "fixture.string_in", controls = {} },
        },
        connections = {
            { fromNode = 1, fromPin = "name", toNode = 4, toPin = "in" },
            { fromNode = 3, fromPin = "owned", toNode = 4, toPin = "in" },
        },
    }

    RewriteEntitySpawn.Apply(saved)
    RewriteEntitySpawn.Apply(saved)

    luaunit.assertEquals(saved.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(saved.nodes[1].controls, { nameMatch = { needle = "Gob", mode = "substring" } })
    luaunit.assertEquals(saved.nodes[2].type, "trigger.player_spawn")
    luaunit.assertEquals(saved.nodes[3].type, "trigger.ground_item")
    luaunit.assertEquals(saved.nodes[3].controls.mineOnly, true)
    luaunit.assertEquals(saved.connections, {
        { fromNode = 1, fromPin = "name", toNode = 4, toPin = "in" },
        { fromNode = 3, fromPin = "owned", toNode = 4, toPin = "in" },
    })
end

function TestRewriteEntitySpawn:testEntitySpawnIsHiddenAndLabelsTheTile()
    local nt = self.registry:GetNodeType("trigger.entity_spawn")
    luaunit.assertEquals(nt.displayName, "Entity Spawn")
    luaunit.assertEquals(nt.description, "Fires when an NPC / player / object spawns or despawns near you")
    luaunit.assertEquals(nt.hidden, true)
    luaunit.assertEquals(nt.pins.coordGrid.name, "coordGrid")
    luaunit.assertEquals(nt.pins.coordGrid.dataType, "coordgrid")
    luaunit.assertEquals(nt.pins.coordGrid.label, "Tile")
end

-- Bucket load and import share this walk. A nested alert is rewritten, and
-- the layout stays on the same node id. No variable list is passed.
function TestRewriteEntitySpawn:testNestedAlertRewritesTheSavedGraph()
    local entries = {
        {
            id = 1,
            kind = "group",
            name = "Group",
            children = {
                {
                    id = 2,
                    kind = "alert",
                    name = "Spawn",
                    graph = {
                        version = 1,
                        nodes = {
                            { id = 4, type = "trigger.entity_spawn", controls = { kind = "player" } },
                        },
                        connections = {},
                    },
                    layout = { { id = 4, x = 10, y = 20 } },
                },
            },
        },
    }

    RewriteEntitySpawn.ApplyEntries(entries)

    local alert = entries[1].children[1]
    luaunit.assertEquals(alert.graph.nodes[1].id, 4)
    luaunit.assertEquals(alert.graph.nodes[1].type, "trigger.player_spawn")
    luaunit.assertEquals(alert.layout, { { id = 4, x = 10, y = 20 } })
end
