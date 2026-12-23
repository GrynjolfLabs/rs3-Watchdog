-- After disk migration is idle, a queued bulk delete blocks the manager and
-- the progress strip counts write-queue steps until the queue is idle.

local luaunit = require("luaunit")
local newFakeEventSource = require("fake_event_source")
local Store = require("src/store")

local globals = { "LibNodeGraph", "LibNodeGraphStd", "Event", "Plugin", "PluginPermissions",
    "prettyui", "id", "config", "PersistentDB", "Player", "Mouse", "LibPluginMenu",
    "shortestpath", "Watchdog", "PluginShutdown", "log", "print", "ui", "Vector4" }
local mainPath = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") .. "../main.lua"

TestBulkManagerProgress = {}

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

local function alertEntry(id, name)
    return {
        id = id,
        kind = "alert",
        name = name,
        enabled = true,
        graph = { version = 1, nodes = {}, connections = {} },
        layout = {},
    }
end

local function seedSplitGlobal(entries)
    local doc = Store.Empty()
    doc.entries = entries
    for _, entry in ipairs(entries) do
        luaunit.assertTrue(Store.SaveAlert("global", entry))
    end
    luaunit.assertTrue(Store.SaveScope("global", doc))
end

function TestBulkManagerProgress:setUp()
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
    PersistentDB = newFakePersistentDB()
    seedSplitGlobal({
        alertEntry(1, "Horn"),
        alertEntry(2, "Bell"),
        alertEntry(3, "Gong"),
    })
    dofile(mainPath)
end

function TestBulkManagerProgress:tearDown()
    require("src/watchdog_migrations").Bind(nil)
    if Watchdog and Watchdog.Stop then Watchdog.Stop() end
    Store.ResetWriteQueue()
    Store.CancelAlertLoads()
    for _, name in ipairs(globals) do _G[name] = self.saved[name] end
end

function TestBulkManagerProgress:tick(n)
    self.events:Push("Logic", { logicTick = n or 1 })
end

function TestBulkManagerProgress:restoreAlerts()
    local ticks = 0
    while #Watchdog.editor.runtime.alerts < 3 and ticks < 8 do
        ticks = ticks + 1
        self:tick(ticks)
    end
    luaunit.assertEquals(#Watchdog.editor.runtime.alerts, 3)
    luaunit.assertFalse(Store.DiskMigrationBusy())
    luaunit.assertFalse(Watchdog.manager:ActionsBlocked())
    return ticks
end

function TestBulkManagerProgress:testQueuedBulkDeleteBlocksTheManagerAndCountsWriteSteps()
    local ticks = self:restoreAlerts()
    Watchdog.manager:SetVisible(true)
    luaunit.assertTrue(Watchdog.manager:IsVisible())

    Watchdog.manager:BulkDelete({ 1, 2, 3 })

    luaunit.assertTrue(Watchdog.manager:ActionsBlocked())
    local message, done, total = Watchdog.manager:DiskMigrationNotice()
    luaunit.assertStrContains(message, "moved")
    luaunit.assertEquals({ done, total }, { 0, 4 })

    ticks = ticks + 1
    self:tick(ticks)
    luaunit.assertTrue(Watchdog.manager:ActionsBlocked())
    message, done, total = Watchdog.manager:DiskMigrationNotice()
    luaunit.assertEquals({ done, total }, { 2, 4 })

    local pumps = 0
    while Watchdog.manager:ActionsBlocked() and pumps < 8 do
        ticks = ticks + 1
        pumps = pumps + 1
        self:tick(ticks)
    end

    luaunit.assertFalse(Watchdog.manager:ActionsBlocked())
    luaunit.assertNil(Watchdog.manager:DiskMigrationNotice())
    luaunit.assertNil(PersistentDB:GetString("scope_global_alert_1"))
    luaunit.assertNil(PersistentDB:GetString("scope_global_alert_2"))
    luaunit.assertNil(PersistentDB:GetString("scope_global_alert_3"))
    luaunit.assertEquals(#Store.LoadScope("global").entries, 0)
end
