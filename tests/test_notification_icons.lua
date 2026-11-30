-- Toast, Popup, and InfoBox share one icon list, and a non-square bitmap
-- is fitted inside the square slot instead of stretched across it.

local luaunit = require("luaunit")
local Icons = require("src/notification_icons")
local Popup = require("src/nodes/actions/popup")
local InfoBoxNode = require("src/nodes/actions/infobox")

local function choice(label)
    for _, entry in ipairs(Icons.Choices()) do
        if entry.label == label then
            return entry
        end
    end
    return nil
end

TestNotificationIcons = {}

function TestNotificationIcons:testTheThreeDropdownsAreOneList()
    local choices = Icons.Choices()
    luaunit.assertEquals(Popup.IconChoices(), choices)
    luaunit.assertEquals(InfoBoxNode.IconChoices(), choices)
    luaunit.assertEquals(choices[1].label, "None")
    luaunit.assertNil(choices[1].value)
    luaunit.assertNotNil(choice("Skill (Necromancy)"))
    luaunit.assertNotNil(choice("Master Task"))
    luaunit.assertNotNil(choice("Hitpoints"))
    luaunit.assertNotNil(choice("Green checkmark"))
end

function TestNotificationIcons:testExclamationKeepsItsTallBitmap()
    local mark = choice("Exclamation / alert")
    -- 937 is id.Sprite.EXCLAMATION_MARK. A later test file replaces the id global,
    -- so this checks the id captured when the list was built.
    luaunit.assertEquals(mark.value, 937)
    luaunit.assertEquals(mark.w, 10)
    luaunit.assertEquals(mark.h, 32)

    local x, y, w, h = Icons.Fit(mark.value, 100, 200, 32, 32)
    luaunit.assertEquals(x, 111)
    luaunit.assertEquals(y, 200)
    luaunit.assertEquals(w, 10)
    luaunit.assertEquals(h, 32)
end

function TestNotificationIcons:testSquareBitmapFillsTheSlot()
    local tick = choice("Tick / checkmark")
    local x, y, w, h = Icons.Fit(tick.value, 4, 8, 28, 28)
    luaunit.assertEquals({ x, y, w, h }, { 4, 8, 28, 28 })
end

function TestNotificationIcons:testUnknownSpriteFillsTheSlot()
    local x, y, w, h = Icons.Fit(4, 1, 2, 40, 40)
    luaunit.assertEquals({ x, y, w, h }, { 1, 2, 40, 40 })
end
