local toolName = "TNS|Betaflight Config|TNE"
chdir("/SCRIPTS/BF")

apiVersion = 0
mcuId = nil

local UI_BUILD = "tx15_cfg_v12"
local M = {}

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
    local _, rv = getVersion()
    if string.sub(rv, -5) == "-simu" then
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

    -- Colour touch radios (TX15 480x320, TX16S, etc.) use our dedicated
    -- Betaflight Configurator touchscreen renderer on ALL EdgeTX versions.
    UI = loader(radio.highRes and "ui/touch_cfg.lua" or "ui/lcd.lua")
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
M.useLvgl = false
return M
