-- Rewrites a serialized graph before Graph:AddNode runs. AddNode drops a
-- control whose pin is gone, so a fixed kind has to be read here.

local RewriteEntitySpawn = {}

-- Stored kind values. Anything else, including Any and a missing kind, stays.
local TYPE_FOR_KIND = {
    npc = "trigger.npc_spawn",
    player = "trigger.player_spawn",
    object = "trigger.ground_item",
}

local SHARED_PINS = {
    nameMatch = true,
    Spawned = true,
    Despawned = true,
    name = true,
    coordGrid = true,
    entity = true,
}

local GROUND_PINS = {
    nameMatch = true,
    mineOnly = true,
    Spawned = true,
    Despawned = true,
    name = true,
    coordGrid = true,
    count = true,
    owned = true,
    entity = true,
}

local KEPT_PINS = {
    ["trigger.npc_spawn"] = SHARED_PINS,
    ["trigger.player_spawn"] = SHARED_PINS,
    ["trigger.ground_item"] = GROUND_PINS,
}

---@param connections LibNodeGraph.SerializedConnection[]|nil
---@param nodeId integer
---@return boolean
local function kindIsWired(connections, nodeId)
    for _, conn in ipairs(connections or {}) do
        if type(conn) == "table" and conn.toNode == nodeId and conn.toPin == "kind" then
            return true
        end
    end
    return false
end

---@param node LibNodeGraph.SerializedNode
---@param kept table<string, boolean>
local function stripControls(node, kept)
    if type(node.controls) ~= "table" then
        return
    end
    for key in pairs(node.controls) do
        if kept[key] ~= true then
            node.controls[key] = nil
        end
    end
end

---@param graph LibNodeGraph.SerializedGraph
---@param rewritten table<integer, table<string, boolean>>
local function stripConnections(graph, rewritten)
    if type(graph.connections) ~= "table" then
        return
    end
    local keptConns = {}
    for _, conn in ipairs(graph.connections) do
        local drop = false
        if type(conn) == "table" then
            local fromKept = rewritten[conn.fromNode]
            if fromKept ~= nil and fromKept[conn.fromPin] ~= true then
                drop = true
            end
            local toKept = rewritten[conn.toNode]
            if toKept ~= nil and toKept[conn.toPin] ~= true then
                drop = true
            end
        end
        if not drop then
            keptConns[#keptConns + 1] = conn
        end
    end
    graph.connections = keptConns
end

---@param variables Watchdog.PresetVariable[]|nil
---@param rewritten table<integer, table<string, boolean>>
local function stripMarks(variables, rewritten)
    if type(variables) ~= "table" then
        return
    end
    local i = 1
    while i <= #variables do
        local mark = variables[i]
        local kept = type(mark) == "table" and rewritten[mark.nodeId] or nil
        if kept ~= nil and kept[mark.pinName] ~= true then
            table.remove(variables, i)
        else
            i = i + 1
        end
    end
end

---@param graph LibNodeGraph.SerializedGraph|nil
---@param variables Watchdog.PresetVariable[]|nil
function RewriteEntitySpawn.Apply(graph, variables)
    if type(graph) ~= "table" or type(graph.nodes) ~= "table" then
        return
    end
    local rewritten = {}
    for _, node in ipairs(graph.nodes) do
        if type(node) == "table"
            and node.type == "trigger.entity_spawn"
            and type(node.controls) == "table"
        then
            local dest = nil
            -- A wired kind can change at run time, so the stored value is left.
            if not kindIsWired(graph.connections, node.id) then
                dest = TYPE_FOR_KIND[node.controls.kind]
            end
            if dest ~= nil then
                local kept = KEPT_PINS[dest]
                node.type = dest
                rewritten[node.id] = kept
                stripControls(node, kept)
            end
        end
    end
    if next(rewritten) ~= nil then
        stripConnections(graph, rewritten)
        stripMarks(variables, rewritten)
    end
end

-- Bucket load and import have no preset variable list. Groups nest alerts.
---@param entries (Watchdog.Entry|Watchdog.ExportEntry)[]|nil
function RewriteEntitySpawn.ApplyEntries(entries)
    for _, entry in ipairs(entries or {}) do
        if type(entry) == "table" then
            if entry.kind == "alert" and type(entry.graph) == "table" then
                RewriteEntitySpawn.Apply(entry.graph)
            end
            if entry.children ~= nil then
                RewriteEntitySpawn.ApplyEntries(entry.children)
            end
        end
    end
end

return RewriteEntitySpawn
