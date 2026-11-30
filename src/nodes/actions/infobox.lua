local InfoBox = require("src/ui/infobox")
local NotificationIcons = require("src/notification_icons")

local Node = {}

function Node.IconChoices()
    return NotificationIcons.Choices()
end

---@param registry LibNodeGraph.Registry
---@param runtime Watchdog.Runtime
function Node.Register(registry, runtime)
    pcall(function()
        local Controls = require("src/ui/controls")
        Controls.Register("infobox.icon", { widget = "enum", choices = Node.IconChoices() })
    end)

    registry:RegisterNodeType("action.infobox", {
        category = "action",
        displayName = "InfoBox",
        pins = {
            { name = "update", kind = "exec", direction = "in" },
            { name = "dismiss", kind = "exec", direction = "in" },
            { name = "value", kind = "data", direction = "in", dataType = "any" },
            { name = "color", kind = "data", direction = "in", dataType = "color", default = nil },
            { name = "icon", kind = "data", direction = "in", dataType = "infobox.icon", default = nil },
            { name = "title", kind = "data", direction = "in", dataType = "string", default = "" },
            { name = "dismissWhenEmpty", kind = "data", direction = "in", dataType = "bool", default = false },
        },
        run = function(ctx)
            local area = runtime ~= nil and runtime.infobox or nil
            if area == nil then
                return
            end
            -- Shared strip is process-wide; node ids are graph-local, so key by instance state.
            local owner = ctx.state

            if ctx.exec == "dismiss" then
                area:Remove(owner)
                return
            end

            local value = ctx:In("value")
            if ctx:In("dismissWhenEmpty") and InfoBox.IsEmpty(value) then
                area:Remove(owner)
                return
            end
            area:Set(owner, {
                text = InfoBox.ResolveText(value),
                color = ctx:In("color"),
                icon = ctx:In("icon"),
                title = ctx:In("title"),
            })
        end,
    })
end

return Node
