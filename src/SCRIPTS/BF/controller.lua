-- Core controller: MSP state machine, dirty tracking & dashboard status
local loader = assert(loadScript("loader.lua"))()

local Controller = {}

Controller.status = {
    init = 1,
    mainMenu = 2,
    pages = 3,
    confirm = 4,
}
local status = Controller.status

local uiMsp = {
    fcVersion = 3,
    reboot = 68,
    attitude = 108,
    statusEx = 150,
    eepromWrite = 250,
}

local requestTimeout = 80
local saveTimeout = protocol.saveTimeout
local saveMaxRetries = protocol.saveMaxRetries

local prevState
local saveTS = 0
local saveRetries = 0
local init

Controller.state = status.init
Controller.Page = nil
Controller.PageFiles = nil
Controller.currentPage = 1
Controller.saving = false
Controller.valuesRev = 0

-- Live FC status for Dashboard (MSP_STATUS_EX)
Controller.fcStatus = {
    loaded = false,
    cycleTime = 0,
    i2cErrors = 0,
    sensors = 0,
    armed = false,
    pidProfile = 1,
    pidProfileCount = 3,
    cpuLoad = 0,
    rateProfile = 1,
    lastPollTS = 0,
    lastRxTS = 0,
}

-- Exact FC Firmware Version (MSP_FC_VERSION = 3)
Controller.fcVersion = {
    loaded = false,
    major = 0,
    minor = 0,
    patch = 0,
    str = nil,
    lastPollTS = 0,
}

-- Live 3D Drone Attitude for Setup/Dashboard (MSP_ATTITUDE = 108)
Controller.attitude = {
    roll = 0,
    pitch = 0,
    yaw = 0,
    yawOffset = 0,
    loaded = false,
    lastPollTS = 0,
    lastRxTS = 0,
}
local attSensorCache = nil

-- Snapshot of loaded values for unsaved-changes tracking
local cleanValues = {}
local cleanPageRef = nil
local boardInfoCache = nil
local boardInfoChecked = false

function clipValue(val, min, max)
    if val < min then
        val = min
    elseif val > max then
        val = max
    end
    return val
end

-- ============================================================================
-- Unsaved changes tracking
-- ============================================================================

local function clearDirtyTracking()
    cleanValues = {}
    cleanPageRef = nil
end

function Controller.snapshotClean()
    local Page = Controller.Page
    cleanValues = {}
    cleanPageRef = Page
    if not Page or not Page.fields then return end
    for i = 1, #Page.fields do
        cleanValues[i] = Page.fields[i].value
    end
end

function Controller.getCleanValue(f)
    local Page = Controller.Page
    if not Page or Page ~= cleanPageRef or not Page.fields then return nil end
    for i = 1, #Page.fields do
        if Page.fields[i] == f then
            return cleanValues[i]
        end
    end
    return nil
end

function Controller.resetField(f)
    local clean = Controller.getCleanValue(f)
    if clean ~= nil and Controller.isFieldEditable(f) then
        Controller.setFieldValue(f, clean)
        Controller.postEdit(f)
    end
end

function Controller.isFieldDirty(f)
    local Page = Controller.Page
    if not Page or Page ~= cleanPageRef or not Page.values or not Page.write then
        return false
    end
    if Page.title == "OSD Elements" and Page.fields[1] == f then
        return false
    end
    if f.ro or not f.vals then
        return false
    end
    for i = 1, #Page.fields do
        if Page.fields[i] == f then
            return cleanValues[i] ~= nil and f.value ~= cleanValues[i]
        end
    end
    return false
end

function Controller.dirtyCount()
    local Page = Controller.Page
    if not Page or Page ~= cleanPageRef or not Page.values or not Page.write then
        return 0
    end
    local count = 0
    local startIdx = (Page.title == "OSD Elements") and 2 or 1
    for i = startIdx, #Page.fields do
        local f = Page.fields[i]
        if not f.ro and f.vals and cleanValues[i] ~= nil and f.value ~= cleanValues[i] then
            count = count + 1
        end
    end
    return count
end

function Controller.isPageDirty()
    return Controller.dirtyCount() > 0
end

function Controller.firmwareVersionText()
    local fv = Controller.fcVersion
    if fv.loaded and fv.str then
        return fv.str
    end
    local v = apiVersion or 0
    if v >= 1.49 then return "2026.12" end
    if v >= 1.48 then return "2026.6" end
    if v >= 1.47 then return "2025.12" end
    if v >= 1.46 then return "4.5" end
    if v >= 1.45 then return "4.4" end
    if v >= 1.44 then return "4.3" end
    if v >= 1.43 then return "4.2" end
    return nil
