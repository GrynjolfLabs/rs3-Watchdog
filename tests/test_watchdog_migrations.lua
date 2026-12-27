-- Saved graphs pick up Watchdog migrations 1 and 2 inside Deserialize.
-- A test plants bytes, calls the door, and checks the graph, the layout,
-- whether the alert can be armed, and the bytes left on disk.

local luaunit = require("luaunit")

local Serialize = require("serialize")
local Json = require("json")
LibNodeGraph = {
    NewGraph = require("graph").new,
    Serialize = Serialize.Serialize,
    Deserialize = Serialize.Deserialize,
    Json = Json,
    UNKNOWN_TYPE = require("registry").UNKNOWN_TYPE,
}

local Store = require("src/store")
local Presets = require("src/presets")
local Export = require("src/export")
local PresetCopy = require("src/preset_copy")
local ScopeEdits = require("src/scope_edits")
local Compress = require("src/compress")
local Registry = require("registry")
local WatchdogMigrations = require("src/watchdog_migrations")
local RewriteEntitySpawn = require("src/rewrite_entity_spawn")

local function newFakePersistentDB()
    local db = { data = {} }
    function db:GetString(key) return self.data[key] end
    function db:SetString(key, value)
        self.data[key] = value
        return true
    end
    function db:Delete(key)
        self.data[key] = nil
        return true
    end
    return db
end

local function token(payload)
    return Compress.compress(LibNodeGraph.Json.Default.encode(payload))
end

local function untok(text)
    local json = Compress.decompress(text)
    return LibNodeGraph.Json.Default.decode(json)
end

-- Flash at x=605. The inserted Player Input sits one node width to the left.
local function oldGraph()
    return {
        version = 1,
        nodes = {
            {
                id = 1,
                type = "action.screen_flash",
                controls = { dismissOn = "mouse", color = { r = 1, g = 2, b = 3, a = 4 } },
            },
            {
                id = 2,
                type = "trigger.entity_spawn",
                controls = {
                    kind = "npc",
                    nameMatch = { needle = "Gob", mode = "substring" },
                },
            },
        },
        connections = {},
    }
end

local function oldLayout()
    return {
        { id = 1, x = 605, y = 328 },
        { id = 2, x = 40, y = 50 },
    }
end

TestWatchdogMigrations = {}

function TestWatchdogMigrations:setUp()
    self.registry = Registry.new()
    WatchdogMigrations.Register(self.registry)
    WatchdogMigrations.Bind(self.registry)
    PersistentDB = newFakePersistentDB()
end

function TestWatchdogMigrations:tearDown()
    Store.ResetWriteQueue()
    WatchdogMigrations.Bind(nil)
    PersistentDB = nil
end

local function plantSplit(name, graph, layout)
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {
            { id = 4, kind = "alert", name = name, enabled = true },
        },
    }))
    PersistentDB:SetString("scope_global_alert_4", token({
        version = 1,
        graph = graph,
        layout = layout,
    }))
end

