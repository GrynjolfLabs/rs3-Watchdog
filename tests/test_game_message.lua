-- Game Message trigger (`trigger.game_message`, #56) against a real LibNodeGraph driven
-- through the fake event source + runtime dispatcher - never a hand-built ctx
-- (see CONTEXT.md *Testing node types*). RestrictedAreas is installed as not restricted;
-- they do not fire while restricted, and that case lives in test_restricted.

local luaunit = require("luaunit")
local Registry = require("registry")
local Graph = require("graph")
local Runtime = require("src/runtime")
local newFakeEventSource = require("fake_event_source")
local GameMessage = require("src/nodes/triggers/game_message")

local function sub(needle) return { needle = needle, mode = "substring" } end
local function pat(needle) return { needle = needle, mode = "pattern" } end

TestGameMessage = {}

function TestGameMessage:setUp()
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

    GameMessage.Register(self.registry, self.runtime)

    self.log = {}
    self.registry:RegisterNodeType("fixture.mark", {
        category = "action",
        pins = { { name = "in", kind = "exec", direction = "in", terminates = true } },
        run = function() table.insert(self.log, #self.log + 1) end,
    })
end

function TestGameMessage:tearDown()
    _G.RestrictedAreas = self.savedRestrictedAreas
end

function TestGameMessage:addWired(controls)
    local id = self.graph:AddNode("trigger.game_message", controls)
    local markId = self.graph:AddNode("fixture.mark")
    self.graph:Connect(id, "out", markId, "in")
    return id
end

function TestGameMessage:push(message, chatType)
    self.source:Push("ChatMessage", { chatMessage = message, chatType = chatType })
end

-- --- Chat Type Group filtering ----------------------------------------------------------

function TestGameMessage:testGroupFiltersToItsOwnIds()
    self:addWired({ type = "npc" })
    self:push("You have a new task.", 116) -- NPC Dialogue
    luaunit.assertEquals(#self.log, 1)
end

function TestGameMessage:testGroupRejectsIdsOutsideIt()
    self:addWired({ type = "npc" })
    self:push("Welcome to RuneScape.", 0) -- Game, not NPC Dialogue
    luaunit.assertEquals(#self.log, 0)
end

function TestGameMessage:testAnyFiresOnNonPlayerLines()
    self:addWired({ type = "any" })
    self:push("Welcome to RuneScape.", 0)    -- Game
    self:push("A bar of iron.", 29)          -- Examine, no Game Message group
    self:push("News from the world.", 115)   -- Broadcast
    self:push("You have a new task.", 116)   -- NPC Dialogue
    luaunit.assertEquals(#self.log, 4)
end

function TestGameMessage:testAnyDoesNotLeakOtherTriggersTypes()
    -- 2 is a Player Chat (Public) id - Game Message's Any must not fire on it.
    self:addWired({ type = "any" })
    self:push("hi there", 2)
    luaunit.assertEquals(#self.log, 0)
end

function TestGameMessage:testDefaultTypeIsAny()
    -- No `type` control set at all counts as Any.
    self:addWired({})
    self:push("Welcome to RuneScape.", 0)
    luaunit.assertEquals(#self.log, 1)
end

function TestGameMessage:testMissingTypeFiresOnANonPlayerLine()
    self:addWired({})
    self:push("A bar of iron.", 29) -- Examine, no Game Message group
    luaunit.assertEquals(#self.log, 1)
end

function TestGameMessage:testUnrecognizedTypeFiresOnANonPlayerLine()
    self:addWired({ type = "bogus" })
    self:push("A bar of iron.", 29)
    luaunit.assertEquals(#self.log, 1)
end

-- --- Matcher: substring vs pattern, empty needle -----------------------------------------

function TestGameMessage:testSubstringIsCaseInsensitive()
    local id = self:addWired({ type = "any", contains = sub("zulrah") })
    self:push("You defeated Zulrah!", 0)
    luaunit.assertEquals(#self.log, 1)
    luaunit.assertEquals(self.graph:GetLastValue(id, "message"), "You defeated Zulrah!")
end

function TestGameMessage:testPatternIsCaseSensitiveWithMagic()
    self:addWired({ type = "any", contains = pat("%d+ gp") })
    self:push("You earn 250 gp.", 0)
    luaunit.assertEquals(#self.log, 1)

    self.log = {}
    self:addWired({ type = "any", contains = pat("Zulrah") })
    self:push("you defeated zulrah", 0) -- wrong case, pattern is case-sensitive
    luaunit.assertEquals(#self.log, 0)
end

function TestGameMessage:testEmptyNeedleMatchesEveryLine()
    self:addWired({ type = "any", contains = sub("") })
    self:push("literally anything", 0)
    luaunit.assertEquals(#self.log, 1)
end

function TestGameMessage:testNonMatchingNeedleDoesNotFire()
    self:addWired({ type = "any", contains = sub("vorago") })
    self:push("You defeated Zulrah!", 0)
    luaunit.assertEquals(#self.log, 0)
end

-- --- Tag stripping -----------------------------------------------------------------------

function TestGameMessage:testTagsStrippedForMatching()
    -- A mid-line <col=…> tag must not break an otherwise-obvious substring match.
    self:addWired({ type = "any", contains = sub("Zulrah defeated") })
    self:push("<col=ff0000>Zulrah</col> defeated", 0)
    luaunit.assertEquals(#self.log, 1)
end

function TestGameMessage:testMessageOutputIsStripped()
    local id = self:addWired({ type = "any", contains = sub("") })
    self:push("<col=00ff00>Hello</col> world", 0)
    luaunit.assertEquals(self.graph:GetLastValue(id, "message"), "Hello world")
end

-- --- Dispatcher wiring -------------------------------------------------------------------

function TestGameMessage:testPaletteDescription()
    local nt = self.registry:GetNodeType("trigger.game_message")
    luaunit.assertEquals(nt.description, "Fires on any non-player chat message.")
end

function TestGameMessage:testNNodesCostExactlyOneSubscription()
    self.graph:AddNode("trigger.game_message", { contains = sub("a") })
    self.graph:AddNode("trigger.game_message", { contains = sub("b") })
    self:push("a and b", 0)
    luaunit.assertEquals(self.source:SubscribeCount("ChatMessage"), 1)
end

return TestGameMessage