end

function Controller.firmwareLabel()
    local ver = Controller.firmwareVersionText()
    if ver then
        return "Betaflight " .. ver
    end
    local v = apiVersion or 0
    if v > 0 then return string.format("API %.2f", v) end
    return "Betaflight"
end

function Controller.firmwareShort()
    local ver = Controller.firmwareVersionText()
    if ver then
        return "BF " .. ver
    end
    return string.format("API %.2f", apiVersion or 0)
end

function Controller.getBoardInfo()
    if boardInfoChecked or not mcuId then
        return boardInfoCache
    end
    boardInfoChecked = true
    local chunk = loadScript("BOARD_INFO/" .. tostring(mcuId) .. ".lua")
    if chunk then
        local ok, data = pcall(chunk)
        if ok and type(data) == "table" then
            boardInfoCache = data
        end
    end
    return boardInfoCache
end

function Controller.resetBoardInfoCache()
    boardInfoChecked = false
    boardInfoCache = nil
end

-- ============================================================================
-- Page lifecycle
-- ============================================================================

function Controller.reload()
    Controller.Page = nil
    Controller.saving = false
    saveTS = 0
    clearDirtyTracking()
    collectgarbage()
end

function Controller.refreshValues()
    Controller.saving = false
    saveTS = 0
    clearDirtyTracking()
    local Page = Controller.Page
    if Page then
        Page.values = nil
        Page.reqTS = nil
    end
end

local function incMax(val, inc, base)
    return ((val + inc + base - 1) % base) + 1
end

function Controller.selectPage()
    if Controller.Page then
        return
    end
    local selected = Controller.PageFiles[Controller.currentPage]
    if selected.init then
        local divert = loader(selected.init)
        if divert then
            Controller.confirm(divert)
            return
        end
    end
    Controller.Page = loader("PAGES/" .. selected.script)
    clearDirtyTracking()
    collectgarbage()
end

