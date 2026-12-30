local buildTag = ...
local i = 1

local function compile()
    local script = assert(loadScript("COMPILE/scripts.lua", "t"))(i)
    collectgarbage()
    i = i + 1
    if script then
        lcd.clear()
        lcd.drawText(6, 6, "Betaflight TX15 - Compilation...", SMLSIZE)
        lcd.drawText(6, 26, script, SMLSIZE)
        assert(loadScript(script, "tc"))
        collectgarbage()
        return 0
    end
    local tag = buildTag or "tx15_cfg_v11"
    local file = io.open("COMPILE/scripts_compiled.lua", "w")
    io.write(file, 'return "' .. tostring(tag) .. '"\n')
    io.close(file)
    assert(loadScript("COMPILE/scripts_compiled.lua", "tc"))
    return 1
end

return compile
