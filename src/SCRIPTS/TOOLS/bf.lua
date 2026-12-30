local toolName = "TNS|Betaflight setup|TNE"
chdir("/SCRIPTS/BF")

apiVersion = 0
mcuId = nil

local UI_BUILD = "bf_cfg_v14"
local M = {}

local function readUiPref()
    local f = io.open("/SCRIPTS/BF/ui.cfg", "r")
    if not f then return nil end
    local v = io.read(f, 8)
    io.close(f)
    if v then
        v = string.gsub(v, "%s+", "")
    end
    return v
end

local _, rv, major, minor, rev, osname = getVersion()
local isEdgeTx = (osname == "EdgeTX")

local function hasLvglSupport()
    if not isEdgeTx or lvgl == nil or not major then return false end
    if major > 2 then return true end
    if major == 2 and minor > 12 then return true end
    if major == 2 and minor == 12 and (rev or 0) >= 1 then return true end
    if major == 2 and minor == 11 and (rev or 0) >= 7 then return true end
    return false
end

local uiPref = readUiPref()
local isHighRes = (LCD_W or 0) >= 320
local lvglSupported = isHighRes and hasLvglSupport()
local touchSupported = isEdgeTx and isHighRes and lcd ~= nil and lcd.RGB ~= nil

-- Keep ui/lvgl.lua as default on LVGL-capable EdgeTX (selectable via ui.cfg),
-- enable ui/touch_cfg.lua automatically on supported non-LVGL EdgeTX colour radios,
-- and keep ui/lcd.lua on OpenTX colour radios and monochrome radios.
local useTouchCfg = touchSupported and (uiPref == "touch" or (not lvglSupported and uiPref ~= "lcd"))
local useLvglUi = lvglSupported and not useTouchCfg and uiPref ~= "lcd"

-- Always read scripts_compiled.lua as text ('t') so an old .luac cannot mask
-- an updated installation. When the build tag mismatches, compile.lua recompiles
-- every script from source ('tc'), overwriting stale .luac files.
local compiledTag = assert(loadScript("COMPILE/scripts_compiled.lua", "t"))()
if compiledTag ~= UI_BUILD then
    M.run = assert(loadScript("COMPILE/compile.lua", "t"))(UI_BUILD)
    M.useLvgl = false
    return M
end

local loader = assert(loadScript("loader.lua"))()
local UI

local function init()
    local applyMock
    if rv and string.sub(rv, -5) == "-simu" then
        local mock = loadScript("/SCRIPTS/BFSimulator/bfsimulator.lua")
        if mock then
            applyMock = mock()
        end
    end

    protocol = loader("protocols.lua")
    radio = loader("radios.lua").msp
    loader(protocol.mspTransport)
    loader("MSP/common.lua")
    features = loader("features.lua")

    if applyMock then
        applyMock()
    end

    if radio.highRes and useLvglUi then
        UI = loader("ui/lvgl.lua")
    elseif radio.highRes and useTouchCfg then
        UI = loader("ui/touch_cfg.lua")
    else
        UI = loader("ui/lcd.lua")
    end
    if UI.init then
        UI.init()
    end
    M.init = nil
end

local function run(event, touchState)
    return UI.render(event, touchState)
end

M.init = init
M.run = run
M.useLvgl = useLvglUi
return M
