-- Document integers (#194). A lower integer is saved as the current one.
-- A higher integer and a missing integer stay on disk and are not loaded.
-- Alert keys and Preset payloads share the snapshot integer.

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
local Dialog = require("src/ui/dialog")
local Compress = require("src/compress")
local Registry = require("registry")
local DocIntegers = require("src/doc_integers")
local WatchdogMigrations = require("src/watchdog_migrations")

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

local function decodeToken(text)
    luaunit.assertEquals(type(text), "string")
    luaunit.assertEquals(text:sub(1, 3), "WD1")
    return LibNodeGraph.Json.Default.decode(Compress.decompress(text))
end

local function storeToken(key, payload)
    PersistentDB:SetString(key, Compress.compress(LibNodeGraph.Json.Default.encode(payload)))
end

local function watchWrites()
    local writes = 0
    local inner = PersistentDB.SetString
    function PersistentDB:SetString(key, value)
        writes = writes + 1
        return inner(self, key, value)
    end
    return function() return writes end
end

-- Enough of a PrettyUI host for Dialog.unreadAlerts to record its lines.
local function installDialogHost()
    local saved = { ui = _G.ui, prettyui = _G.prettyui, Vector4 = _G.Vector4 }
    _G.Vector4 = { new = function(r, g, b, a) return { r = r, g = g, b = b, a = a } end }
    local function widget()
        local w = {}
        function w:SetPos() end
        function w:SetSize() end
        function w:Destroy() end
        function w:MoveToFront() end
        return w
    end
    _G.ui = {
        Layer = { new = function() return widget() end },
        Rectangle = { new = function() return widget() end },
    }
    _G.prettyui = {
        FancyButton = { getSize = function() return 80, 27 end },
        Window = {
            new = function(_, options)
                local win = {
                    title = options.title,
                    texts = {},
                    buttons = {},
                    onClose = options.onClose,
                }
                function win:AddText(text) self.texts[#self.texts + 1] = text end
                function win:AddFancyButton(label)
                    self.buttons[#self.buttons + 1] = { label = label }
                end
                function win:Destroy() end
                return win
            end,
        },
    }
    return function()
        _G.ui = saved.ui
        _G.prettyui = saved.prettyui
        _G.Vector4 = saved.Vector4
    end
end

TestDocumentIntegers = {}

function TestDocumentIntegers:setUp()
    self.registry = Registry.new()
    self.registry:RegisterNodeType("fixture.trigger", {
        category = "trigger",
        pins = { { name = "out", kind = "exec", direction = "out" } },
        run = function(ctx) ctx:Fire("out") end,
    })
    PersistentDB = newFakePersistentDB()
end

function TestDocumentIntegers:tearDown()
    WatchdogMigrations.Bind(nil)
    Presets.SetLoadFailed(nil)
    Presets.SetSaveFailed(nil)
    PersistentDB = nil
end

function TestDocumentIntegers:testAScopeTreeBelow3IsSavedAs3AndItsEntriesStay()
    local entries = {
        {
            id = 1,
            kind = "group",
            name = "Folder",
            enabled = false,
            note = "keep-group",
            children = {
                {
                    id = 2,
                    kind = "alert",
                    name = "Horn",
                    enabled = true,
                    note = "keep-alert",
                },
            },
        },
    }
    local legacy = LibNodeGraph.Json.Default.encode({
        version = 2,
        entries = { { id = 9, kind = "alert", name = "Old", enabled = true } },
    })
    PersistentDB:SetString("global", legacy)
    storeToken("scope_global", {
        version = 2,
        note = "keep-doc",
        entries = entries,
    })

    local loaded = Store.LoadScope("global")

    local saved = decodeToken(PersistentDB:GetString("scope_global"))
    luaunit.assertEquals(saved.version, 3)
    luaunit.assertEquals(saved.entries, entries)
    luaunit.assertEquals(saved.note, "keep-doc")
    luaunit.assertNil(saved.migrations)
    luaunit.assertEquals(loaded.entries[1].name, "Folder")
    luaunit.assertEquals(loaded.entries[1].enabled, false)
    luaunit.assertEquals(loaded.entries[1].children[1].name, "Horn")
    luaunit.assertEquals(PersistentDB:GetString("global"), legacy)
end

function TestDocumentIntegers:testAScopeTreeAt3LoadsAndTheIntegerIsNotRewritten()
    local token = Compress.compress(LibNodeGraph.Json.Default.encode({
        version = 3,
        entries = { { id = 1, kind = "alert", name = "Horn", enabled = true } },
    }))
    PersistentDB:SetString("scope_global", token)
    local writes = 0
    local inner = PersistentDB.SetString
    function PersistentDB:SetString(key, value)
        writes = writes + 1
        return inner(self, key, value)
    end

    local loaded = Store.LoadScope("global")

    luaunit.assertEquals(writes, 0)
    luaunit.assertEquals(PersistentDB:GetString("scope_global"), token)
    luaunit.assertEquals(loaded.version, 3)
    luaunit.assertEquals(loaded.entries[1].name, "Horn")
end

function TestDocumentIntegers:testAScopeTreeAbove3StaysOnDiskAndIsNotLoaded()
    local future = Compress.compress(LibNodeGraph.Json.Default.encode({
        version = 4,
        entries = { { id = 1, kind = "alert", name = "Later", enabled = true } },
    }))
    local legacy = LibNodeGraph.Json.Default.encode({
        version = 2,
        entries = { { id = 9, kind = "alert", name = "Old", enabled = true } },
    })
    PersistentDB:SetString("scope_global", future)
    PersistentDB:SetString("global", legacy)

    local loaded, _, problem = Store.LoadScope("global")

    luaunit.assertEquals(problem, "unreadable")
    luaunit.assertEquals(loaded.entries, {})
    luaunit.assertEquals(PersistentDB:GetString("scope_global"), future)
    luaunit.assertEquals(PersistentDB:GetString("global"), legacy)

    local doc = Store.Empty()
    doc.entries = { { id = 3, kind = "alert", name = "Nope", enabled = true } }
    luaunit.assertFalse(Store.SaveScope("global", doc))
    luaunit.assertEquals(PersistentDB:GetString("scope_global"), future)
    luaunit.assertEquals(PersistentDB:GetString("global"), legacy)
end

function TestDocumentIntegers:testAScopeTreeWithNoVersionStaysOnDiskAndIsNotStamped()
    local bare = Compress.compress(LibNodeGraph.Json.Default.encode({
        entries = { { id = 1, kind = "alert", name = "Bare", enabled = true } },
    }))
    local legacy = LibNodeGraph.Json.Default.encode({
        version = 2,
        entries = { { id = 9, kind = "alert", name = "Old", enabled = true } },
    })
    PersistentDB:SetString("scope_global", bare)
    PersistentDB:SetString("global", legacy)

    local loaded, _, problem = Store.LoadScope("global")

    luaunit.assertEquals(problem, "unreadable")
    luaunit.assertEquals(loaded.entries, {})
    local saved = decodeToken(PersistentDB:GetString("scope_global"))
    luaunit.assertNil(saved.version)
    luaunit.assertEquals(saved.entries[1].name, "Bare")
    luaunit.assertEquals(PersistentDB:GetString("scope_global"), bare)
    luaunit.assertEquals(PersistentDB:GetString("global"), legacy)

    luaunit.assertFalse(Store.SaveScope("global", Store.Empty()))
    luaunit.assertEquals(PersistentDB:GetString("scope_global"), bare)
    luaunit.assertEquals(PersistentDB:GetString("global"), legacy)
end

function TestDocumentIntegers:testALibraryIndexBelow2IsSavedAs2AndItsRowsStay()
    local rows = {
        {
            id = 4,
            name = "Horn",
            variables = { { nodeId = 1, pinName = "text" } },
            note = "keep-row",
        },
    }
    local legacy = LibNodeGraph.Json.Default.encode({
        version = 1,
        presets = { { id = 9, name = "Old", graph = { version = 1, nodes = {}, connections = {} }, layout = {}, variables = {} } },
    })
    PersistentDB:SetString("presets", legacy)
    storeToken("scope_presets", {
        version = 1,
        note = "keep-index",
        presets = rows,
    })
    local asked = 0
    Presets.SetLoadFailed(function() asked = asked + 1 end)

    local loaded = Presets.Load()

    local saved = decodeToken(PersistentDB:GetString("scope_presets"))
    luaunit.assertEquals(saved.version, 2)
    luaunit.assertEquals(saved.presets, rows)
    luaunit.assertEquals(saved.note, "keep-index")
    luaunit.assertNil(saved.migrations)
    luaunit.assertEquals(loaded.presets[1].name, "Horn")
    luaunit.assertEquals(loaded.presets[1].variables, { { nodeId = 1, pinName = "text" } })
    luaunit.assertEquals(asked, 0)
    luaunit.assertEquals(PersistentDB:GetString("presets"), legacy)
end

function TestDocumentIntegers:testAnAlertKeyBelow1IsSavedAs1WithoutChangingItsGraphOrLayout()
    local graph = {
        version = 1,
        nodes = {
            {
                id = 4,
                type = "action.screen_flash",
                controls = { dismissOn = "mouse" },
            },
        },
        connections = {},
    }
    local layout = { { id = 4, x = 12, y = 9 } }
    storeToken("scope_global", {
        version = 3,
        entries = { { id = 2, kind = "alert", name = "Horn", enabled = true } },
    })
    storeToken("scope_global_alert_2", {
        version = 0,
        note = "keep-alert",
        graph = graph,
        layout = layout,
    })

    WatchdogMigrations.Bind(self.registry)
    local loaded, unread, _, restored = Store.LoadScope("global")

    local saved = decodeToken(PersistentDB:GetString("scope_global_alert_2"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.graph, graph)
    luaunit.assertEquals(saved.layout, layout)
    luaunit.assertEquals(saved.note, "keep-alert")
    luaunit.assertNil(saved.migrations)
    luaunit.assertNil(saved.graph.migrations)
    luaunit.assertEquals(unread, {})
    luaunit.assertEquals(#restored, 1)
    luaunit.assertEquals(restored[1].name, "Horn")
end

function TestDocumentIntegers:testAPresetPayloadBelow1IsSavedAs1WithoutChangingItsGraphOrLayout()
    local graph = {
        version = 1,
        nodes = {
            {
                id = 4,
                type = "action.screen_flash",
                controls = { dismissOn = "mouse" },
            },
        },
        connections = {},
    }
    local layout = { { id = 4, x = 12, y = 9 } }
    local index = Compress.compress(LibNodeGraph.Json.Default.encode({
        version = 2,
        presets = {
            {
                id = 4,
                name = "Horn",
                variables = { { nodeId = 4, pinName = "text" } },
            },
        },
    }))
    PersistentDB:SetString("scope_presets", index)
    storeToken("scope_presets_4", {
        version = 0,
        note = "keep-payload",
        graph = graph,
        layout = layout,
    })

    local loaded = Presets.Load()

    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), index)
    local saved = decodeToken(PersistentDB:GetString("scope_presets_4"))
    luaunit.assertEquals(saved.version, 1)
    luaunit.assertEquals(saved.graph, graph)
    luaunit.assertEquals(saved.layout, layout)
    luaunit.assertEquals(saved.note, "keep-payload")
    luaunit.assertNil(saved.migrations)
    luaunit.assertNil(saved.graph.migrations)
    luaunit.assertEquals(loaded.presets[1].name, "Horn")
    luaunit.assertEquals(loaded.presets[1].variables, { { nodeId = 4, pinName = "text" } })
    luaunit.assertEquals(type(loaded.presets[1].graph), "table")
end

function TestDocumentIntegers:testALibraryIndexAt2LoadsAndTheIntegerIsNotRewritten()
    local token = Compress.compress(LibNodeGraph.Json.Default.encode({
        version = 2,
        presets = { { id = 4, name = "Horn", variables = {} } },
    }))
    local payload = Compress.compress(LibNodeGraph.Json.Default.encode({
        version = 1,
        graph = { version = 1, nodes = { { id = 1, type = "fixture.trigger" } }, connections = {} },
        layout = { { id = 1, x = 2, y = 3 } },
    }))
    PersistentDB:SetString("scope_presets", token)
    PersistentDB:SetString("scope_presets_4", payload)
    local writes = watchWrites()

    local loaded = Presets.Load()

    luaunit.assertEquals(writes(), 0)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), token)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_4"), payload)
    luaunit.assertEquals(loaded.presets[1].name, "Horn")
    luaunit.assertEquals(loaded.presets[1].graph.nodes[1].type, "fixture.trigger")
    luaunit.assertEquals(loaded.presets[1].layout, { { id = 1, x = 2, y = 3 } })
end

function TestDocumentIntegers:testALibraryIndexAbove2StaysOnDiskAndIsNotLoaded()
    local future = Compress.compress(LibNodeGraph.Json.Default.encode({
        version = 3,
        presets = { { id = 4, name = "Later", variables = {} } },
    }))
    local legacy = LibNodeGraph.Json.Default.encode({
        version = 1,
        presets = { { id = 9, name = "Old", graph = { version = 1, nodes = {}, connections = {} }, layout = {}, variables = {} } },
    })
    PersistentDB:SetString("scope_presets", future)
    PersistentDB:SetString("presets", legacy)

    local loaded = Presets.Load()

    luaunit.assertEquals(loaded.presets, {})
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), future)
    luaunit.assertEquals(PersistentDB:GetString("presets"), legacy)

    local graph = LibNodeGraph.NewGraph(self.registry)
    graph:AddNode("fixture.trigger")
    local added = Presets.Add("New", graph, {})
    luaunit.assertNil(added)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), future)
    luaunit.assertEquals(PersistentDB:GetString("presets"), legacy)