function TestWatchdogMigrations:testAMissingLevelOnScopeLoadRewritesSavesAndThenArms()
    plantSplit("Gate", oldGraph(), oldLayout())
    local scopeBefore = PersistentDB:GetString("scope_global")

    local loaded, unread, _, restored = Store.LoadScope("global")

    luaunit.assertEquals(unread, {})
    luaunit.assertEquals(loaded.entries[1].name, "Gate")
    local graph = loaded.entries[1].graph
    luaunit.assertEquals(graph.version, 1)
    luaunit.assertEquals(graph.migrations, { Watchdog = 2 })
    luaunit.assertNil(graph.migrations.LibNodeGraphStd)
    luaunit.assertEquals(#graph.nodes, 3)
    luaunit.assertNil(graph.nodes[1].controls.dismissOn)
    luaunit.assertEquals(graph.nodes[1].controls.sticky, true)
    luaunit.assertEquals(graph.nodes[1].controls.color, { r = 1, g = 2, b = 3, a = 4 })
    luaunit.assertEquals(graph.nodes[2].type, "trigger.npc_spawn")
    luaunit.assertEquals(graph.nodes[2].id, 2)
    luaunit.assertEquals(graph.nodes[2].controls, {
        nameMatch = { needle = "Gob", mode = "substring" },
    })
    luaunit.assertEquals(graph.nodes[3], {
        id = 3,
        type = "trigger.player_input",
        controls = { mouseMove = true, keyboard = false, mouseClick = false },
    })
    luaunit.assertEquals(graph.connections, {
        { fromNode = 3, fromPin = "out", toNode = 1, toPin = "dismiss" },
    })
    luaunit.assertEquals(loaded.entries[1].layout, {
        { id = 1, x = 605, y = 328 },
        { id = 2, x = 40, y = 50 },
        { id = 3, x = 355, y = 328 },
    })

    local saved = untok(PersistentDB:GetString("scope_global_alert_4"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.graph, graph)
    luaunit.assertEquals(saved.layout, loaded.entries[1].layout)
    luaunit.assertEquals(PersistentDB:GetString("scope_global"), scopeBefore)
    local scope = untok(scopeBefore)
    luaunit.assertEquals(scope.version, 3)

    luaunit.assertEquals(#restored, 1)
    luaunit.assertEquals(restored[1].id, 4)
end

function TestWatchdogMigrations:testASavedLevelOfTwoDoesNotChangeTheGraphOrTheLayout()
    local graph = oldGraph()
    graph.migrations = { Watchdog = 2 }
    local layout = oldLayout()
    plantSplit("Gate", graph, layout)
    local alertBefore = PersistentDB:GetString("scope_global_alert_4")
    local scopeBefore = PersistentDB:GetString("scope_global")

    local loaded, unread, _, restored = Store.LoadScope("global")

    luaunit.assertEquals(unread, {})
    luaunit.assertEquals(loaded.entries[1].graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(#loaded.entries[1].graph.nodes, 2)
    luaunit.assertEquals(loaded.entries[1].graph.nodes[2].type, "trigger.entity_spawn")
    luaunit.assertEquals(loaded.entries[1].graph.migrations, { Watchdog = 2 })
    luaunit.assertEquals(loaded.entries[1].layout, layout)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_4"), alertBefore)
    luaunit.assertEquals(PersistentDB:GetString("scope_global"), scopeBefore)
    luaunit.assertEquals(#restored, 1)
end

function TestWatchdogMigrations:testASecondScopeLoadAddsNoPlayerInput()
    plantSplit("Gate", oldGraph(), oldLayout())
    Store.LoadScope("global")

    local loaded = Store.LoadScope("global")

    local inputs = 0
    for _, node in ipairs(loaded.entries[1].graph.nodes) do
        if node.type == "trigger.player_input" then inputs = inputs + 1 end
    end
    luaunit.assertEquals(inputs, 1)
    luaunit.assertEquals(loaded.entries[1].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(loaded.entries[1].graph.nodes[2].type, "trigger.npc_spawn")
end

function TestWatchdogMigrations:testASecondLoadLeavesAnAlreadySplitSpawn()
    local graph = {
        version = 1,
        migrations = { Watchdog = 2 },
        nodes = {
            {
                id = 4,
                type = "trigger.npc_spawn",
                controls = { nameMatch = { needle = "Gob", mode = "substring" } },
            },
        },
        connections = {},
    }
    local layout = { { id = 4, x = 10, y = 20 } }
    plantSplit("Spawn", graph, layout)
    local before = PersistentDB:GetString("scope_global_alert_4")

    local loaded = Store.LoadScope("global")
    local again = Store.LoadScope("global")

    luaunit.assertEquals(loaded.entries[1].graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(again.entries[1].graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(again.entries[1].layout, layout)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_4"), before)
end

function TestWatchdogMigrations:testAnOpenOrWiredKindStaysAnEntitySpawn()
    local graph = {
        version = 1,
        nodes = {
            { id = 1, type = "trigger.entity_spawn", controls = { kind = "any" } },
            { id = 2, type = "trigger.entity_spawn", controls = { kind = "loc" } },
            { id = 3, type = "trigger.entity_spawn", controls = { kind = "npc" } },
            { id = 4, type = "fixture.kind", controls = {} },
        },
        connections = {
            { fromNode = 4, fromPin = "out", toNode = 3, toPin = "kind" },
        },
    }
    plantSplit("Spawn", graph, {})

    local loaded = Store.LoadScope("global")
    local nodes = loaded.entries[1].graph.nodes

    luaunit.assertEquals(nodes[1].type, "trigger.entity_spawn")
    luaunit.assertEquals(nodes[1].controls.kind, "any")
    luaunit.assertEquals(nodes[2].type, "trigger.entity_spawn")
    luaunit.assertEquals(nodes[2].controls.kind, "loc")
    luaunit.assertEquals(nodes[3].type, "trigger.entity_spawn")
    luaunit.assertEquals(nodes[3].controls.kind, "npc")
    luaunit.assertEquals(loaded.entries[1].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(loaded.entries[1].graph.version, 1)
end

function TestWatchdogMigrations:testScopeLoadWalksAnAlertInsideAGroup()
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {
            {
                id = 1,
                kind = "group",
                name = "Folder",
                enabled = true,
                children = {
                    { id = 4, kind = "alert", name = "Nested", enabled = true },
                },
            },
        },
    }))
    PersistentDB:SetString("scope_global_alert_4", token({
        version = 1,
        graph = {
            version = 1,
            nodes = { { id = 2, type = "trigger.entity_spawn", controls = { kind = "npc" } } },
            connections = {},
        },
        layout = {},
    }))

    local loaded = Store.LoadScope("global")
    local alert = loaded.entries[1].children[1]

    luaunit.assertEquals(alert.name, "Nested")
    luaunit.assertEquals(alert.graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(alert.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(untok(PersistentDB:GetString("scope_global")).version, 3)
end

function TestWatchdogMigrations:testASnapshotBelowOneAndALevelAboveTwoLeavesTheBytes()
    local graph = oldGraph()
    graph.migrations = { Watchdog = 3 }
    local before = token({
        version = 0,
        note = "keep-alert",
        graph = graph,
        layout = oldLayout(),
    })
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {
            { id = 4, kind = "alert", name = "Future", enabled = true },
        },
    }))
    PersistentDB:SetString("scope_global_alert_4", before)

    local loaded, unread, _, restored = Store.LoadScope("global")

    luaunit.assertEquals(loaded.entries[1].name, "Future")
    luaunit.assertNil(loaded.entries[1].graph)
    luaunit.assertEquals(unread, { "Future" })
    luaunit.assertEquals(#restored, 0)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_4"), before)
end

function TestWatchdogMigrations:testAThrowingGraphDoesNotStopTheRestOfTheScope()
    local function alert(id, name)
        return { id = id, kind = "alert", name = name, enabled = true }
    end
    local broken = token({
        version = 1,
        graph = { version = 1, nodes = { {} }, connections = {} },
        layout = {},
    })
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = { alert(1, "First"), alert(2, "Broken"), alert(3, "Third") },
    }))
    PersistentDB:SetString("scope_global_alert_1", token({
        version = 1,
        graph = oldGraph(),
        layout = oldLayout(),
    }))
    PersistentDB:SetString("scope_global_alert_2", broken)
    PersistentDB:SetString("scope_global_alert_3", token({
        version = 1,
        graph = oldGraph(),
        layout = oldLayout(),
    }))

    local loaded, unread, _, restored = Store.LoadScope("global")

    luaunit.assertEquals(unread, { "Broken" })
    luaunit.assertEquals(loaded.entries[1].graph.nodes[2].type, "trigger.npc_spawn")
    luaunit.assertEquals(loaded.entries[1].graph.migrations.Watchdog, 2)
    luaunit.assertNil(loaded.entries[2].graph)
    luaunit.assertEquals(loaded.entries[3].graph.nodes[2].type, "trigger.npc_spawn")
    luaunit.assertEquals(loaded.entries[3].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_2"), broken)
    luaunit.assertEquals(#restored, 2)
end

function TestWatchdogMigrations:testAThrowWhileArmingPutsTheSavedGraphBack()
    local inner = RewriteEntitySpawn.Apply
    RewriteEntitySpawn.Apply = function()
        error("spawn rewrite failed")
    end
    local gate = token({
        version = 1,
        graph = oldGraph(),
        layout = oldLayout(),
    })
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {
            { id = 4, kind = "alert", name = "Gate", enabled = true },
            { id = 5, kind = "alert", name = "Kept", enabled = true },
        },
    }))
    PersistentDB:SetString("scope_global_alert_4", gate)
    PersistentDB:SetString("scope_global_alert_5", token({
        version = 1,
        graph = {
            version = 1,
            migrations = { Watchdog = 2 },
            nodes = {
                {
                    id = 1,
                    type = "action.screen_flash",
                    controls = { color = { r = 1, g = 2, b = 3, a = 4 } },
                },
            },
            connections = {},
        },
        layout = {},
    }))

    local loaded, _, _, restored = Store.LoadScope("global")
    RewriteEntitySpawn.Apply = inner

    luaunit.assertEquals(#restored, 1)
    luaunit.assertEquals(restored[1].id, 5)
    luaunit.assertNil(loaded.entries[1].graph)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_4"), gate)

    local _, _, _, again = Store.LoadScope("global")
    local saved = untok(PersistentDB:GetString("scope_global_alert_4"))
    luaunit.assertEquals(#again, 2)
    luaunit.assertEquals(saved.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(#saved.graph.nodes, 3)
    luaunit.assertNil(saved.graph.nodes[1].controls.dismissOn)
    luaunit.assertEquals(#saved.layout, 3)
end

function TestWatchdogMigrations:testScopeLoadDeserializesEachAlertOnce()
    local calls = 0
    local inner = LibNodeGraph.Deserialize
    LibNodeGraph.Deserialize = function(...)
        calls = calls + 1
        return inner(...)
    end
    local function alertToken(id, watchdog)
        return token({
            version = 1,
            graph = {
                version = 1,
                migrations = { Watchdog = watchdog },
                nodes = { { id = id, type = "fixture.note", controls = {} } },
                connections = {},
            },
            layout = {},
        })
    end
    local refused = alertToken(1, 3)
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {
            { id = 1, kind = "alert", name = "First", enabled = true },
            { id = 2, kind = "alert", name = "Refused", enabled = true },
            { id = 3, kind = "alert", name = "Third", enabled = true },
        },
    }))
    PersistentDB:SetString("scope_global_alert_1", alertToken(1, 2))
    PersistentDB:SetString("scope_global_alert_2", refused)
    PersistentDB:SetString("scope_global_alert_3", alertToken(3, 2))

    local _, unread, _, restored = Store.LoadScope("global")
    LibNodeGraph.Deserialize = inner

    luaunit.assertEquals(calls, 3)
    luaunit.assertEquals(#restored, 2)
    luaunit.assertEquals(restored[1].id, 1)
    luaunit.assertEquals(restored[2].id, 3)
    luaunit.assertEquals(unread, { "Refused" })
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_2"), refused)
end

function TestWatchdogMigrations:testAPresetPayloadBelowOneAndALevelAboveTwoLeavesTheBytes()
    local graph = oldGraph()
    graph.migrations = { Watchdog = 3 }
    local payload = token({
        version = 0,
        note = "keep-payload",
        graph = graph,
        layout = oldLayout(),
    })
    local index = token({
        version = 2,
        presets = {
            {
                id = 3,
                name = "Future",
                variables = { { nodeId = 1, pinName = "color" } },
            },
        },
    })
    PersistentDB:SetString("scope_presets", index)
    PersistentDB:SetString("scope_presets_3", payload)

    local loaded = Presets.Load()

    luaunit.assertEquals(loaded.presets[1].name, "Future")
    luaunit.assertNil(loaded.presets[1].graph)
    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 1, pinName = "color" },
    })
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_3"), payload)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), index)
end

function TestWatchdogMigrations:testASnapshotBelowOneIsSavedAsOneWhenTheGraphIsKept()
    local graph = {
        version = 1,
        migrations = { Watchdog = 2 },
        nodes = {
            {
                id = 1,
                type = "action.screen_flash",
                controls = { color = { r = 1, g = 2, b = 3, a = 4 } },
            },
        },
        connections = {},
    }
    local layout = { { id = 1, x = 605, y = 328 } }
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {
            { id = 4, kind = "alert", name = "Current", enabled = true },
        },
    }))
    PersistentDB:SetString("scope_global_alert_4", token({
        version = 0,
        note = "keep-alert",
        graph = graph,
        layout = layout,
    }))

    local loaded, unread, _, restored = Store.LoadScope("global")

    local saved = untok(PersistentDB:GetString("scope_global_alert_4"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.note, "keep-alert")
    luaunit.assertEquals(saved.graph, graph)
    luaunit.assertEquals(saved.layout, layout)
    luaunit.assertEquals(unread, {})
    luaunit.assertEquals(loaded.entries[1].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(#restored, 1)
end

function TestWatchdogMigrations:testASnapshotBelowOneIsSavedAsOneWhenTheWalkRewrites()
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {
            { id = 4, kind = "alert", name = "Gate", enabled = true },
        },
    }))
    PersistentDB:SetString("scope_global_alert_4", token({
        version = 0,
        graph = oldGraph(),
        layout = oldLayout(),
    }))

    local loaded, _, _, restored = Store.LoadScope("global")

    local saved = untok(PersistentDB:GetString("scope_global_alert_4"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(saved.graph.nodes[2].type, "trigger.npc_spawn")
    luaunit.assertNil(saved.graph.nodes[1].controls.dismissOn)
    luaunit.assertEquals(loaded.entries[1].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(#restored, 1)
end

function TestWatchdogMigrations:testAPresetPayloadBelowOneIsSavedAsOneWhenTheGraphIsKept()
    local graph = {
        version = 1,
        migrations = { Watchdog = 2 },
        nodes = {
            {
                id = 1,
                type = "action.screen_flash",
                controls = { color = { r = 1, g = 2, b = 3, a = 4 } },
            },
        },
        connections = {},
    }
    local layout = { { id = 1, x = 4, y = 5 } }
    local indexBefore = token({
        version = 2,
        presets = {
            {
                id = 3,
                name = "Current",
                variables = { { nodeId = 1, pinName = "color" } },
            },
        },
    })
    PersistentDB:SetString("scope_presets", indexBefore)
    PersistentDB:SetString("scope_presets_3", token({
        version = 0,
        note = "keep-payload",
        graph = graph,
        layout = layout,
    }))

    local loaded = Presets.Load()

    local saved = untok(PersistentDB:GetString("scope_presets_3"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.note, "keep-payload")
    luaunit.assertEquals(saved.graph, graph)
    luaunit.assertEquals(saved.layout, layout)
    luaunit.assertEquals(loaded.presets[1].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 1, pinName = "color" },
    })
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), indexBefore)
end

function TestWatchdogMigrations:testAWatchdogMigrationsAboveTwoStaysUnarmedAndNamed()
    local graph = oldGraph()
    graph.migrations = { Watchdog = 3 }
    plantSplit("Future", graph, oldLayout())
    local before = PersistentDB:GetString("scope_global_alert_4")

    local loaded, unread, _, restored = Store.LoadScope("global")

    luaunit.assertEquals(loaded.entries[1].name, "Future")
    luaunit.assertNil(loaded.entries[1].graph)
    luaunit.assertEquals(unread, { "Future" })
    luaunit.assertEquals(#restored, 0)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_4"), before)
end

function TestWatchdogMigrations:testAFailedSaveOfAMigratedGraphDoesNotArm()
    plantSplit("Gate", oldGraph(), oldLayout())
    local before = PersistentDB:GetString("scope_global_alert_4")
    local scopeBefore = PersistentDB:GetString("scope_global")
    function PersistentDB:SetString()
        return false
    end

    local loaded, unread, _, restored = Store.LoadScope("global")

    luaunit.assertEquals(loaded.entries[1].name, "Gate")
    luaunit.assertNil(loaded.entries[1].graph)
    luaunit.assertEquals(unread, { "Gate" })
    luaunit.assertEquals(#restored, 0)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_4"), before)
    luaunit.assertEquals(PersistentDB:GetString("scope_global"), scopeBefore)
end

function TestWatchdogMigrations:testAnExistingStdIntegerIsLeftOnTheGraph()
    local graph = {
        version = 7,
        migrations = { LibNodeGraphStd = 4 },
        nodes = {
            { id = 1, type = "trigger.entity_spawn", controls = { kind = "player" } },
        },
        connections = {},
    }
    plantSplit("Spawn", graph, {})

    local loaded = Store.LoadScope("global")
    local saved = untok(PersistentDB:GetString("scope_global_alert_4"))

    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.graph.version, 7)
    luaunit.assertEquals(saved.graph.migrations.LibNodeGraphStd, 4)
    luaunit.assertEquals(saved.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(saved.graph.nodes[1].type, "trigger.player_spawn")
    luaunit.assertEquals(loaded.entries[1].graph.migrations.LibNodeGraphStd, 4)
    luaunit.assertEquals(untok(PersistentDB:GetString("scope_global")).version, 3)
end

function TestWatchdogMigrations:testARefusingStdFunctionLeavesTheAlertUnarmed()
    local registry = Registry.new()
    registry:RegisterMigrate(function(data)
        local level = 0
        if type(data.migrations) == "table" and data.migrations.LibNodeGraphStd ~= nil then
            level = data.migrations.LibNodeGraphStd
        end
        if level > 1 then
            return false
        end
    end)
    WatchdogMigrations.Register(registry)
    WatchdogMigrations.Bind(registry)
    local graph = oldGraph()
    graph.migrations = { LibNodeGraphStd = 9 }
    plantSplit("Future", graph, oldLayout())
    local before = PersistentDB:GetString("scope_global_alert_4")

    local loaded, unread, _, restored = Store.LoadScope("global")

    luaunit.assertEquals(unread, { "Future" })
    luaunit.assertNil(loaded.entries[1].graph)
    luaunit.assertEquals(#restored, 0)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_4"), before)
    local saved = untok(before)
    luaunit.assertEquals(saved.graph.migrations.LibNodeGraphStd, 9)
    luaunit.assertNil(saved.graph.migrations.Watchdog)
    luaunit.assertEquals(saved.graph.nodes[1].controls.dismissOn, "mouse")
end

local function legacyBucket()
    return {
        version = 2,
        entries = {
            {
                id = 4,
                kind = "alert",
                name = "Gate",
                enabled = true,
                graph = oldGraph(),
                layout = oldLayout(),
            },
        },
    }
end

function TestWatchdogMigrations:testLegacyBucketCopySavesLevelTwoAndLeavesTheOldKey()
    local text = LibNodeGraph.Json.Default.encode(legacyBucket())
    PersistentDB:SetString("global", text)

    luaunit.assertNil(Store.MigrateScope("global"))

    luaunit.assertEquals(PersistentDB:GetString("global"), text)
    local saved = untok(PersistentDB:GetString("scope_global_alert_4"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.graph.version, 1)
    luaunit.assertEquals(saved.graph.migrations.Watchdog, 2)
    luaunit.assertNil(saved.graph.migrations.LibNodeGraphStd)
    luaunit.assertEquals(#saved.graph.nodes, 3)
    luaunit.assertEquals(saved.graph.nodes[2].type, "trigger.npc_spawn")
    luaunit.assertEquals(untok(PersistentDB:GetString("scope_global")).version, 3)
    local _, _, _, restored = Store.LoadScope("global")
    luaunit.assertEquals(#restored, 1)
end

function TestWatchdogMigrations:testAFailedLegacyCopyDoesNotArm()
    local text = LibNodeGraph.Json.Default.encode(legacyBucket())
    PersistentDB:SetString("global", text)
    function PersistentDB:SetString()
        return false
    end

    local failure = Store.MigrateScope("global")

    luaunit.assertNotNil(failure)
    luaunit.assertEquals(PersistentDB:GetString("global"), text)
    luaunit.assertNil(PersistentDB:GetString("scope_global"))
    local loaded, unread, _, restored = Store.LoadScope("global")
    luaunit.assertEquals(unread, { "Gate" })
    luaunit.assertEquals(loaded.entries[1].name, "Gate")
    luaunit.assertNil(loaded.entries[1].graph)
    luaunit.assertEquals(#restored, 0)
    luaunit.assertEquals(PersistentDB:GetString("global"), text)
end

function TestWatchdogMigrations:testARefusedLegacyCopySavesTheGraphAndDoesNotArm()
    local bucket = legacyBucket()
    bucket.entries[1].graph.migrations = { Watchdog = 3 }
    local text = LibNodeGraph.Json.Default.encode(bucket)
    PersistentDB:SetString("global", text)

    luaunit.assertNil(Store.MigrateScope("global"))

    luaunit.assertEquals(PersistentDB:GetString("global"), text)
    local saved = untok(PersistentDB:GetString("scope_global_alert_4"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.graph.migrations.Watchdog, 3)
    luaunit.assertEquals(saved.graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(saved.graph.nodes[2].type, "trigger.entity_spawn")
    luaunit.assertNil(saved.graph.migrations.LibNodeGraphStd)

    local loaded, unread, _, restored = Store.LoadScope("global")
    luaunit.assertEquals(loaded.entries[1].name, "Gate")
    luaunit.assertNil(loaded.entries[1].graph)
    luaunit.assertEquals(unread, { "Gate" })
    luaunit.assertEquals(#restored, 0)
    local again = untok(PersistentDB:GetString("scope_global_alert_4"))
    luaunit.assertEquals(again.graph.migrations.Watchdog, 3)
    luaunit.assertEquals(again.graph.nodes[1].controls.dismissOn, "mouse")
end

function TestWatchdogMigrations:testARefusingStdMigrateOnALegacyCopySavesTheGraphAndDoesNotArm()
    self.registry:RegisterMigrate(function(data)
        local level = 0
        if type(data.migrations) == "table" and data.migrations.LibNodeGraphStd ~= nil then
            level = data.migrations.LibNodeGraphStd
        end
        if level > 1 then
            return false
        end
    end)
    local bucket = legacyBucket()
    bucket.entries[1].graph.migrations = { LibNodeGraphStd = 9 }
    local text = LibNodeGraph.Json.Default.encode(bucket)
    PersistentDB:SetString("global", text)

    luaunit.assertNil(Store.MigrateScope("global"))

    luaunit.assertEquals(PersistentDB:GetString("global"), text)
    local saved = untok(PersistentDB:GetString("scope_global_alert_4"))
    luaunit.assertEquals(saved.graph.migrations.LibNodeGraphStd, 9)
    luaunit.assertNil(saved.graph.migrations.Watchdog)
    luaunit.assertEquals(saved.graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(saved.graph.nodes[2].type, "trigger.entity_spawn")

    local loaded, unread, _, restored = Store.LoadScope("global")
    luaunit.assertEquals(unread, { "Gate" })
    luaunit.assertNil(loaded.entries[1].graph)
    luaunit.assertEquals(#restored, 0)
    local again = untok(PersistentDB:GetString("scope_global_alert_4"))
    luaunit.assertEquals(again.graph.migrations.LibNodeGraphStd, 9)
    luaunit.assertNil(again.graph.migrations.Watchdog)
end

local function spawnPresetGraph()
    return {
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
        },
        connections = {},
    }
end

function TestWatchdogMigrations:testPresetLoadDropsARemovedMarkAndKeepsTheOther()
    PersistentDB:SetString("scope_presets", token({
        version = 2,
        presets = {
            {
                id = 3,
                name = "Old",
                variables = {
                    { nodeId = 4, pinName = "nameMatch" },
                    { nodeId = 4, pinName = "mineOnly" },
                },
            },
        },
    }))
    PersistentDB:SetString("scope_presets_3", token({
        version = 1,
        graph = spawnPresetGraph(),
        layout = { { id = 4, x = 1, y = 2 } },
    }))

    local loaded = Presets.Load()
    local payload = untok(PersistentDB:GetString("scope_presets_3"))
    local index = untok(PersistentDB:GetString("scope_presets"))

    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
    luaunit.assertEquals(loaded.presets[1].graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(loaded.presets[1].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(loaded.presets[1].graph.version, 1)
    luaunit.assertEquals(payload.version, 1)
    luaunit.assertEquals(payload.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(payload.graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(index.version, 2)
    luaunit.assertEquals(index.presets[1].variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
end

function TestWatchdogMigrations:testAPresetAlreadyAtTwoIsNotRewritten()
    local graph = {
        version = 1,
        migrations = { Watchdog = 2 },
        nodes = {
            { id = 4, type = "trigger.npc_spawn", controls = {} },
        },
        connections = {},
    }
    PersistentDB:SetString("scope_presets", token({
        version = 2,
        presets = {
            {
                id = 3,
                name = "Current",
                variables = { { nodeId = 4, pinName = "nameMatch" } },
            },
        },
    }))
    PersistentDB:SetString("scope_presets_3", token({
        version = 1,
        graph = graph,
        layout = { { id = 4, x = 1, y = 2 } },
    }))
    local indexBefore = PersistentDB:GetString("scope_presets")
    local payloadBefore = PersistentDB:GetString("scope_presets_3")

    local loaded = Presets.Load()

    luaunit.assertEquals(loaded.presets[1].graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), indexBefore)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_3"), payloadBefore)
end

function TestWatchdogMigrations:testAFailedPresetSaveLeavesThePreviousBytes()
    PersistentDB:SetString("scope_presets", token({
        version = 2,
        presets = {
            {
                id = 3,
                name = "Old",
                variables = {
                    { nodeId = 4, pinName = "nameMatch" },
                    { nodeId = 4, pinName = "mineOnly" },
                },
            },
        },
    }))
    PersistentDB:SetString("scope_presets_3", token({
        version = 1,
        graph = spawnPresetGraph(),
        layout = { { id = 4, x = 1, y = 2 } },
    }))
    local indexBefore = PersistentDB:GetString("scope_presets")
    local payloadBefore = PersistentDB:GetString("scope_presets_3")
    function PersistentDB:SetString()
        return false
    end

    local loaded = Presets.Load()

    luaunit.assertNil(loaded.presets[1].graph)
    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 4, pinName = "nameMatch" },
        { nodeId = 4, pinName = "mineOnly" },
    })
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), indexBefore)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_3"), payloadBefore)
end

function TestWatchdogMigrations:testAFailedPayloadWriteRestoresThePresetIndex()
    PersistentDB:SetString("scope_presets", token({
        version = 2,
        presets = {
            {
                id = 3,
                name = "Old",
                variables = {
                    { nodeId = 4, pinName = "nameMatch" },
                    { nodeId = 4, pinName = "mineOnly" },
                },
            },
        },
    }))
    PersistentDB:SetString("scope_presets_3", token({
        version = 1,
        graph = spawnPresetGraph(),
        layout = { { id = 4, x = 1, y = 2 } },
    }))
    local indexBefore = PersistentDB:GetString("scope_presets")
    local payloadBefore = PersistentDB:GetString("scope_presets_3")
    local inner = PersistentDB.SetString
    function PersistentDB:SetString(key, value)
        if key == "scope_presets_3" then return false end
        return inner(self, key, value)
    end

    local loaded = Presets.Load()

    luaunit.assertNil(loaded.presets[1].graph)
    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 4, pinName = "nameMatch" },
        { nodeId = 4, pinName = "mineOnly" },
    })
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), indexBefore)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_3"), payloadBefore)
end

local function markedSpawnPreset(id, name)
    return {
        id = id,
        name = name,
        variables = {
            { nodeId = 4, pinName = "nameMatch" },
            { nodeId = 4, pinName = "mineOnly" },
        },
    }
end

function TestWatchdogMigrations:testALaterPayloadFailureRestoresTheEarlierGraph()
    PersistentDB:SetString("scope_presets", token({
        version = 2,
        presets = { markedSpawnPreset(3, "First"), markedSpawnPreset(4, "Second") },
    }))
    local first = token({
        version = 1,
        graph = spawnPresetGraph(),
        layout = { { id = 4, x = 1, y = 2 } },
    })
    local second = token({
        version = 1,
        graph = spawnPresetGraph(),
        layout = { { id = 4, x = 3, y = 4 } },
    })
    PersistentDB:SetString("scope_presets_3", first)
    PersistentDB:SetString("scope_presets_4", second)
    local indexBefore = PersistentDB:GetString("scope_presets")
    local inner = PersistentDB.SetString
    function PersistentDB:SetString(key, value)
        if key == "scope_presets_4" then return false end
        return inner(self, key, value)
    end

    local loaded = Presets.Load()

    luaunit.assertNil(loaded.presets[1].graph)
    luaunit.assertNil(loaded.presets[2].graph)
    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 4, pinName = "nameMatch" },
        { nodeId = 4, pinName = "mineOnly" },
    })
    luaunit.assertEquals(loaded.presets[2].variables, {
        { nodeId = 4, pinName = "nameMatch" },
        { nodeId = 4, pinName = "mineOnly" },
    })
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), indexBefore)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_3"), first)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_4"), second)
end