function Controller.nextPage()
    Controller.currentPage = incMax(Controller.currentPage, 1, #Controller.PageFiles)
    Controller.reload()
end

function Controller.prevPage()
    Controller.currentPage = incMax(Controller.currentPage, -1, #Controller.PageFiles)
    Controller.reload()
end

function Controller.selectMenuEntry(inc)
    Controller.currentPage = clipValue(Controller.currentPage + inc, 1, #Controller.PageFiles)
end

function Controller.openPage()
    Controller.state = status.pages
end

function Controller.exitPage()
    Controller.reload()
    Controller.state = status.mainMenu
end

-- ============================================================================
-- Confirmation screens
-- ============================================================================

function Controller.confirm(script)
    prevState = Controller.state
    Controller.state = status.confirm
    Controller.reload()
    Controller.Page = loader(script)
    collectgarbage()
end

function Controller.confirmAccept()
    if mspClearTxQ then
        mspClearTxQ()
    end
    Controller.state = status.init
    init = Controller.Page.init
    Controller.resetBoardInfoCache()
    Controller.reload()
end

function Controller.confirmCancel()
    Controller.reload()
    Controller.state = prevState
    prevState = nil
end

-- ============================================================================
-- Init
-- ============================================================================

function Controller.initText()
    init = init or loader("ui_init.lua")
    return init.t
end

function Controller.initStep()
    init = init or loader("ui_init.lua")
    if not init.f() then
        return false
    end
    init = nil
    Controller.PageFiles = loader("pages.lua")
    Controller.reload()
    Controller.state = prevState or status.mainMenu
    prevState = nil
    return true
end

-- ============================================================================
-- Save, reboot, menu
-- ============================================================================

function Controller.savePage()
    local Page = Controller.Page
    if not Page or not Page.values or not Page.write then
        return
    end
    local payload = Page.values
    if Page.preSave then
        payload = Page.preSave(Page)
    end
    protocol.mspWrite(Page.write, payload)
    saveTS = getTime()
    if Controller.saving then
        saveRetries = saveRetries + 1
    else
        Controller.saving = true
        saveRetries = 0
    end
end

function Controller.reboot()
    protocol.mspRead(uiMsp.reboot)
    Controller.fcVersion.loaded = false
    Controller.fcVersion.str = nil
    Controller.fcVersion.lastPollTS = 0
    Controller.fcStatus.loaded = false
    Controller.fcStatus.lastRxTS = 0
    Controller.fcStatus.lastPollTS = 0
    Controller.reload()
end

local function eepromWrite()
    protocol.mspRead(uiMsp.eepromWrite)
end

function Controller.retrying()
    return saveRetries > 0
end

function Controller.tickSaving()
    if not Controller.saving then
        return
    end
    if saveTS + saveTimeout >= getTime() then
        return
    end
    if saveRetries < saveMaxRetries then
        Controller.savePage()
    else
        Controller.saving = false
        Controller.reload()
    end
end

function Controller.fcActions()
    local actions = {}
    actions[#actions + 1] = { t = "reboot", title = "Reboot FC", f = Controller.reboot }
    actions[#actions + 1] = {
        t = "acc cal",
        title = "Calibrate Accelerometer",
        f = function()
            Controller.confirm("CONFIRM/acc_cal.lua")
        end,
    }
    if apiVersion >= 1.42 then
        actions[#actions + 1] = {
            t = "vtx tables",
            title = "Download VTX Tables",
            f = function()
                Controller.confirm("CONFIRM/vtx_tables.lua")
            end,
        }
    end
    if apiVersion >= 1.44 then
        actions[#actions + 1] = {
            t = "board info",
            title = "Read Board Info",
            f = function()
                Controller.confirm("CONFIRM/pwm.lua")
            end,
        }
    end
    return actions
end

function Controller.pageActions()
    local Page = Controller.Page
    local actions = {}
    if not (Page and Page.actions and Page.values) then
        return actions
    end
    local declared = Page.actions(Page)
    for i = 1, #declared do
        local a = declared[i]
        actions[#actions + 1] = {
            t = a.t,
            title = a.title,
            f = function()
                Controller.confirm(a.confirm)
            end,
        }
    end
    return actions
end

function Controller.menuActions()
    local actions = {}
    if Controller.state == status.pages then
        if Controller.Page and Controller.Page.write then
            actions[#actions + 1] = { t = "save page", f = Controller.savePage }
        end
        actions[#actions + 1] = { t = "reload", f = Controller.reload }
        local pageActions = Controller.pageActions()
        for i = 1, #pageActions do
            actions[#actions + 1] = pageActions[i]
        end
    end
    local fc = Controller.fcActions()
    for i = 1, #fc do
        actions[#actions + 1] = fc[i]
    end
    return actions
end

-- ============================================================================
-- Fields
-- ============================================================================

function Controller.isFieldEditable(f)
    local Page = Controller.Page
    return Page ~= nil and Page.values ~= nil and f.vals ~= nil and Page.values[f.vals[#f.vals]] ~= nil and not f.ro
end

function Controller.setFieldValue(f, value)
    local Page = Controller.Page
    local scale = f.scale or 1
    local mult = f.mult or 1
    local step = math.abs(mult)
    f.value = clipValue(value, (f.min or 0) / scale, (f.max or 255) / scale)
    f.value = math.floor(f.value * scale / step + 0.5) * step / scale
    for idx = 1, #f.vals do
        Page.values[f.vals[idx]] = bit32.rshift(math.floor(f.value * scale + 0.5), (idx - 1) * 8)
    end
    if f.upd and Page.values then
        f.upd(Page)
        if Page.title == "OSD Elements" and Page.fields[1] == f then
            Controller.snapshotClean()
        end
    end
end

function Controller.incFieldValue(f, inc)
    Controller.setFieldValue(f, (f.value or 0) + inc * (f.mult or 1) / (f.scale or 1))
end

function Controller.postEdit(f)
    if f.postEdit then
        f.postEdit(Controller.Page)
    end
end

-- ============================================================================
-- MSP & Dashboard status polling
-- ============================================================================

function Controller.hasTelemetry()
    return getRSSI() ~= 0
end

function Controller.resetYawOffset()
    local _, _, rawYaw = Controller.getAttitude(true)
    Controller.attitude.yawOffset = rawYaw or 0
end

local function readTelemAttitude()
    if not getFieldInfo or not getValue then return nil end
    if attSensorCache == nil then
        local rInfo = getFieldInfo("Roll")
        local pInfo = getFieldInfo("Ptch")
        local yInfo = getFieldInfo("Yaw")
        attSensorCache = {
            r = rInfo and rInfo.id or false,
            p = pInfo and pInfo.id or false,
            y = yInfo and yInfo.id or false,
        }
    end
    if not attSensorCache.r or not attSensorCache.p then return nil end
    local rv = getValue(attSensorCache.r)
    local pv = getValue(attSensorCache.p)
    local yv = attSensorCache.y and getValue(attSensorCache.y) or 0
    if type(rv) ~= "number" or type(pv) ~= "number" then return nil end
    -- EdgeTX CRSF attitude sensors are in radians
    return rv * 57.29578, pv * 57.29578, (type(yv) == "number" and yv * 57.29578 or 0)
end

-- Returns rollDeg, pitchDeg, yawDeg, sourceTag ("MSP" | "TEL" | "WAIT")
function Controller.getAttitude(rawYawMode)
    local att = Controller.attitude
    local off = rawYawMode and 0 or (att.yawOffset or 0)
    if att.loaded and (getTime() - att.lastRxTS) < 200 then
        return att.roll, att.pitch, att.yaw - off, "MSP"
    end
    if Controller.hasTelemetry() then
        local tr, tp, ty = readTelemAttitude()
        if tr ~= nil then
            return tr, tp, ty - off, "TEL"
        end
    end
    return att.roll, att.pitch, att.yaw - off, att.loaded and "MSP" or "WAIT"
end

-- Returns true only when FC status is fresh, telemetry is active, and craft is disarmed
function Controller.isArmedKnownSafe()
    local st = Controller.fcStatus
    if not Controller.hasTelemetry() or not st or not st.loaded or st.armed then
        return false
    end
    if not st.lastRxTS or st.lastRxTS <= 0 then
        return false
    end
    return (getTime() - st.lastRxTS) < 400
end

-- Keeps MSP_STATUS_EX armed state fresh across mainMenu, pages, and confirm screens.
-- Sends only when no page read or save is in progress.
function Controller.pollArmedStatus()
    if Controller.saving or not Controller.hasTelemetry() then
        return
    end
    if Controller.state ~= status.mainMenu and Controller.state ~= status.pages and Controller.state ~= status.confirm then
        return
    end
    if Controller.Page and Controller.Page.read and not Controller.Page.values then
        return
    end
    local now = getTime()
    local st = Controller.fcStatus
    if st.lastPollTS == 0 or (now - st.lastPollTS) >= 150 then
        st.lastPollTS = now
        protocol.mspRead(uiMsp.statusEx)
    end
end

-- Fetches MSP_FC_VERSION once, then alternates MSP_STATUS_EX (~0.7 Hz) and MSP_ATTITUDE (~8 Hz)
function Controller.pollDashboardStatus()
    if Controller.state ~= status.mainMenu or Controller.Page ~= nil or not Controller.hasTelemetry() then
        return
    end
    local now = getTime()
    local fv = Controller.fcVersion
    local st = Controller.fcStatus
    local att = Controller.attitude
    if not fv.loaded and (fv.lastPollTS == 0 or (now - fv.lastPollTS) >= 60) then
        fv.lastPollTS = now
        att.lastPollTS = now
        protocol.mspRead(uiMsp.fcVersion)
    elseif st.lastPollTS == 0 or (now - st.lastPollTS) >= 150 then
        st.lastPollTS = now
        att.lastPollTS = now
        protocol.mspRead(uiMsp.statusEx)
    elseif att.lastPollTS == 0 or (now - att.lastPollTS) >= 12 then
        att.lastPollTS = now
        protocol.mspRead(uiMsp.attitude)
    end
end

local function parseFcVersion(rx_buf)
    if #rx_buf < 3 then return end
    local fv = Controller.fcVersion
    local maj = rx_buf[1] or 0
    local min = rx_buf[2] or 0
    local pat = rx_buf[3] or 0
    -- Betaflight CalVer (2025.12+, 2026.x+) encodes major as (year - 2000)
    if maj >= 25 then
        maj = maj + 2000
    end
    fv.major  = maj
    fv.minor  = min
    fv.patch  = pat
    fv.str    = string.format("%d.%d.%d", maj, min, pat)
    fv.loaded = true
end

local function readS16(buf, idx)
    local v = bit32.bor(buf[idx] or 0, bit32.lshift(buf[idx + 1] or 0, 8))
    if v >= 32768 then v = v - 65536 end
    return v
end

local function parseAttitude(rx_buf)
    if #rx_buf < 6 then return end
    local att = Controller.attitude
    att.roll     = readS16(rx_buf, 1) / 10.0
    att.pitch    = readS16(rx_buf, 3) / 10.0
    att.yaw      = readS16(rx_buf, 5)
    att.loaded   = true
    att.lastRxTS = getTime()
end

local function parseStatusEx(rx_buf)
    if #rx_buf < 15 then return end
    local st = Controller.fcStatus
    st.cycleTime       = bit32.bor(rx_buf[1] or 0, bit32.lshift(rx_buf[2] or 0, 8))
    st.i2cErrors       = bit32.bor(rx_buf[3] or 0, bit32.lshift(rx_buf[4] or 0, 8))
    st.sensors         = bit32.bor(rx_buf[5] or 0, bit32.lshift(rx_buf[6] or 0, 8))
    st.armed           = bit32.btest(rx_buf[7] or 0, 1)
    st.pidProfile      = (rx_buf[11] or 0) + 1
    st.cpuLoad         = bit32.bor(rx_buf[12] or 0, bit32.lshift(rx_buf[13] or 0, 8))
    st.pidProfileCount = rx_buf[14] or 3
    st.rateProfile     = (rx_buf[15] or 0) + 1
    st.loaded          = true
    st.lastRxTS        = getTime()
end

local function requestPage()
    local Page = Controller.Page
    if Page.read and ((not Page.reqTS) or (Page.reqTS + requestTimeout <= getTime())) then
        Page.reqTS = getTime()
        protocol.mspRead(Page.read)
    end
end

local prevValues = {}

local function valuesChanged(Page, was)
    if #Page.fields ~= was then
        return true
    end
    for i = 1, was do
        if Page.fields[i].value ~= prevValues[i] then
            return true
        end
    end
    return false
end

local function processMspReply(cmd, rx_buf, err)
    if cmd == uiMsp.fcVersion and rx_buf and not err then
        parseFcVersion(rx_buf)
        return
    end
    if cmd == uiMsp.attitude and rx_buf and not err then
        parseAttitude(rx_buf)
        return
    end
    if cmd == uiMsp.statusEx and rx_buf and not err then
        parseStatusEx(rx_buf)
        -- Allow Profiles page (read == MSP_STATUS_EX) to receive its initial load,
        -- but never let a background status poll overwrite its loaded/unsaved values.
        if not (Controller.Page and Controller.Page.read == uiMsp.statusEx and Controller.Page.values == nil) then
            return
        end
    end

    local Page = Controller.Page
    if not Page or not rx_buf then
        return
    elseif err and (cmd == Page.write or cmd == uiMsp.eepromWrite) then
        -- Write refused (e.g. craft armed); tickSaving will retry
    elseif cmd == Page.write then
        if Page.eepromWrite then
            eepromWrite()
        else
            Controller.refreshValues()
        end
    elseif cmd == uiMsp.eepromWrite then
        if Page.reboot then
            Controller.reboot()
        else
            Controller.refreshValues()
        end
    elseif cmd == Page.read and err then
        Page.read = nil
        Page.fields = { { x = 6, y = radio.yMinLimit, value = "", ro = true } }
        Page.labels = { { x = 6, y = radio.yMinLimit, t = "N/A" } }
        clearDirtyTracking()
        Controller.valuesRev = Controller.valuesRev + 1
    elseif cmd == Page.read and #rx_buf > 0 then
        Page.values = rx_buf
        if cmd == uiMsp.statusEx then
            parseStatusEx(rx_buf)
        end
        local was = #Page.fields
        for i = 1, was do
            prevValues[i] = Page.fields[i].value
        end
        for i = 1, #Page.fields do
            if #Page.values >= Page.minBytes then
                local f = Page.fields[i]
                if f.vals then
                    f.value = 0
                    for idx = 1, #f.vals do
                        local raw_val = Page.values[f.vals[idx]] or 0
                        raw_val = bit32.lshift(raw_val, (idx - 1) * 8)
                        f.value = bit32.bor(f.value, raw_val)
                    end
                    local bits = #f.vals * 8
                    if f.min and f.min < 0 and bit32.btest(f.value, bit32.lshift(1, bits - 1)) then
                        f.value = f.value - (2 ^ bits)
                    end
                    f.value = f.value / (f.scale or 1)
                end
            end
        end
        if Page.postLoad then
            Page.postLoad(Page)
        end
        -- Initialize derived tables (e.g. pwm.lua kHz tables, vtx.lua powerTable)
        for i = 1, #Page.fields do
            local f = Page.fields[i]
            if f.upd and Page.values then
                f.upd(Page)
            end
        end
        Controller.snapshotClean()
        if valuesChanged(Page, was) then
            Controller.valuesRev = Controller.valuesRev + 1
        end
    end
end

function Controller.requestPageIfNeeded()
    if not Controller.Page.values and not Controller.saving then
        requestPage()
    end
end

function Controller.tick()
    mspProcessTxQ()
    processMspReply(mspPollReply())
end

return Controller
