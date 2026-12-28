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
-- Console command execution / CVar access
------------------------------------------------------------------------------
--
-- HISTORY (why this is written so defensively):
--   * Calling `pc.ConsoleCommand(cmd, true)` from Lua CRASHED the client on 2026-12-28
--     (minidump UECC-Windows-8D7C05A74769A79C6197E89378EF8447: access violation at
--     UE4SS.dll+0x2D3822, `call qword ptr [rax+0x80]` reading 0xFFFFFFFFFFFFFFFF).
--     `ConsoleCommand` is not a UFunction, so indexing it yields an invalid object and
--     calling it walks off the UE4SS 4.0.0 UFunction-call path.
--   * `pc:ProcessConsoleExec(cmd, nil, pc)` is safe but only dispatches exec-UFUNCTIONs,
--     not CVar assignments (it returned false for `r.Shadow.*`).
--   * Working path (verified on the live client, no crash):
--         ksl = Default__KismetSystemLibrary
--         ksl.ExecuteConsoleCommand(nil, cmd, pc)
--     The nil WorldContextObject is important: UE4SS's UFunction call binding discards
--     a leading UObject argument, so we pass nil and supply the PlayerController as
--     SpecificPlayer; ExecuteConsoleCommand then calls SpecificPlayer->ConsoleCommand()
--     in native code (full CVar + exec + console command support).
--   * Works around a UE4SS string-conversion quirk: some bound args require `.ToString()`.

local cachedKsl = nil

local function getKSL()
    if cachedKsl ~= nil then return cachedKsl or nil end
    local ok, obj = pcall(StaticFindObject, "/Script/Engine.Default__KismetSystemLibrary")
    if ok and M.isValid(obj) then
        cachedKsl = obj
        return obj
    end
    cachedKsl = false
    return nil
end

local function fstringToLua(v)
    if type(v) ~= "userdata" then return v end
    local ok, s = pcall(function() return v:ToString() end)
    if ok then return s end
    return tostring(v)
end

-- Execute a console command (CVar assignment, exec function or engine console command).
function M.execConsole(cmd)
    if type(cmd) ~= "string" or cmd == "" then
        return false, "empty command"
    end

    local k = getKSL()
    if not k then
        return false, "KismetSystemLibrary CDO not found"
    end

    local pc = M.getPlayerController()
    if pc == nil then
        return false, "no player controller"
    end

    local ok, err = pcall(function() return k.ExecuteConsoleCommand(nil, cmd, pc) end)
    if not ok then
        return false, tostring(err)
    end
    return true
end

function M.getCVarInt(name)
    local k = getKSL()
    if not k then return nil end
    local ok, v = pcall(function() return k.GetConsoleVariableIntValue(name) end)
    if ok then return tonumber(v) end
    return nil
end

function M.getCVarFloat(name)
    local k = getKSL()
    if not k then return nil end
    local ok, v = pcall(function() return k.GetConsoleVariableFloatValue(name) end)
    if ok then return tonumber(v) end
    return nil
end

function M.getCVarBool(name)
    local k = getKSL()
    if not k then return nil end
    local ok, v = pcall(function() return k.GetConsoleVariableBoolValue(name) end)
    if ok then return v end
    return nil
end

function M.getCVarString(name)
    local k = getKSL()
    if not k then return nil end
    local ok, v = pcall(function() return k.GetConsoleVariableStringValue(name) end)
    if ok then return fstringToLua(v) end
    return nil
end

------------------------------------------------------------------------------
-- On-screen text (KismetSystemLibrary.PrintString)
------------------------------------------------------------------------------
-- UE 5.2 signature:
--   PrintString(WorldContextObject, InString, bPrintToScreen, bPrintToLog,
--               TextColor(FLinearColor), Duration(float), Key(FName))
-- The UE4SS UFunction binding pops each supplied arg from index 1 in order, so the
-- call passes all 7 args: nil world context, string, two bools, an FLinearColor table,
-- a float duration and an FName key (so repeated calls update one line instead of
-- stacking). Key needs an FName userdata: UEHelpers.FindFName, else NAME_None.

local cachedPrintKey = nil
local printKeyResolved = false

local function getPrintKey()
    if printKeyResolved then return cachedPrintKey end
    printKeyResolved = true
    if UEHelpers then
        local ok, key = pcall(function() return UEHelpers.FindFName("DBHFpsOverlay") end)
        if ok and key ~= nil then
            cachedPrintKey = key
            return cachedPrintKey
        end
    end
    cachedPrintKey = (NAME_None ~= nil) and NAME_None or nil
    return cachedPrintKey
end

function M.printString(text, duration, color)
    local k = getKSL()
    if not k then return false, "KismetSystemLibrary CDO not found" end
    local key = getPrintKey()
    if key == nil then return false, "no FName key available" end
    local c = color or { R = 1.0, G = 0.9, B = 0.2, A = 1.0 }
    local ok, err = pcall(function()
        return k.PrintString(nil, tostring(text), true, false, c, duration or 0.5, key)
    end)
    if not ok then return false, tostring(err) end
    return true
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