function TestWatchdogMigrations:testAFailedPayloadRollbackKeepsTheMigratedGraphWithItsMarks()
    PersistentDB:SetString("scope_presets", token({
        version = 2,
        presets = { markedSpawnPreset(3, "First"), markedSpawnPreset(4, "Second") },
    }))
    local first = token({
        version = 1,
        graph = spawnPresetGraph(),
        layout = { { id = 4, x = 1, y = 2 } },
    })
    local second = token({
        version = 1,
        graph = spawnPresetGraph(),
        layout = { { id = 4, x = 3, y = 4 } },
    })
    PersistentDB:SetString("scope_presets_3", first)
    PersistentDB:SetString("scope_presets_4", second)
    local writes = 0
    local inner = PersistentDB.SetString
    function PersistentDB:SetString(key, value)
        if key == "scope_presets_4" then return false end
        if key == "scope_presets_3" then
            writes = writes + 1
            if writes > 1 then return false end
        end
        return inner(self, key, value)
    end

    local loaded = Presets.Load()
    local payload = untok(PersistentDB:GetString("scope_presets_3"))
    local index = untok(PersistentDB:GetString("scope_presets"))

    luaunit.assertEquals(loaded.presets[1].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(loaded.presets[1].graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
    luaunit.assertNil(loaded.presets[2].graph)
    luaunit.assertEquals(payload.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(payload.graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(index.presets[1].variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
    luaunit.assertEquals(index.presets[2].variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_4"), second)

    PersistentDB.SetString = inner
    local again = Presets.Load()
    luaunit.assertEquals(again.presets[1].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(again.presets[1].variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
    luaunit.assertEquals(untok(PersistentDB:GetString("scope_presets_3")).graph.migrations.Watchdog, 2)
end

function TestWatchdogMigrations:testAThrowingPresetPayloadDoesNotStopTheRestOfTheIndex()
    local current = {
        version = 1,
        migrations = { Watchdog = 2 },
        nodes = { { id = 1, type = "fixture.note", controls = {} } },
        connections = {},
    }
    local stale = token({ version = 0, graph = current, layout = {} })
    local broken = token({
        version = 1,
        graph = { version = 1, nodes = { {} }, connections = {} },
        layout = {},
    })
    PersistentDB:SetString("scope_presets", token({
        version = 2,
        presets = {
            { id = 1, name = "Current", variables = {} },
            { id = 2, name = "Broken", variables = {} },
            markedSpawnPreset(3, "Old"),
        },
    }))
    PersistentDB:SetString("scope_presets_1", stale)
    PersistentDB:SetString("scope_presets_2", broken)
    PersistentDB:SetString("scope_presets_3", token({
        version = 1,
        graph = spawnPresetGraph(),
        layout = { { id = 4, x = 1, y = 2 } },
    }))

    local loaded = Presets.Load()

    luaunit.assertEquals(#loaded.presets, 3)
    luaunit.assertEquals(untok(PersistentDB:GetString("scope_presets_1")).version, 1)
    luaunit.assertEquals(loaded.presets[1].graph.migrations.Watchdog, 2)
    luaunit.assertNil(loaded.presets[2].graph)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_2"), broken)
    luaunit.assertEquals(loaded.presets[3].graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(loaded.presets[3].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(loaded.presets[3].variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
end

function TestWatchdogMigrations:testLegacyPresetsCopyDoesNotWriteTheOldKey()
    local text = LibNodeGraph.Json.Default.encode({
        version = 1,
        presets = {
            {
                id = 3,
                name = "Old",
                graph = {
                    version = 1,
                    nodes = {
                        {
                            id = 4,
                            type = "trigger.entity_spawn",
                            controls = { kind = "object", mineOnly = true },
                        },
                    },
                    connections = {},
                },
                layout = { { id = 4, x = 8, y = 9 } },
                variables = {
                    { nodeId = 4, pinName = "kind" },
                    { nodeId = 4, pinName = "mineOnly" },
                    { nodeId = 4, pinName = "count" },
                },
            },
        },
    })
    PersistentDB:SetString("presets", text)

    luaunit.assertNil(Presets.Migrate())

    luaunit.assertEquals(PersistentDB:GetString("presets"), text)
    local payload = untok(PersistentDB:GetString("scope_presets_3"))
    luaunit.assertEquals(payload.version, 1)
    luaunit.assertEquals(payload.graph.version, 1)
    luaunit.assertEquals(payload.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(payload.graph.nodes[1].type, "trigger.ground_item")
    local index = untok(PersistentDB:GetString("scope_presets"))
    luaunit.assertEquals(index.version, 2)
    luaunit.assertEquals(index.presets[1].variables, {
        { nodeId = 4, pinName = "mineOnly" },
        { nodeId = 4, pinName = "count" },
    })
end

function TestWatchdogMigrations:testARefusedLegacyPresetCopySavesTheGraphAndDoesNotOfferIt()
    local graph = oldGraph()
    graph.migrations = { Watchdog = 3 }
    local text = LibNodeGraph.Json.Default.encode({
        version = 1,
        presets = {
            {
                id = 3,
                name = "Future",
                graph = graph,
                layout = oldLayout(),
                variables = { { nodeId = 1, pinName = "color" } },
            },
        },
    })
    PersistentDB:SetString("presets", text)

    luaunit.assertNil(Presets.Migrate())

    luaunit.assertEquals(PersistentDB:GetString("presets"), text)
    local payload = untok(PersistentDB:GetString("scope_presets_3"))
    luaunit.assertEquals(payload.version, 1)
    luaunit.assertEquals(payload.graph.migrations.Watchdog, 3)
    luaunit.assertEquals(payload.graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(payload.graph.nodes[2].type, "trigger.entity_spawn")

    local loaded = Presets.Load()
    luaunit.assertEquals(loaded.presets[1].name, "Future")
    luaunit.assertNil(loaded.presets[1].graph)
    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 1, pinName = "color" },
    })
    local entry = PresetCopy.Instantiate(Store.Empty(), 3, self.registry, nil)
    luaunit.assertNil(entry)
    local again = untok(PersistentDB:GetString("scope_presets_3"))
    luaunit.assertEquals(again.graph.migrations.Watchdog, 3)
    luaunit.assertEquals(again.graph.nodes[1].controls.dismissOn, "mouse")
end

function TestWatchdogMigrations:testARefusingStdMigrateOnALegacyPresetSavesTheGraphAndDoesNotOfferIt()
    self.registry:RegisterMigrate(function(data)
        local level = 0
        if type(data.migrations) == "table" and data.migrations.LibNodeGraphStd ~= nil then
            level = data.migrations.LibNodeGraphStd
        end
        if level > 1 then
            return false
        end
    end)
    local text = LibNodeGraph.Json.Default.encode({
        version = 1,
        presets = {
            {
                id = 3,
                name = "Future",
                graph = {
                    version = 1,
                    migrations = { LibNodeGraphStd = 9 },
                    nodes = {
                        {
                            id = 4,
                            type = "trigger.entity_spawn",
                            controls = { kind = "npc", mineOnly = true },
                        },
                    },
                    connections = {},
                },
                layout = { { id = 4, x = 8, y = 9 } },
                variables = {
                    { nodeId = 4, pinName = "mineOnly" },
                    { nodeId = 4, pinName = "nameMatch" },
                },
            },
        },
    })
    PersistentDB:SetString("presets", text)

    luaunit.assertNil(Presets.Migrate())

    luaunit.assertEquals(PersistentDB:GetString("presets"), text)
    local payload = untok(PersistentDB:GetString("scope_presets_3"))
    luaunit.assertEquals(payload.graph.migrations.LibNodeGraphStd, 9)
    luaunit.assertNil(payload.graph.migrations.Watchdog)
    luaunit.assertEquals(payload.graph.nodes[1].type, "trigger.entity_spawn")
    luaunit.assertEquals(payload.graph.nodes[1].controls.kind, "npc")
    local index = untok(PersistentDB:GetString("scope_presets"))
    luaunit.assertEquals(index.presets[1].variables, {
        { nodeId = 4, pinName = "mineOnly" },
        { nodeId = 4, pinName = "nameMatch" },
    })

    local loaded = Presets.Load()
    luaunit.assertEquals(loaded.presets[1].name, "Future")
    luaunit.assertNil(loaded.presets[1].graph)
    luaunit.assertEquals(loaded.presets[1].variables, {
        { nodeId = 4, pinName = "mineOnly" },
        { nodeId = 4, pinName = "nameMatch" },
    })
    local entry = PresetCopy.Instantiate(Store.Empty(), 3, self.registry, nil)
    luaunit.assertNil(entry)
end

function TestWatchdogMigrations:testPackAlertPresetDropsARemovedMarkAndStoresLevelTwo()
    self.registry:RegisterNodeType("trigger.npc_spawn", {
        category = "trigger",
        pins = {
            { name = "nameMatch", kind = "data", direction = "in", dataType = "matcher" },
            { name = "Spawned", kind = "exec", direction = "out" },
        },
        run = function() end,
    })
    local snapshot = {
        name = "Pack spawn",
        graph = spawnPresetGraph(),
        layout = { { id = 4, x = 3, y = 4 } },
        variables = {
            { nodeId = 4, pinName = "nameMatch" },
            { nodeId = 4, pinName = "mineOnly" },
        },
    }

    local entry, _, _, err = PresetCopy.InstantiateSnapshot(
        Store.Empty(), snapshot, self.registry, { "kept" })

    luaunit.assertNil(err)
    luaunit.assertEquals(snapshot.variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
    luaunit.assertEquals(snapshot.graph.version, 1)
    luaunit.assertEquals(snapshot.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(snapshot.graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(entry.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(entry.graph.nodes[1].type, "trigger.npc_spawn")
end

function TestWatchdogMigrations:testPackCopyAsksForTheMarksThatRemain()
    self.registry:RegisterNodeType("trigger.npc_spawn", {
        category = "trigger",
        pins = {
            { name = "nameMatch", kind = "data", direction = "in", dataType = "matcher" },
            { name = "Spawned", kind = "exec", direction = "out" },
        },
        run = function() end,
    })
    local snapshot = {
        name = "Pack spawn",
        graph = spawnPresetGraph(),
        variables = {
            { nodeId = 4, pinName = "nameMatch" },
            { nodeId = 4, pinName = "mineOnly" },
        },
    }
    local bucket = Store.Empty()

    local entry, _, _, err = PresetCopy.InstantiateSnapshot(bucket, snapshot, self.registry)

    luaunit.assertNil(entry)
    luaunit.assertEquals(err, "variables")
    luaunit.assertEquals(bucket.entries, {})
    luaunit.assertEquals(snapshot.variables, {
        { nodeId = 4, pinName = "nameMatch" },
    })
    luaunit.assertEquals(snapshot.graph.migrations.Watchdog, 2)

    local created, live, _, baked = PresetCopy.InstantiateSnapshot(bucket, snapshot, self.registry, {
        "kept",
    })
    luaunit.assertNil(baked)
    luaunit.assertEquals(created.name, "Pack spawn")
    luaunit.assertEquals(live:GetControl(4, "nameMatch").needle, "kept")
end

function TestWatchdogMigrations:testARemovedMarkDoesNotAskForAnAnswer()
    local snapshot = {
        name = "Pack spawn",
        graph = spawnPresetGraph(),
        variables = { { nodeId = 4, pinName = "mineOnly" } },
    }
    local bucket = Store.Empty()

    local entry, _, _, err = PresetCopy.InstantiateSnapshot(bucket, snapshot, self.registry)

    luaunit.assertNil(err)
    luaunit.assertEquals(entry.name, "Pack spawn")
    luaunit.assertEquals(#bucket.entries, 1)
    luaunit.assertEquals(snapshot.variables, {})
    luaunit.assertEquals(snapshot.graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(snapshot.graph.migrations.Watchdog, 2)
end

function TestWatchdogMigrations:testACursorAboveCurrentFailsBeforeItAsksForVariables()
    local graph = spawnPresetGraph()
    graph.migrations = { Watchdog = 3 }
    local snapshot = {
        name = "Future",
        graph = graph,
        variables = {
            { nodeId = 4, pinName = "nameMatch" },
            { nodeId = 4, pinName = "mineOnly" },
        },
    }
    local bucket = Store.Empty()

    local entry, _, _, err = PresetCopy.InstantiateSnapshot(bucket, snapshot, self.registry)

    luaunit.assertNil(entry)
    luaunit.assertEquals(err, "Could not copy the preset graph.")
    luaunit.assertEquals(bucket.entries, {})
    luaunit.assertEquals(snapshot.variables, {
        { nodeId = 4, pinName = "nameMatch" },
        { nodeId = 4, pinName = "mineOnly" },
    })
    luaunit.assertEquals(snapshot.graph.migrations.Watchdog, 3)
    luaunit.assertEquals(snapshot.graph.nodes[1].type, "trigger.entity_spawn")
    luaunit.assertEquals(snapshot.graph.nodes[1].controls.mineOnly, true)
end

function TestWatchdogMigrations:testImportWalksThePasteAndLeavesTheScopeAlone()
    local doc = Store.Empty()
    doc.entries[1] = {
        id = 1,
        kind = "alert",
        name = "Stay",
        enabled = true,
        graph = oldGraph(),
        layout = oldLayout(),
    }
    local text = LibNodeGraph.Json.Default.encode({
        schemaVersion = 1,
        pluginVersion = "not-a-cursor",
        entries = {
            {
                kind = "group",
                name = "Folder",
                enabled = true,
                children = {
                    {
                        kind = "alert",
                        name = "Pasted",
                        enabled = true,
                        graph = oldGraph(),
                        layout = oldLayout(),
                    },
                },
            },
        },
    })

    local ok = Export.Import(doc, text, { registry = self.registry })

    luaunit.assertTrue(ok)
    luaunit.assertEquals(doc.entries[1].graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(doc.entries[1].graph.nodes[2].type, "trigger.entity_spawn")
    luaunit.assertNil(doc.entries[1].graph.migrations)
    luaunit.assertNil(doc.entries[2].graph)
    local groupHasMigrations = false
    for key in pairs(doc.entries[2]) do
        if key == "migrations" then groupHasMigrations = true end
    end
    luaunit.assertFalse(groupHasMigrations)
    local pasted = doc.entries[2].children[1]
    luaunit.assertEquals(pasted.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(#pasted.graph.nodes, 3)
    luaunit.assertEquals(pasted.graph.nodes[2].type, "trigger.npc_spawn")
    luaunit.assertEquals(pasted.graph.version, 1)
end

function TestWatchdogMigrations:testAnOlderSchemaImports()
    local doc = Store.Empty()
    local text = LibNodeGraph.Json.Default.encode({
        schemaVersion = 0,
        pluginVersion = "0.0.1",
        entries = {
            {
                kind = "alert",
                name = "Pasted",
                enabled = true,
                graph = {
                    version = 1,
                    nodes = {
                        { id = 1, type = "trigger.entity_spawn", controls = { kind = "npc" } },
                    },
                    connections = {},
                },
                layout = {},
            },
        },
    })

    local ok = Export.Import(doc, text, { registry = self.registry })

    luaunit.assertTrue(ok)
    luaunit.assertEquals(doc.entries[1].graph.nodes[1].type, "trigger.npc_spawn")
    luaunit.assertEquals(doc.entries[1].graph.migrations.Watchdog, 2)
    luaunit.assertEquals(doc.entries[1].graph.version, 1)
end

function TestWatchdogMigrations:testANewerSchemaIsRefusedBeforeTheWalk()
    local doc = Store.Empty()
    doc.entries[1] = {
        id = 1,
        kind = "alert",
        name = "Stay",
        enabled = true,
        graph = oldGraph(),
        layout = oldLayout(),
    }
    local text = LibNodeGraph.Json.Default.encode({
        schemaVersion = 2,
        pluginVersion = "9.9.9",
        entries = {
            {
                kind = "alert",
                name = "Future",
                enabled = true,
                graph = oldGraph(),
                layout = oldLayout(),
            },
        },
    })

    local ok = Export.Import(doc, text, { registry = self.registry })

    luaunit.assertFalse(ok)
    luaunit.assertEquals(#doc.entries, 1)
    luaunit.assertEquals(doc.entries[1].name, "Stay")
    luaunit.assertEquals(doc.entries[1].graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(doc.entries[1].graph.nodes[2].type, "trigger.entity_spawn")
    luaunit.assertNil(doc.entries[1].graph.migrations)
end

-- An earlier migrate function rewrites the table, then Watchdog refuses.
-- Deserialize restores the paste. The saved key is that paste, and the alert is not armed.
function TestWatchdogMigrations:testImportOfARefusedGraphDoesNotSaveThePartialRewrite()
    local registry = Registry.new()
    registry:RegisterMigrate(function(data)
        data.nodes[1].controls.color = { r = 9, g = 9, b = 9, a = 9 }
        if type(data.migrations) ~= "table" then
            data.migrations = {}
        end
        data.migrations.Earlier = 1
        return true
    end)
    WatchdogMigrations.Register(registry)
    WatchdogMigrations.Bind(registry)
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {},
    }))
    local graph = oldGraph()
    graph.migrations = { Watchdog = 3 }
    local text = LibNodeGraph.Json.Default.encode({
        schemaVersion = 1,
        pluginVersion = "not-a-cursor",
        entries = {
            {
                kind = "alert",
                name = "Future",
                enabled = true,
                graph = graph,
                layout = oldLayout(),
            },
        },
    })
    local runtime = { alerts = {} }
    function runtime:AddAlert(id, name, live, enabled, bucketKey)
        self.alerts[#self.alerts + 1] = {
            id = id,
            name = name,
            graph = live,
            enabled = enabled,
            bucketKey = bucketKey,
        }
    end
    local doc = Store.Empty()
    local list = {}
    local edits = ScopeEdits.new({
        store = Store,
        runtime = runtime,
        registry = registry,
        bucket = function()
            return doc, "global", list
        end,
    })

    local _, imported = edits:ImportJson("global", text)

    luaunit.assertEquals(imported, true)
    luaunit.assertEquals(doc.entries[1].name, "Future")
    luaunit.assertEquals(doc.entries[1].graph.nodes[1].controls.color, { r = 1, g = 2, b = 3, a = 4 })
    luaunit.assertEquals(doc.entries[1].graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(doc.entries[1].graph.nodes[2].type, "trigger.entity_spawn")
    luaunit.assertEquals(doc.entries[1].graph.migrations.Watchdog, 3)
    luaunit.assertNil(doc.entries[1].graph.migrations.Earlier)
    luaunit.assertEquals(runtime.alerts, {})
    luaunit.assertEquals(list, {})
    local saved = untok(PersistentDB:GetString("scope_global_alert_1"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.graph.nodes[1].controls.color, { r = 1, g = 2, b = 3, a = 4 })
    luaunit.assertEquals(saved.graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(saved.graph.nodes[2].type, "trigger.entity_spawn")
    luaunit.assertEquals(saved.graph.migrations.Watchdog, 3)
    luaunit.assertNil(saved.graph.migrations.Earlier)
    luaunit.assertEquals(#saved.graph.nodes, 2)
end

-- Watchdog rewrites, then a later function refuses. The saved key is the paste.
function TestWatchdogMigrations:testImportRefusedByALaterMigrateDoesNotSaveTheRewrite()
    local registry = Registry.new()
    WatchdogMigrations.Register(registry)
    registry:RegisterMigrate(function(data)
        local level = 0
        if type(data.migrations) == "table" and data.migrations.LibNodeGraphStd ~= nil then
            level = data.migrations.LibNodeGraphStd
        end
        if level > 1 then
            return false
        end
    end)
    WatchdogMigrations.Bind(registry)
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {},
    }))
    local graph = oldGraph()
    graph.migrations = { LibNodeGraphStd = 9 }
    local text = LibNodeGraph.Json.Default.encode({
        schemaVersion = 1,
        pluginVersion = "not-a-cursor",
        entries = {
            {
                kind = "alert",
                name = "Future",
                enabled = true,
                graph = graph,
                layout = oldLayout(),
            },
        },
    })
    local runtime = { alerts = {} }
    function runtime:AddAlert()
        self.alerts[#self.alerts + 1] = true
    end
    local doc = Store.Empty()
    local edits = ScopeEdits.new({
        store = Store,
        runtime = runtime,
        registry = registry,
        bucket = function()
            return doc, "global", {}
        end,
    })

    local _, imported = edits:ImportJson("global", text)

    luaunit.assertEquals(imported, true)
    luaunit.assertEquals(doc.entries[1].graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(doc.entries[1].graph.nodes[2].type, "trigger.entity_spawn")
    luaunit.assertEquals(doc.entries[1].graph.migrations.LibNodeGraphStd, 9)
    luaunit.assertNil(doc.entries[1].graph.migrations.Watchdog)
    luaunit.assertEquals(#doc.entries[1].graph.nodes, 2)
    luaunit.assertEquals(doc.entries[1].layout, oldLayout())
    luaunit.assertEquals(runtime.alerts, {})
    local saved = untok(PersistentDB:GetString("scope_global_alert_1"))
    luaunit.assertEquals(saved.graph.nodes[1].controls.dismissOn, "mouse")
    luaunit.assertEquals(saved.graph.nodes[2].type, "trigger.entity_spawn")
    luaunit.assertEquals(saved.graph.migrations.LibNodeGraphStd, 9)
    luaunit.assertNil(saved.graph.migrations.Watchdog)
    luaunit.assertEquals(#saved.graph.nodes, 2)
    luaunit.assertEquals(saved.layout, oldLayout())
end

-- One Deserialize builds the graph that is saved and armed.
function TestWatchdogMigrations:testImportDeserializesOnceThenSavesAndArms()
    PersistentDB:SetString("scope_global", token({
        version = 3,
        entries = {},
    }))
    local text = LibNodeGraph.Json.Default.encode({
        schemaVersion = 1,
        pluginVersion = "not-a-cursor",
        entries = {
            {
                kind = "alert",
                name = "Pasted",
                enabled = true,
                graph = oldGraph(),
                layout = oldLayout(),
            },
        },
    })
    local calls = 0
    local inner = LibNodeGraph.Deserialize
    LibNodeGraph.Deserialize = function(...)
        calls = calls + 1
        return inner(...)
    end
    local runtime = { alerts = {} }
    function runtime:AddAlert(id, name, live)
        self.alerts[#self.alerts + 1] = { id = id, name = name, graph = live }
    end
    local doc = Store.Empty()
    local list = {}
    local edits = ScopeEdits.new({
        store = Store,
        runtime = runtime,
        registry = self.registry,
        bucket = function()
            return doc, "global", list
        end,
    })

    local _, imported = edits:ImportJson("global", text)
    LibNodeGraph.Deserialize = inner

    luaunit.assertEquals(imported, true)
    luaunit.assertEquals(calls, 1)
    luaunit.assertEquals(#runtime.alerts, 1)
    luaunit.assertEquals(#list, 1)
    luaunit.assertEquals(runtime.alerts[1].graph, list[1].graph)
    local inputs = 0
    for _, node in pairs(runtime.alerts[1].graph.nodes) do
        local stored = node.unknown and node.unknown.type or node.typeKey
        if stored == "trigger.player_input" then inputs = inputs + 1 end
    end
    luaunit.assertEquals(inputs, 1)
    local saved = untok(PersistentDB:GetString("scope_global_alert_1"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.graph.migrations.Watchdog, 2)
    luaunit.assertEquals(saved.graph.nodes[2].type, "trigger.npc_spawn")
    luaunit.assertEquals(#saved.graph.nodes, 3)
end
