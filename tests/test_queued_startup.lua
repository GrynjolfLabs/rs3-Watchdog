-- Client startup path for queued global disk migration (#202).
-- main.lua enables the write budget, lists keys, and enqueues the copy.
-- Split keys stay absent until later logic ticks.

local luaunit = require("luaunit")
local newFakeEventSource = require("fake_event_source")
local Store = require("src/store")

local globals = { "LibNodeGraph", "LibNodeGraphStd", "Event", "Plugin", "PluginPermissions",
    "prettyui", "id", "config", "PersistentDB", "Player", "Mouse", "LibPluginMenu",
    "shortestpath", "Watchdog", "PluginShutdown", "log", "print", "ui", "Vector4" }
local mainPath = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") .. "../main.lua"

TestQueuedStartup = {}

local function newFakePersistentDB(legacy)
    local db = { data = {} }
    if legacy ~= nil then db.data.global = legacy end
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

local function legacyGlobal()
    return LibNodeGraph.Json.Default.encode({
        version = 2,
        entries = { {
            id = 1,
            kind = "alert",
            name = "Horn",
            enabled = true,
            graph = { version = 1, nodes = {}, connections = {} },
            layout = {},
        } },
    })
end

function TestQueuedStartup:setUp()
    self.saved = {}
    for _, name in ipairs(globals) do self.saved[name] = _G[name] end
    local serialize = require("serialize")
    LibNodeGraph = {
        NewRegistry = require("registry").new,
        NewGraph = require("graph").new,
        Serialize = serialize.Serialize,
        Deserialize = serialize.Deserialize,
        Json = require("json"),
        UNKNOWN_TYPE = require("registry").UNKNOWN_TYPE,
    }
    LibNodeGraphStd = { Register = function(registry)
        for _, name in ipairs({ "flow", "boolean", "compare", "mathops", "convert", "stateful" }) do
            require(name).Register(registry)
        end
    end }
    self.events = newFakeEventSource()
    Event = self.events.source
    Plugin = { HasPermission = function() return false end }
    PluginPermissions = { httpAccess = 1, trackingAccess = 2, chatAccess = 3 }
    prettyui = nil
    id = {
        Sprite = require("sprite_ids").copy(),
        Component = {},
        Sound = { TOWN_CRIER_BELL_RING_1 = 2608 },
    }
    config = { Inv = { INV = { id = 93 }, BANK = { id = 95 } } }
    Mouse, LibPluginMenu, shortestpath = nil, nil, nil
    Player = { IsAvailable = function() return false end }
    log, print = function() end, function() end
    ui = { Interfaces = { GetComponent = function() return nil end } }
    Vector4 = { new = function(r, g, b, a) return { r, g, b, a } end }
    self.legacy = legacyGlobal()
    PersistentDB = newFakePersistentDB(self.legacy)
    dofile(mainPath)
end

function TestQueuedStartup:tearDown()
    require("src/watchdog_migrations").Bind(nil)
    if Watchdog and Watchdog.Stop then Watchdog.Stop() end
    Store.ResetWriteQueue()
    Store.CancelAlertLoads()
    for _, name in ipairs(globals) do _G[name] = self.saved[name] end
end

function TestQueuedStartup:tick(n)
    self.events:Push("Logic", { logicTick = n or 1 })
end

function TestQueuedStartup:testStartupEnqueuesGlobalCopyWithoutWritingSplitKeys()
    luaunit.assertEquals(PersistentDB:GetString("global"), self.legacy)
    luaunit.assertNil(PersistentDB:GetString("scope_global"))
    luaunit.assertNil(PersistentDB:GetString("scope_global_alert_1"))
    luaunit.assertTrue(Store.DiskMigrationBusy())
    luaunit.assertTrue(Watchdog.manager:ActionsBlocked())
    local message, done, total = Watchdog.manager:DiskMigrationNotice()
    luaunit.assertStrContains(message, "moved")
    luaunit.assertEquals({ done, total }, { 0, 1 })
    luaunit.assertEquals(#Watchdog.editor.runtime.alerts, 0)
end

function TestQueuedStartup:testLogicTicksFinishTheCopyThenRestoreGraphs()
    local ticks = 0
    while Store.DiskMigrationBusy() and ticks < 8 do
        ticks = ticks + 1
        self:tick(ticks)
        luaunit.assertEquals(#Watchdog.editor.runtime.alerts, 0)
    end
    luaunit.assertFalse(Store.DiskMigrationBusy())
    luaunit.assertNotNil(PersistentDB:GetString("scope_global"))
    luaunit.assertNotNil(PersistentDB:GetString("scope_global_alert_1"))
    luaunit.assertEquals(PersistentDB:GetString("global"), self.legacy)
    luaunit.assertFalse(Watchdog.manager:ActionsBlocked())

    ticks = ticks + 1
    self:tick(ticks)
    luaunit.assertEquals(#Watchdog.editor.runtime.alerts, 1)
    luaunit.assertEquals(Watchdog.editor.runtime.alerts[1].name, "Horn")
end
