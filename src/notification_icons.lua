-- Shared icon list.
-- AddSprite stretches to the box it is given and does not report the
-- size, so only a non-square frame needs the pixel size.

local Icons = {}

local choices
local byId

local function load()
    if choices ~= nil then
        return
    end
    choices = {
        { value = nil,                                             label = "None" },
        { value = id.Sprite.RS3_ICON_CHECK_MARK_24PX_0,            label = "Tick / checkmark" },
        { value = id.Sprite.RS3_CONTEXTUAL_INPUT_GREEN_CHECK_MARK, label = "Green checkmark" },
        { value = id.Sprite.ICON_STAR_FILL,                        label = "Star (filled)" },
        { value = id.Sprite.COINS,                                 label = "Coins",                w = 72, h = 68 },
        { value = id.Sprite.EXCLAMATION_MARK,                      label = "Exclamation / alert",  w = 10, h = 32 },
        { value = id.Sprite.ICON_RIBBON_QUESTS_INACTIVE,           label = "Quest (ribbon)" },
        { value = id.Sprite.RS3_ICON_BOSS_COLLECTION_LOG_0,        label = "Collection log" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_AGILITY,        label = "Skill (Agility)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_ARCHAEOLOGY,    label = "Skill (Archeology)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_ATTACK,         label = "Skill (Attack)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_CONSTITUTION,   label = "Skill (Constitution)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_CONSTRUCTION,   label = "Skill (Construction)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_COOKING,        label = "Skill (Cooking)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_CRAFTING,       label = "Skill (Crafting)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_DEFENCE,        label = "Skill (Defence)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_DIVINATION,     label = "Skill (Divination)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_DUNGEONEERING,  label = "Skill (Dungeoneering)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_FARMING,        label = "Skill (Farming)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_FIREMAKING,     label = "Skill (Firemaking)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_FISHING,        label = "Skill (Fishing)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_FLETCHING,      label = "Skill (Fletching)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_HERBLORE,       label = "Skill (Herblore)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_HUNTER,         label = "Skill (Hunter)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_INVENTION,      label = "Skill (Invention)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_MAGIC,          label = "Skill (Magic)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_MINING,         label = "Skill (Mining)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_NECROMANCY,     label = "Skill (Necromancy)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_PRAYER,         label = "Skill (Prayer)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_RANGED,         label = "Skill (Ranged)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_RUNECRAFTING,   label = "Skill (Runecrafting)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_SLAYER,         label = "Skill (Slayer)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_SMITHING,       label = "Skill (Smithing)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_STRENGTH,       label = "Skill (Strength)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_SUMMONING,      label = "Skill (Summoning)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_THIEVING,       label = "Skill (Thieving)" },
        { value = id.Sprite.BP3_MISSION_ICON_SKILL_WOODCUTTING,    label = "Skill (Woodcutting)" },
        { value = id.Sprite.RS3_ICON_TAB_SKILLS,                   label = "Total level" },
        { value = id.Sprite.RS3_ICON_TIMER_23PX,                   label = "Hourglass" },
        { value = id.Sprite.RS3_ICON_LEAGUES_TASK_LEVEL_1_ACTIVE,  label = "Easy Task" },
        { value = id.Sprite.RS3_ICON_LEAGUES_TASK_LEVEL_2_ACTIVE,  label = "Medium Task" },
        { value = id.Sprite.RS3_ICON_LEAGUES_TASK_LEVEL_3_ACTIVE,  label = "Hard Task" },
        { value = id.Sprite.RS3_ICON_LEAGUES_TASK_LEVEL_4_ACTIVE,  label = "Elite Task" },
        { value = id.Sprite.RS3_ICON_LEAGUES_TASK_LEVEL_5_ACTIVE,  label = "Master Task" },
        { value = id.Sprite.RS3_ICON_SKILL_HITPOINTS_24PX,         label = "Hitpoints" },
    }
    byId = {}
    for _, spec in ipairs(choices) do
        if spec.value ~= nil and spec.w ~= nil and spec.h ~= nil then
            byId[spec.value] = spec
        end
    end
end

function Icons.Choices()
    load()
    return choices
end

local function round(n)
    return math.floor(n + 0.5)
end

--- An id with no recorded size fills the box.
---@param spriteId integer|nil
---@param x number
---@param y number
---@param boxW number
---@param boxH number
---@return number x
---@return number y
---@return number w
---@return number h
function Icons.Fit(spriteId, x, y, boxW, boxH)
    load()
    local spec = spriteId ~= nil and byId[spriteId] or nil
    if spec == nil then
        return x, y, boxW, boxH
    end
    local scale = math.min(boxW / spec.w, boxH / spec.h)
    local w = round(spec.w * scale)
    local h = round(spec.h * scale)
    return x + round((boxW - w) / 2), y + round((boxH - h) / 2), w, h
end

return Icons
