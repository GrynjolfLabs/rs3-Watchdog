-- Client startup path for queued disk migration (#202, #203).
-- main.lua enables the write budget, lists keys, and enqueues the copies.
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
    function db:IterateEntries(callback)
        local keys = {}
        for key in pairs(self.data) do
            keys[#keys + 1] = key
        end
        table.sort(keys)
        for _, key in ipairs(keys) do
            callback(key)
        end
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
    local message, done, total = Watchdog.manager:ProgressNotice()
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

local function legacyNamed(name)
    return LibNodeGraph.Json.Default.encode({
        version = 2,
        entries = { {
            id = 1,
            kind = "alert",
            name = name,
            enabled = true,
            graph = { version = 1, nodes = {}, connections = {} },
            layout = {},
        } },
    })
end

local function legacyLibrary()
    return LibNodeGraph.Json.Default.encode({
        version = 1,
        presets = { {
            id = 4,
            name = "Horn",
            graph = { version = 1, nodes = {}, connections = {} },
            layout = {},
            variables = {},
        } },
    })
end

function TestQueuedStartup:reload(opts)
    opts = opts or {}
    if Watchdog and Watchdog.Stop then Watchdog.Stop() end
    Store.ResetWriteQueue()
    Store.CancelAlertLoads()
    self.events = newFakeEventSource()
    Event = self.events.source
    PersistentDB = newFakePersistentDB(opts.global)
    if opts.presets ~= nil then PersistentDB.data.presets = opts.presets end
    if opts.player ~= nil then PersistentDB.data[opts.playerKey or "player_42"] = opts.player end
    if opts.otherKey ~= nil then PersistentDB.data[opts.otherKey] = opts.other end
    if opts.listFails then
        function PersistentDB:IterateEntries() error("list failed") end
    end
    if opts.trackingId ~= nil then
        Player = {
            IsAvailable = function() return true end,
            GetTrackingID = function() return opts.trackingId end,
            GetEntity = function()
                return { isValid = true, displayName = "Ada" }
            end,
        }
    else
        Player = { IsAvailable = function() return false end }
    end
    dofile(mainPath)
end

function TestQueuedStartup:pumpUntilIdle(limit)
    local ticks = 0
    while Store.DiskMigrationBusy() and ticks < (limit or 32) do
        ticks = ticks + 1
        self:tick(ticks)
        luaunit.assertEquals(#Watchdog.editor.runtime.alerts, 0)
    end
    return ticks
end

-- Startup lists keys and enqueues global, presets, then the character.
-- The plugin script writes none of those split keys.
function TestQueuedStartup:testStartupEnqueuesPresetsAndCharactersWithoutWritingKeys()
    local presets = legacyLibrary()
    local hero = legacyNamed("Hero")
    self:reload({
        global = self.legacy,
        presets = presets,
        player = hero,
        trackingId = 42,
    })

    luaunit.assertNil(PersistentDB:GetString("scope_global"))
    luaunit.assertNil(PersistentDB:GetString("scope_presets"))
    luaunit.assertNil(PersistentDB:GetString("scope_presets_4"))
    luaunit.assertNil(PersistentDB:GetString("scope_player_42"))
    luaunit.assertEquals(PersistentDB:GetString("presets"), presets)
    luaunit.assertTrue(Store.DiskMigrationBusy())
    local _, total = Store.DiskMigrationProgress()
    luaunit.assertEquals(total, 3)
    luaunit.assertEquals(#Watchdog.editor.runtime.alerts, 0)
end

-- After the batch, global and the current character restore as they do today.
-- Character alerts stay unrestored while the batch is open.
function TestQueuedStartup:testAfterTheBatchGlobalAndTheCurrentCharacterLoad()
    self:reload({
        global = self.legacy,
        presets = legacyLibrary(),
        player = legacyNamed("Hero"),
        trackingId = 42,
    })

    local ticks = self:pumpUntilIdle(32)
    luaunit.assertFalse(Store.DiskMigrationBusy())
    luaunit.assertNotNil(PersistentDB:GetString("scope_global"))
    luaunit.assertNotNil(PersistentDB:GetString("scope_presets"))
    luaunit.assertNotNil(PersistentDB:GetString("scope_player_42"))
    luaunit.assertEquals(#Watchdog.editor.runtime.alerts, 0)

    ticks = ticks + 1
    self:tick(ticks)
    ticks = ticks + 1
    self:tick(ticks)

    local names = {}
    for _, alert in ipairs(Watchdog.editor.runtime.alerts) do
        names[alert.name] = alert.bucketKey
    end
    luaunit.assertEquals(names.Horn, "global")
    luaunit.assertEquals(names.Hero, "player_42")
end

-- If listing keys failed, the bucket loader enqueues this character once
-- the tracking id is known. The copy still waits for later ticks.
function TestQueuedStartup:testAFailedListLetsTheBucketLoaderEnqueueTheCharacter()
    self:reload({
        global = self.legacy,
        presets = legacyLibrary(),
        player = legacyNamed("Hero"),
        trackingId = 42,
        listFails = true,
    })

    luaunit.assertNil(PersistentDB:GetString("scope_player_42"))
    local _, total = Store.DiskMigrationProgress()
    luaunit.assertEquals(total, 2)

    local ticks = 0
    self:tick(1)
    ticks = 1
    luaunit.assertNil(PersistentDB:GetString("scope_player_42"))
    luaunit.assertTrue(Store.DiskMigrationBusy())

    ticks = ticks + self:pumpUntilIdle(32)
    luaunit.assertNotNil(PersistentDB:GetString("scope_global"))
    luaunit.assertNotNil(PersistentDB:GetString("scope_presets"))
    luaunit.assertNotNil(PersistentDB:GetString("scope_player_42"))
end

-- A failed copy of a character who is not loaded stays a log line. The
-- current character still loads after the batch.
function TestQueuedStartup:testAFailedOtherCharacterCopyIsALogLineUntilThatBucketLoads()
    local essay = LibNodeGraph.Json.Default.encode({
        version = 2,
        entries = { {
            id = 1,
            kind = "alert",
            name = "Essay",
            enabled = true,
            graph = {
                version = 1,
                nodes = { {
                    id = 1,
                    type = "trigger.game_message",
                    controls = {},
                } },
                connections = {},
            },
            layout = {},
        } },
    })
    -- Size refusal needs an incompressible graph. Use a Store-sized payload
    -- by writing a token the copy cannot store: hook SetString for that key.
    local lines = {}
    log = function(message) lines[#lines + 1] = tostring(message) end
    self:reload({
        global = self.legacy,
        player = legacyNamed("Hero"),
        trackingId = 42,
        otherKey = "player_7",
        other = essay,
    })
    local inner = PersistentDB.SetString
    function PersistentDB:SetString(key, value)
        if key == "scope_player_7_alert_1" or key == "scope_player_7" then
            return false
        end
        return inner(self, key, value)
    end

    self:pumpUntilIdle(32)
    local joined = table.concat(lines, "\n")
    luaunit.assertStrContains(joined, "could not migrate")
    luaunit.assertStrContains(joined, "player_7")
    luaunit.assertNil(PersistentDB:GetString("scope_player_7"))
    luaunit.assertNotNil(PersistentDB:GetString("scope_player_42"))

    local ticks = 40
    self:tick(ticks)
    self:tick(ticks + 1)
    local names = {}
    for _, alert in ipairs(Watchdog.editor.runtime.alerts) do
        names[alert.name] = true
    end
    luaunit.assertTrue(names.Horn)
    luaunit.assertTrue(names.Hero)
    luaunit.assertNil(names.Essay)

    -- The next launch as that character retries the copy. A second failure
    -- still uses the legacy document, and those alerts do not fire.
    local essayLegacy = PersistentDB:GetString("player_7")
    local kept = PersistentDB
    if Watchdog and Watchdog.Stop then Watchdog.Stop() end
    Store.ResetWriteQueue()
    Store.CancelAlertLoads()
    self.events = newFakeEventSource()
    Event = self.events.source
    PersistentDB = kept
    function PersistentDB:SetString(key, value)
        if key == "scope_player_7_alert_1" or key == "scope_player_7" then
            return false
        end
        return inner(self, key, value)
    end
    Player = {
        IsAvailable = function() return true end,
        GetTrackingID = function() return 7 end,
        GetEntity = function()
            return { isValid = true, displayName = "Alt" }
        end,
    }
    dofile(mainPath)
    self:pumpUntilIdle(32)
    self:tick(40)
    self:tick(41)
    luaunit.assertEquals(PersistentDB:GetString("player_7"), essayLegacy)
    luaunit.assertNil(PersistentDB:GetString("scope_player_7"))
    names = {}
    for _, alert in ipairs(Watchdog.editor.runtime.alerts) do
        names[alert.name] = alert.bucketKey
    end
    luaunit.assertNil(names.Essay)
end

-- Invalid JSON is unreadable, not a failed copy. The new key stays absent
-- and startup does not treat it as a decode timeout.
function TestQueuedStartup:testInvalidJsonOnALegacyScopeDoesNotCreateTheNewKey()
    local legacy = "{not-a-document"
    local lines = {}
    log = function(message) lines[#lines + 1] = tostring(message) end
    self:reload({ global = legacy })
    self:pumpUntilIdle(8)
    log = nil

    luaunit.assertNil(PersistentDB:GetString("scope_global"))
    luaunit.assertEquals(PersistentDB:GetString("global"), legacy)
    luaunit.assertEquals(Store.TakeDiskMigrationFailures(), {})
    local joined = table.concat(lines, "\n")
    luaunit.assertNil(joined:find("could not migrate", 1, true))
end
