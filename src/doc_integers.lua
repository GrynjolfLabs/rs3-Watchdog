-- Integers stored on Watchdog documents. They are not node versions.
-- Alert keys and Preset payloads share snapshot, so those two files
-- cannot be stamped to different numbers.

local DocIntegers = {
    scope = 3,
    index = 2,
    snapshot = 1,
}

-- A missing value is not zero. Only a number is below, current, or above.
---@param value any
---@param current integer
---@return "current"|"below"|"above"|"missing"
function DocIntegers.classify(value, current)
    if type(value) ~= "number" then return "missing" end
    if value == current then return "current" end
    if value < current then return "below" end
    return "above"
end

return DocIntegers