end

function TestDocumentIntegers:testALibraryIndexWithNoVersionStaysOnDiskAndIsNotStamped()
    local bare = Compress.compress(LibNodeGraph.Json.Default.encode({
        presets = { { id = 4, name = "Bare", variables = {} } },
    }))
    local legacy = LibNodeGraph.Json.Default.encode({
        version = 1,
        presets = { { id = 9, name = "Old", graph = { version = 1, nodes = {}, connections = {} }, layout = {}, variables = {} } },
    })
    PersistentDB:SetString("scope_presets", bare)
    PersistentDB:SetString("presets", legacy)

    local loaded = Presets.Load()

    luaunit.assertEquals(loaded.presets, {})
    local saved = decodeToken(PersistentDB:GetString("scope_presets"))
    luaunit.assertNil(saved.version)
    luaunit.assertEquals(saved.presets[1].name, "Bare")
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), bare)
    luaunit.assertEquals(PersistentDB:GetString("presets"), legacy)

    local graph = LibNodeGraph.NewGraph(self.registry)
    graph:AddNode("fixture.trigger")
    local added = Presets.Add("New", graph, {})
    luaunit.assertNil(added)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets"), bare)
    luaunit.assertEquals(PersistentDB:GetString("presets"), legacy)
end

function TestDocumentIntegers:testAnAlertKeyAt1LoadsAndTheIntegerIsNotRewritten()
    local token = Compress.compress(LibNodeGraph.Json.Default.encode({
        version = 1,
        graph = {
            version = 1,
            nodes = {
                { id = 4, type = "action.screen_flash", controls = { dismissOn = "mouse" } },
            },
            connections = {},
        },
        layout = { { id = 4, x = 12, y = 9 } },
    }))
    storeToken("scope_global", {
        version = 3,
        entries = { { id = 2, kind = "alert", name = "Horn", enabled = true } },
    })
    PersistentDB:SetString("scope_global_alert_2", token)
    local writes = watchWrites()

    WatchdogMigrations.Bind(self.registry)
    local _, unread, _, restored = Store.LoadScope("global")

    luaunit.assertEquals(writes(), 0)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_2"), token)
    luaunit.assertEquals(unread, {})
    luaunit.assertEquals(#restored, 1)
end

function TestDocumentIntegers:testAnAlertKeyAbove1StaysUnarmedAndTheLoadDialogNamesIt()
    local future = Compress.compress(LibNodeGraph.Json.Default.encode({
        version = 2,
        graph = { version = 1, nodes = { { id = 4, type = "fixture.trigger" } }, connections = {} },
        layout = { { id = 4, x = 1, y = 1 } },
    }))
    storeToken("scope_global", {
        version = 3,
        entries = { { id = 2, kind = "alert", name = "Horn", enabled = true } },
    })
    PersistentDB:SetString("scope_global_alert_2", future)

    local loaded, unread, _, restored = Store.LoadScope("global")

    luaunit.assertEquals(unread, { "Horn" })
    luaunit.assertEquals(#restored, 0)
    luaunit.assertEquals(loaded.entries[1].name, "Horn")
    luaunit.assertNil(loaded.entries[1].graph)
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_2"), future)
    local parent = { id = "above-alert" }
    local restore = installDialogHost()
    local win = Dialog.unreadAlerts(parent, unread)
    luaunit.assertEquals(win.texts[1], "Could not load Horn.")
    luaunit.assertEquals(win.texts[2], "The saved copy is still there.")
    Dialog.dismissAll(parent)
    restore()

    loaded.entries[1].graph = { version = 1, nodes = {}, connections = {} }
    loaded.entries[1].layout = {}
    luaunit.assertFalse(Store.SaveAlert("global", loaded.entries[1]))
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_2"), future)
end

function TestDocumentIntegers:testAPresetPayloadAbove1StaysListedWithoutItsGraph()
    local future = Compress.compress(LibNodeGraph.Json.Default.encode({
        version = 2,
        graph = { version = 1, nodes = { { id = 1, type = "fixture.trigger" } }, connections = {} },
        layout = {},
    }))
    storeToken("scope_presets", {
        version = 2,
        presets = { { id = 4, name = "Horn", variables = { { nodeId = 1, pinName = "text" } } } },
    })
    PersistentDB:SetString("scope_presets_4", future)

    local loaded = Presets.Load()

    luaunit.assertEquals(loaded.presets[1].name, "Horn")
    luaunit.assertEquals(loaded.presets[1].variables, { { nodeId = 1, pinName = "text" } })
    luaunit.assertNil(loaded.presets[1].graph)
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_4"), future)

    local renamed = Presets.Rename(4, "Beta")
    luaunit.assertEquals(renamed.name, "Beta")
    luaunit.assertEquals(PersistentDB:GetString("scope_presets_4"), future)
end

function TestDocumentIntegers:testAMissingSnapshotIntegerStaysOnDiskAndIsNotStamped()
    local alert = Compress.compress(LibNodeGraph.Json.Default.encode({
        graph = { version = 1, nodes = { { id = 4, type = "fixture.trigger" } }, connections = {} },
        layout = { { id = 4, x = 8, y = 7 } },
    }))
    local payload = Compress.compress(LibNodeGraph.Json.Default.encode({
        graph = { version = 1, nodes = { { id = 1, type = "fixture.trigger" } }, connections = {} },
        layout = { { id = 1, x = 5, y = 6 } },
    }))
    storeToken("scope_global", {
        version = 3,
        entries = { { id = 2, kind = "alert", name = "Horn", enabled = true } },
    })
    PersistentDB:SetString("scope_global_alert_2", alert)
    storeToken("scope_presets", {
        version = 2,
        presets = { { id = 4, name = "Horn", variables = {} } },
    })
    PersistentDB:SetString("scope_presets_4", payload)

    local loaded, unread, _, restored = Store.LoadScope("global")
    local presets = Presets.Load()

    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_2"), alert)
    luaunit.assertNil(decodeToken(alert).version)
    luaunit.assertEquals(unread, { "Horn" })
    luaunit.assertEquals(#restored, 0)
    luaunit.assertNil(loaded.entries[1].graph)
    local parent = { id = "missing-snapshot" }
    local restore = installDialogHost()
    local win = Dialog.unreadAlerts(parent, unread)
    luaunit.assertEquals(win.texts[1], "Could not load Horn.")
    Dialog.dismissAll(parent)
    restore()
    loaded.entries[1].graph = { version = 1, nodes = {}, connections = {} }
    loaded.entries[1].layout = {}
    luaunit.assertFalse(Store.SaveAlert("global", loaded.entries[1]))
    luaunit.assertEquals(PersistentDB:GetString("scope_global_alert_2"), alert)

    luaunit.assertEquals(PersistentDB:GetString("scope_presets_4"), payload)
    luaunit.assertNil(decodeToken(payload).version)
    luaunit.assertEquals(presets.presets[1].name, "Horn")
    luaunit.assertNil(presets.presets[1].graph)
end

function TestDocumentIntegers:testAlertKeysAndPresetPayloadsUseOneSnapshotInteger()
    luaunit.assertEquals(DocIntegers.snapshot, 1)
    luaunit.assertEquals(DocIntegers.scope, 3)
    luaunit.assertEquals(DocIntegers.index, 2)

    local doc = Store.Empty()
    local id = Store.MintId(doc)
    local graph = LibNodeGraph.NewGraph(self.registry)
    graph:AddNode("fixture.trigger")
    Store.InsertEntry(doc, Store.NewAlertEntry(id, "Horn", graph, {}, true))
    luaunit.assertTrue(Store.SaveAlert("global", Store.FindById(doc, id)))
    local alert = decodeToken(PersistentDB:GetString("scope_global_alert_" .. id))
    luaunit.assertEquals(alert.version, 1)

    local preset = Presets.Add("Horn", graph, {})
    luaunit.assertNotNil(preset)
    local payload = decodeToken(PersistentDB:GetString("scope_presets_" .. preset.id))
    luaunit.assertEquals(payload.version, 1)
    luaunit.assertEquals(alert.version, payload.version)
end
