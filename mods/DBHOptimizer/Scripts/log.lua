-- Logging helpers: prints to the UE4SS console and appends to logs/DBHOptimizer.log.

local config = require("config")

local M = {}

local logPath = config.LOG_DIR .. "/DBHOptimizer.log"
local fileOk  = true
local fileErr = nil
local warnedOnce = false

local function timestamp()
    return os.date("%Y-%m-%d %H:%M:%S")
end

local function appendLine(path, line)
    local f, err = io.open(path, "a")
    if not f then
        return false, err
    end
    f:write(line)
    f:close()
    return true
end

function M.writeFile(path, content)
    local f, err = io.open(path, "w")
    if not f then
        return false, tostring(err)
    end
    f:write(content)
    f:close()
    return true
end

function M.appendFile(path, content)
    local f, err = io.open(path, "a")
    if not f then
        return false, tostring(err)
    end
    f:write(content)
    f:close()
    return true
end

function M.readFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    return content
end

function M.logPath()
    return logPath
end

local function emit(level, msg)
    print(string.format("[DBHOptimizer][%s] %s\n", level, tostring(msg)))
    if fileOk then
        local ok, err = appendLine(logPath, string.format("[%s] [%s] %s\n", timestamp(), level, tostring(msg)))
        if not ok then
            fileOk = false
            fileErr = err
            if not warnedOnce then
                warnedOnce = true
                print(string.format("[DBHOptimizer][WARN] cannot write %s (%s) - file logging disabled\n", logPath, tostring(err)))
            end
        end
    end
end

function M.info(msg)  emit("INFO",  msg) end
function M.warn(msg)  emit("WARN",  msg) end
function M.error(msg) emit("ERROR", msg) end

-- Write a line of the boot report (file + console).
function M.report(msg)
    emit("INFO", msg)
end

function M.fileStatus()
    return fileOk, fileErr
end

-- Print to the UE4SS console and, when available, to the in-game console output device.
function M.toConsole(msg, outputDevice)
    local text = "[DBHOptimizer] " .. tostring(msg)
    print(text .. "\n")
    if outputDevice ~= nil then
        pcall(function()
            outputDevice:Log(text)
        end)
    end
end

return M
