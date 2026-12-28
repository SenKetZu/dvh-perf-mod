-- Engine helpers: object lookups, player controller/world, console command execution.

local log = require("log")

local M = {}

local okHelpers, UEHelpers = pcall(require, "UEHelpers")
if not okHelpers then
    UEHelpers = nil
end
M.UEHelpers = UEHelpers

function M.isValid(obj)
    if obj == nil then return false end
    local ok, res = pcall(function() return obj:IsValid() end)
    return ok and res == true
end

function M.getEngine()
    if UEHelpers then
        local ok, e = pcall(UEHelpers.GetEngine)
        if ok and M.isValid(e) then return e end
    end
    local ok, e = pcall(FindFirstOf, "Engine")
    if ok and M.isValid(e) then return e end
    return nil
end

function M.getPlayerController()
    if UEHelpers then
        local ok, pc = pcall(UEHelpers.GetPlayerController)
        if ok and M.isValid(pc) then return pc end
    end
    return nil
end

function M.getWorld()
    if UEHelpers then
        local ok, w = pcall(UEHelpers.GetWorld)
        if ok and M.isValid(w) then return w end
    end
    local pc = M.getPlayerController()
    if pc then
        local ok, w = pcall(function() return pc:GetWorld() end)
        if ok and M.isValid(w) then return w end
    end
    return nil
end

-- Returns a UObject that can be used as a world context (world, PC or engine, in that order).
function M.getWorldContext()
    return M.getWorld() or M.getPlayerController() or M.getEngine()
end

------------------------------------------------------------------------------
-- Console command execution
------------------------------------------------------------------------------

local cached = {}
local strategyNoteLogged = false

local function logStrategy(msg)
    if not strategyNoteLogged then
        strategyNoteLogged = true
        log.info("console exec strategy: " .. msg)
    end
end

-- Strategy 1: APlayerController.ConsoleCommand(Command, bWriteToLog)
-- APlayerController::ConsoleCommand is a UFUNCTION(Exec). The Lua binding exposes it as a
-- callable function userdata bound to the player controller object.
local function tryControllerConsoleCommand(pc, cmd)
    if pc == nil then return false, "no player controller" end

    local fn = cached.pcConsoleCommand
    if fn == nil then
        local ok, f = pcall(function() return pc.ConsoleCommand end)
        if ok and f ~= nil then
            fn = f
        else
            fn = false
        end
        cached.pcConsoleCommand = fn
    end
    if fn == false then
        return false, "APlayerController.ConsoleCommand not exposed"
    end

    local ok, err = pcall(function() fn(cmd, true) end)
    if ok then return true end

    local ok2, err2 = pcall(function() pc:CallFunction(fn, cmd, true) end)
    if ok2 then return true end

    return false, tostring(err) .. " | " .. tostring(err2)
end

-- Strategy 2: ProcessConsoleExec on the player controller (this is also the path UE4SS hooks
-- for its own console commands).
local function tryProcessConsoleExec(pc, cmd)
    if pc == nil then return false, "no player controller" end
    local ok, err = pcall(function() pc:ProcessConsoleExec(cmd, nil, pc) end)
    if ok then return true end
    return false, tostring(err)
end

-- Execute a console command (CVar assignment, exec function or dbh.* command).
function M.execConsole(cmd)
    if type(cmd) ~= "string" or cmd == "" then
        return false, "empty command"
    end

    local pc = M.getPlayerController()

    local ok, err = tryControllerConsoleCommand(pc, cmd)
    if ok then
        logStrategy("APlayerController.ConsoleCommand")
        return true
    end
    local firstErr = err

    local ok2, err2 = tryProcessConsoleExec(pc, cmd)
    if ok2 then
        logStrategy("PlayerController:ProcessConsoleExec")
        return true
    end

    return false, string.format("ConsoleCommand: %s | ProcessConsoleExec: %s", tostring(firstErr), tostring(err2))
end

------------------------------------------------------------------------------
-- Version info
------------------------------------------------------------------------------

function M.getUe4ssVersion()
    local ok, a, b, c = pcall(function()
        local v1, v2, v3 = UE4SS.GetVersion()
        return v1, v2, v3
    end)
    if ok and a ~= nil then
        return string.format("%s.%s.%s", tostring(a), tostring(b), tostring(c))
    end
    return "unknown"
end

function M.getUnrealVersion()
    local ok, major = pcall(function() return UnrealVersion.GetMajor() end)
    if not ok then return "unknown" end
    local _, minor = pcall(function() return UnrealVersion.GetMinor() end)
    local patchOk, patch = pcall(function() return UnrealVersion.GetPatch() end)
    if patchOk and patch ~= nil then
        return string.format("%s.%s.%s", tostring(major), tostring(minor), tostring(patch))
    end
    return string.format("%s.%s", tostring(major), tostring(minor))
end

-- Find a UFunction on the object's class by name. Returns the UFunction userdata or nil.
function M.findFunction(obj, fnName)
    if obj == nil then return nil end
    local ok, result = pcall(function()
        local cls = obj:GetClass()
        if not cls:IsValid() then return nil end
        local found = nil
        cls:ForEachFunction(function(f)
            local nameOk, name = pcall(function() return f:GetFName():ToString() end)
            if nameOk and name == fnName then
                found = f
                return true
            end
        end)
        return found
    end)
    if ok then return result end
    return nil
end

------------------------------------------------------------------------------
-- Net role probes (is this a client, a listen-server host, or standalone?)
------------------------------------------------------------------------------

-- Returns a list of "key=value" strings for the probes that are exposed to Lua.
-- On a pure client HasAuthority/IsLocalRole(ROLE_Authority) are false and no GameMode exists;
-- a listen-server host has authority and a GameMode.
function M.probeNet(pc, world)
    local parts = {}
    local function try(key, fn)
        local ok, v = pcall(fn)
        if ok and v ~= nil then
            if type(v) == "boolean" or type(v) == "number" or type(v) == "string" then
                parts[#parts + 1] = string.format("%s=%s", key, tostring(v))
            end
        end
    end

    if pc then
        try("HasAuthority", function() return pc:HasAuthority() end)
        try("IsLocalController", function() return pc:IsLocalController() end)
        try("IsLocalPlayerController", function() return pc:IsLocalPlayerController() end)
        try("LocalRole", function() return pc:GetLocalRole() end)
        try("RemoteRole", function() return pc:GetRemoteRole() end)
        try("NetConnection", function() return pc:GetNetConnection() ~= nil end)
        try("bOnlyLocal", function() return pc.bOnlyPlayerController == true end)
    end
    if world then
        try("world.HasAuthority", function() return world:HasAuthority() end)
    end
    try("GameMode", function() local gm = FindFirstOf("GameModeBase"); return gm ~= nil end)
    try("GameState", function() local gs = FindFirstOf("GameStateBase"); return gs ~= nil end)
    return parts
end

return M
