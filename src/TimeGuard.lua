-- =========================================================
-- FS25_TimeGuard - core class (the economic clock)
-- =========================================================
-- Author: TisonK
-- =========================================================
-- The 5th core service. Subscribes to the game's in-game calendar events and
-- republishes canonical economic ticks, normalizes the days-per-month setting
-- in one place, and drives the accrue-and-settle scheduler.
--
-- Rule 10: cadence rides the in-game calendar events (DAY_CHANGED /
-- PERIOD_CHANGED / HOUR_CHANGED), never accumulated dt and never a real clock,
-- so it is timeScale-independent by construction. See the calendar API notes:
--   MessageType.PERIOD_CHANGED -> a period is a MONTH (currentPeriod 1..12).
--   There is no YEAR event; the year is counted from PERIOD_CHANGED rollovers.
--
-- Money-safety fence: this class NEVER calls addMoney. Settlement invokes the
-- owner's callback; the owner writes its own money.
-- =========================================================

TimeGuard = TimeGuard or {}
local TimeGuard_mt = Class(TimeGuard)

local DAY_MS = 24 * 60 * 60 * 1000   -- 86,400,000 ms (confirmed vs AbstractMission)
local HOUR_MS = 60 * 60 * 1000       -- 3,600,000 ms
-- The engine adds this many hours before it floors dayTime into currentHour, so
-- it sends HOUR_CHANGED up to 360 game ms before the hour mark. The hour index
-- uses the same offset, or that tick would still read the old hour (0, then 2).
local HOUR_OFFSET = 0.0001
local PERIODS_PER_YEAR = 12          -- FS25: 12 periods (months) per year

-- The suite's reference month length for CALENDAR-rated burden invariance. A
-- per-day rate passed through normalizePerDay() is scaled so a whole month
-- always carries the weight of REFERENCE_DAYS_PER_PERIOD days regardless of the
-- player's days-per-month setting: factor = REFERENCE_DAYS_PER_PERIOD / daysPerPeriod.
-- 15 days is the month length that the Soil Fertilizer leaching rule and the
-- Seasonal Crop Stress drought rate already use (decided on #11, 2026-12-10;
-- it was 30 before). Usage and event flows are not normalized.
TimeGuard.REFERENCE_DAYS_PER_PERIOD = 15

TimeGuard.SAVE_FILE      = "RealisticFarming_TimeGuard.xml"   -- own-file fallback
TimeGuard.LEDGER_MODULE  = "FS25_TimeGuard"                    -- id in StateLedger/NetworkSync/SettingsHub
-- Saved with the cursors, only while the switch is off: { day, month, year } =
-- was it on at any time since that cadence's last boundary. A save with no such
-- key (every save made before) reads as on.
TimeGuard.OFF_KEY        = "__off"
local CADENCES = { "day", "month", "year" }

function TimeGuard.new()
    local self = setmetatable({}, TimeGuard_mt)

    self.scheduler = TimeGuardScheduler.new(self)

    -- Calendar state (seeded at boot, maintained by the message handlers).
    self.seeded        = false
    self.daysPerPeriod = 1
    self.currentPeriod = 1     -- 1..12
    self.monthCounter  = 0     -- monotonic month index (year*12 + period-1)
    self.yearCounter   = 0     -- monotonic year index

    -- Tick subscribers (display/read; fire on all peers).
    self.tickSubs      = { hour = {}, day = {}, month = {}, year = {} }
    self.tickSubOrder  = { hour = {}, day = {}, month = {}, year = {} }

    -- Highest clock index each tick has seen on this peer (not saved). nil until
    -- seeded: on a client the first tick seeds it (#11 part a).
    self.seen          = { hour = nil, day = nil, month = nil, year = nil }

    -- Core-service state.
    self.enabled       = true
    -- On at any time since the last boundary of this cadence? A period is given
    -- up only if the switch was off for all of it (server only).
    self.onSince       = { day = true, month = true, year = true }
    self.synced        = false
    self.bedrockBound  = false
    self.ledgerBound   = false
    self.networkSyncBound = false
    self.settingsHubBound = false
    self.messagesBound = false
    self.ledgerRestored = false

    return self
end

-- =========================================================
-- Lifecycle
-- =========================================================

function TimeGuard:onMissionLoaded()
    self:_seedClock()
    -- A client's clock at load can be stale (the server corrects it later), so
    -- only the server seeds the crossed counts here; a client seeds at its
    -- first tick.
    if g_currentMission ~= nil and g_currentMission:getIsServer() then
        self:_seedCrossed()
    end
    self:_subscribeCalendar()
    self:_bindBedrock()

    -- Own-file fallback: only when StateLedger is absent (else it delivers the
    -- cursors through the registered deserialize callback).
    local ledger = self:_getLedger()
    if ledger == nil then
        self:_loadOwnFile()
    end

    -- The server is authoritative; a client is "synced" once its own clock is
    -- seeded from the engine-synced environment (NetworkSync corrects it later
    -- when present).
    self.synced = (g_currentMission ~= nil and g_currentMission:getIsServer()) or self.seeded
    TGLogger.info("Clock seeded: year=%d period=%d daysPerPeriod=%d monthCounter=%d",
        self.yearCounter, self.currentPeriod, self.daysPerPeriod, self.monthCounter)
end

function TimeGuard:update(dt)
    -- The ticks are event-driven; update only retries a deferred bedrock bind
    -- (a core service may finish loading after us).
    if not self.bedrockBound then
        self:_bindBedrock()
    end
end

function TimeGuard:onMissionDelete()
    if self.messagesBound and g_messageCenter ~= nil then
        g_messageCenter:unsubscribeAll(self)
        self.messagesBound = false
    end
    self.scheduler = TimeGuardScheduler.new(self)
    self.seeded       = false
    self.bedrockBound = false
    self.ledgerBound  = false
    self.networkSyncBound = false
    self.settingsHubBound = false
    self.ledgerRestored = false
    self.enabled      = true   -- the next load sets it again
    self.onSince      = { day = true, month = true, year = true }
    self.synced       = false
    self.seen         = { hour = nil, day = nil, month = nil, year = nil }
end

function TimeGuard:save()
    -- StateLedger, when present, persists the cursors through its own save. Only
    -- write the own-file fallback when StateLedger is absent.
    if self:_getLedger() ~= nil then
        return
    end
    if g_currentMission == nil or not g_currentMission:getIsServer() then
        return
    end
    self:_saveOwnFile()
end

-- =========================================================
-- Clock seed + calendar subscriptions
-- =========================================================

function TimeGuard:_env()
    return g_currentMission ~= nil and g_currentMission.environment or nil
end

function TimeGuard:_seedClock()
    local env = self:_env()
    self.daysPerPeriod = (env and env.daysPerPeriod) or 1
    if self.daysPerPeriod < 1 then self.daysPerPeriod = 1 end

    local period = env and env.currentPeriod or nil
    local year   = env and env.currentYear or nil

    if period == nil or year == nil then
        -- Fallback: derive from the monotonic day when the calendar fields are
        -- not readable (documented relative-from-start fallback).
        local mday = (env and env.currentMonotonicDay) or 1
        local daysPerYear = PERIODS_PER_YEAR * self.daysPerPeriod
        year   = year   or math.floor((mday - 1) / daysPerYear)
        period = period or (math.floor(((mday - 1) % daysPerYear) / self.daysPerPeriod) + 1)
    end

    self.currentPeriod = period
    self.yearCounter   = year
    self.monthCounter  = year * PERIODS_PER_YEAR + (period - 1)
    self.seeded        = true
end

function TimeGuard:_subscribeCalendar()
    if self.messagesBound or g_messageCenter == nil then
        return
    end
    -- Target is prepended as the callback's self, so pass (method, self).
    g_messageCenter:subscribe(MessageType.DAY_CHANGED,    self.onDayChanged,    self)
    g_messageCenter:subscribe(MessageType.PERIOD_CHANGED, self.onPeriodChanged, self)
    g_messageCenter:subscribe(MessageType.HOUR_CHANGED,   self.onHourChanged,   self)
    self.messagesBound = true
end

-- =========================================================
-- Calendar event handlers
-- =========================================================

function TimeGuard:onHourChanged()
    self:_fireTick("hour", self:_crossed("hour"))
end

function TimeGuard:onDayChanged()
    self:_fireTick("day", self:_crossed("day"))
    self:_settleIfServer("day")
end

function TimeGuard:onPeriodChanged()
    -- A period is a month. Advance the monotonic month counter and detect a
    -- year rollover from the period wrapping (12 -> 1). currentYear/currentPeriod
    -- are read as the authoritative correction when available.
    local env = self:_env()
    local newPeriod = (env and env.currentPeriod) or ((self.currentPeriod % PERIODS_PER_YEAR) + 1)
    local rolledYear = newPeriod <= self.currentPeriod

    self.monthCounter = self.monthCounter + 1
    if rolledYear then
        self.yearCounter = self.yearCounter + 1
    end
    self.currentPeriod = newPeriod

    self:_fireTick("month", self:_crossed("month"))
    self:_settleIfServer("month")

    -- The year tick fires on the period wrap, as before, and also when the
    -- clock's year moved without a wrap (one message can cross several months).
    -- The year settle keeps the wrap test.
    local yearCrossed, yearFromClock = self:_crossed("year")
    if rolledYear or (yearFromClock and yearCrossed > 0) then
        self:_fireTick("year", yearCrossed)
    end
    if rolledYear then
        self:_settleIfServer("year")
    end

    -- Push the canonical counters to clients when NetworkSync is present.
    local ns = self:_getNetworkSync()
    if ns ~= nil and g_currentMission ~= nil and g_currentMission:getIsServer() then
        ns:markDirty(TimeGuard.LEDGER_MODULE)
    end
end

function TimeGuard:_settleIfServer(cadence)
    if g_currentMission == nil or not g_currentMission:getIsServer() then
        return
    end
    if self.enabled or self.onSince[cadence] then
        -- On now, or on at some time in the period that ends here: settle it.
        self.scheduler:settle(cadence)
    else
        -- Off for the whole period: a money accrual gives it up (its cursor moves,
        -- nothing is paid or charged). State ("simulation") settles as always.
        self.scheduler:advanceWithoutSettle(cadence)
        self.scheduler:settle(cadence, "simulation")
    end
    -- The next period starts on only if it starts on.
    self.onSince[cadence] = self.enabled
end

-- =========================================================
-- Crossed counts for tick subscribers (#11 part a)
-- =========================================================
-- A tick's ctx.boundariesCrossed is how far the game clock moved in the tick's
-- unit since that tick last fired on this peer, never the number of messages:
-- the engine sends one HOUR_CHANGED for several hours when one frame crosses
-- several hours. Forward only: a clock set back gives 0 and the highest index
-- seen is kept, so re-lived hours are not counted again. Per peer, not saved.
-- A days-per-month change needs no re-seed: the game applies it at a day change
-- and keeps currentMonotonicDay, currentPeriod and currentYear (seen in game);
-- only currentDay is re-mapped, and no count reads currentDay.

-- The clock's absolute index in a tick unit, or nil when the field is missing.
-- Hour: monotonic day * 24 + the hour of dayTime. dayTime wraps in the same step
-- that adds one to the monotonic day, while currentHour is set before the wrap
-- (it can read 29), so the hour comes from dayTime, not from currentHour.
function TimeGuard:_clockIndex(unit)
    local env = self:_env()
    if env == nil then return nil end
    if unit == "hour" then
        if env.currentMonotonicDay == nil or env.dayTime == nil then return nil end
        return env.currentMonotonicDay * 24 + math.floor(env.dayTime / HOUR_MS + HOUR_OFFSET)
    elseif unit == "day" then
        return env.currentMonotonicDay
    elseif unit == "month" then
        if env.currentYear == nil or env.currentPeriod == nil then return nil end
        return env.currentYear * PERIODS_PER_YEAR + (env.currentPeriod - 1)
    elseif unit == "year" then
        return env.currentYear
    end
    return nil
end

-- Count for one tick, computed once per message. Returns the count and whether
-- it came from the clock. When a field is missing, or on a client's first tick
-- (nothing seen yet), the count is 1, as before this count existed.
function TimeGuard:_crossed(unit)
    local now = self:_clockIndex(unit)
    if now == nil then
        return 1, false
    end
    local seen = self.seen[unit]
    if seen == nil then
        self.seen[unit] = now
        return 1, false
    end
    if now > seen then
        self.seen[unit] = now
        return now - seen, true
    end
    return 0, true
end

function TimeGuard:_seedCrossed()
    for unit in pairs(self.tickSubs) do
        self.seen[unit] = self:_clockIndex(unit)
    end
end

-- =========================================================
-- Counters + context (read by the scheduler and consumers)
-- =========================================================

---@param cadence string  "day" | "month" | "year"
---@return number|nil
function TimeGuard:getCounter(cadence)
    if cadence == "day" then
        local env = self:_env()
        return env and env.currentMonotonicDay or nil
    elseif cadence == "month" then
        return self.monthCounter
    elseif cadence == "year" then
        return self.yearCounter
    end
    return nil
end

function TimeGuard:getNormalizationFactor()
    return TimeGuard.REFERENCE_DAYS_PER_PERIOD / self.daysPerPeriod
end

-- Scale a CALENDAR-rated per-day rate so a whole month is burden-invariant.
-- Usage/event flows should NOT be normalized.
function TimeGuard:normalizePerDay(rate)
    if type(rate) ~= "number" then return rate end
    return rate * self:getNormalizationFactor()
end

function TimeGuard:_dayInPeriod()
    local env = self:_env()
    if env ~= nil and env.getDayInPeriodFromDay ~= nil and env.currentMonotonicDay ~= nil then
        local ok, v = pcall(env.getDayInPeriodFromDay, env, env.currentMonotonicDay)
        if ok and type(v) == "number" then return v end
    end
    return 1
end

-- Remaining fraction of the current period, for a prorated first settle.
function TimeGuard:getPeriodRemainingFraction(cadence)
    local env = self:_env()
    local dayTime = (env and env.dayTime) or 0
    local dayFrac = (DAY_MS - dayTime) / DAY_MS       -- fraction of the current day left
    if cadence == "day" then
        return math.max(0, math.min(1, dayFrac))
    elseif cadence == "month" then
        local dip = self:_dayInPeriod()               -- 1..daysPerPeriod
        local remaining = (self.daysPerPeriod - dip) + dayFrac
        return math.max(0, math.min(1, remaining / self.daysPerPeriod))
    elseif cadence == "year" then
        local monthsLeft = (PERIODS_PER_YEAR - self.currentPeriod) + self:getPeriodRemainingFraction("month")
        return math.max(0, math.min(1, monthsLeft / PERIODS_PER_YEAR))
    end
    return 1.0
end

function TimeGuard:getContext()
    local env = self:_env()
    return {
        period             = self.currentPeriod,
        year               = self.yearCounter,
        monthCounter       = self.monthCounter,
        monotonicDay       = (env and env.currentMonotonicDay) or 0,
        dayInPeriod        = self:_dayInPeriod(),
        daysPerPeriod      = self.daysPerPeriod,
        normalizationFactor = self:getNormalizationFactor(),
        synced             = self.synced,
    }
end

-- The context handed to a settle callback (a fresh table; settle adds fields).
function TimeGuard:buildSettleContext(cadence)
    local ctx = self:getContext()
    ctx.cadence = cadence
    return ctx
end

-- =========================================================
-- Tick subscriptions (display/read; all peers)
-- =========================================================

---@param event string    "hour" | "day" | "month" | "year"
---@param id string        stable subscriber id
---@param callback function callback(ctx)
function TimeGuard:subscribeTick(event, id, callback)
    if self.tickSubs[event] == nil then
        TGLogger.warning("subscribeTick: unknown event '%s'", tostring(event))
        return false
    end
    if type(id) ~= "string" or id == "" or type(callback) ~= "function" then
        TGLogger.warning("subscribeTick('%s'): needs a string id and a function", tostring(event))
        return false
    end
    if self.tickSubs[event][id] == nil then
        table.insert(self.tickSubOrder[event], id)
        table.sort(self.tickSubOrder[event])   -- deterministic fire order
    end
    self.tickSubs[event][id] = callback
    return true
end

function TimeGuard:unsubscribeTick(event, id)
    if self.tickSubs[event] ~= nil then
        self.tickSubs[event][id] = nil
    end
end

function TimeGuard:_fireTick(event, crossed)
    local subs = self.tickSubs[event]
    if subs == nil then return end
    local ctx = self:buildSettleContext(event)
    ctx.tickEvent = event
    ctx.boundariesCrossed = crossed or 1
    if event == "hour" then
        ctx.hourIndex = self:_clockIndex("hour")
    end
    for _, id in ipairs(self.tickSubOrder[event]) do
        local cb = subs[id]
        if cb ~= nil then
            local ok, err = pcall(cb, ctx)
            if not ok then
                TGLogger.error("tick subscriber '%s' (%s) failed: %s", id, event, tostring(err))
            end
        end
    end
end

-- =========================================================
-- Accrual API (delegates to the scheduler)
-- =========================================================

function TimeGuard:registerAccrual(id, spec)
    return self.scheduler:registerAccrual(id, spec)
end

function TimeGuard:unregisterAccrual(id)
    return self.scheduler:unregisterAccrual(id)
end

-- =========================================================
-- Bedrock binding (delegate-when-present, idempotent)
-- =========================================================

function TimeGuard:_getLedger()
    return (g_currentMission ~= nil and g_currentMission.stateLedger) or g_stateLedger
end

function TimeGuard:_getNetworkSync()
    return (g_currentMission ~= nil and g_currentMission.networkSync) or g_networkSync
end

function TimeGuard:_getSettingsHub()
    return (g_currentMission ~= nil and g_currentMission.settingsHub) or g_settingsHub
end

function TimeGuard:_bindBedrock()
    if self.bedrockBound then
        return
    end

    local ledger = self:_getLedger()
    if ledger ~= nil and not self.ledgerBound then
        ledger:registerModule(TimeGuard.LEDGER_MODULE, {
            serialize   = function() return self:_serializeState() end,
            deserialize = function(data)
                self:_restoreEnabled(data)
                self.scheduler:deserializeCursors(data)
                self.ledgerRestored = true
            end,
        })
        self.ledgerBound = true
    end

    local ns = self:_getNetworkSync()
    if ns ~= nil and not self.networkSyncBound then
        ns:registerModule(TimeGuard.LEDGER_MODULE, {
            channel      = "TimeGuard_Sync",
            onWriteState = function() return self:_onWriteContextState() end,
            onReadState  = function(arr) self:_onReadContextState(arr) end,
        })
        self.networkSyncBound = true
    end

    local hub = self:_getSettingsHub()
    if hub ~= nil and not self.settingsHubBound then
        hub:registerModule(TimeGuard.LEDGER_MODULE, {
            selfPersisted = true,   -- TimeGuard owns self.enabled; hub is a mirror
            read = function(key)    -- the hub shows the restored value, not the default
                if key == "enabled" then return self.enabled end
                return nil
            end,
            adminSettings = {
                { id = "enabled", type = "bool", default = true, adminOnly = true,
                  label = "Time Guard Enabled" },
            },
            onChange = function(key, value)
                if key == "enabled" then
                    self:_setEnabled(value ~= false)
                end
            end,
        })
        self.settingsHubBound = true
    end

    -- Only mark bound when ALL available services have been registered.
    -- If a service isn't available yet, keep retrying on next update tick.
    local allAvailable = (ledger ~= nil and self.ledgerBound)
                     and (ns ~= nil and self.networkSyncBound)
                     and (hub ~= nil and self.settingsHubBound)
    if allAvailable or (self.ledgerBound and self.networkSyncBound and self.settingsHubBound) then
        self.bedrockBound = true
    end
end

-- The saved table: the accrual cursors (id -> record), and OFF_KEY = { day, month, year }
-- while the switch is off. An older Time Guard reads it as an accrual with no
-- cursor, which it never saves or settles, so it can still read a save written by
-- this one.
function TimeGuard:_serializeState()
    local out = self.scheduler:serializeCursors()
    if not self.enabled then
        out[TimeGuard.OFF_KEY] = {
            day = self.onSince.day == true, month = self.onSince.month == true, year = self.onSince.year == true,
        }
    end
    return out
end

-- The one place the switch changes. Turning it on starts "on at some time" for
-- every cadence's current period.
function TimeGuard:_setEnabled(value)
    self.enabled = value == true
    if self.enabled then
        for _, c in ipairs(CADENCES) do self.onSince[c] = true end
    end
end

-- Only a saved "off" changes the value. No value (every old save) leaves the
-- default, which is on.
function TimeGuard:_restoreEnabled(data)
    -- The server owns the switch; a client's copy is never read (a client settles nothing).
    if g_currentMission == nil or not g_currentMission:getIsServer() then
        return
    end
    local off = type(data) == "table" and data[TimeGuard.OFF_KEY] or nil
    if type(off) == "table" then
        self.enabled = false
        for _, c in ipairs(CADENCES) do self.onSince[c] = off[c] == true end
    end
end

-- NetworkSync: server flattens the canonical counters; client applies them.
function TimeGuard:_onWriteContextState()
    return { self.monthCounter, self.yearCounter, self.currentPeriod, self.daysPerPeriod }
end

function TimeGuard:_onReadContextState(arr)
    if type(arr) ~= "table" or #arr < 4 then return end
    self.monthCounter  = arr[1] or self.monthCounter
    self.yearCounter   = arr[2] or self.yearCounter
    self.currentPeriod = arr[3] or self.currentPeriod
    self.daysPerPeriod = arr[4] or self.daysPerPeriod
    if self.daysPerPeriod < 1 then self.daysPerPeriod = 1 end
    self.synced = true
end

-- =========================================================
-- Own-file persistence fallback (only when StateLedger is absent)
-- =========================================================

function TimeGuard:_saveFilePath()
    if g_currentMission == nil or g_currentMission.missionInfo == nil
        or g_currentMission.missionInfo.savegameDirectory == nil then
        return nil
    end
    return g_currentMission.missionInfo.savegameDirectory .. "/" .. TimeGuard.SAVE_FILE
end

function TimeGuard:_saveOwnFile()
    local path = self:_saveFilePath()
    if path == nil then return end
    local xml = XMLFile.create("tg_CursorsXML", path, "timeGuard")
    if xml == nil then return end
    xml:setBool("timeGuard#enabled", self.enabled ~= false)
    for _, c in ipairs(CADENCES) do
        xml:setBool("timeGuard#onSince_" .. c, self.onSince[c] == true)
    end
    local cursors = self.scheduler:serializeCursors()
    local i = 0
    for id, rec in pairs(cursors) do
        local key = string.format("timeGuard.accrual(%d)", i)
        xml:setString(key .. "#id", id)
        xml:setInt(key .. "#cursor", math.floor(rec.cursor or 0))
        xml:setBool(key .. "#settledOnce", rec.settledOnce == true)
        if rec.firstProration ~= nil then
            xml:setFloat(key .. "#firstProration", rec.firstProration)
        end
        i = i + 1
    end
    xml:save()
    xml:delete()
end

function TimeGuard:_loadOwnFile()
    local path = self:_saveFilePath()
    if path == nil then return end
    local xml = XMLFile.loadIfExists("tg_CursorsXML", path, "timeGuard")
    if xml == nil then return end
    if g_currentMission ~= nil and g_currentMission:getIsServer() then
        self.enabled = xml:getBool("timeGuard#enabled", true)
        if not self.enabled then
            for _, c in ipairs(CADENCES) do
                self.onSince[c] = xml:getBool("timeGuard#onSince_" .. c, false)
            end
        end
    end
    local data = {}
    xml:iterate("timeGuard.accrual", function(_, key)
        local id = xml:getString(key .. "#id")
        if id ~= nil then
            data[id] = {
                cursor         = xml:getInt(key .. "#cursor", 0),
                settledOnce    = xml:getBool(key .. "#settledOnce", false),
                firstProration = xml:getFloat(key .. "#firstProration", nil),
            }
        end
    end)
    xml:delete()
    self.scheduler:deserializeCursors(data)
end

-- =========================================================
-- Console command (tgStatus)
-- =========================================================

function TimeGuard:consoleCommandStatus()
    local role = "unknown"
    if g_currentMission ~= nil then
        role = g_currentMission:getIsServer() and "server" or "client"
    end
    local lines = {}
    table.insert(lines, string.format("Time Guard: role=%s, enabled=%s, synced=%s, bedrock=%s",
        role, tostring(self.enabled), tostring(self.synced), tostring(self.bedrockBound)))
    table.insert(lines, string.format("  clock: year=%d period=%d/%d daysPerPeriod=%d monthCounter=%d monotonicDay=%s norm=%.3f",
        self.yearCounter, self.currentPeriod, PERIODS_PER_YEAR, self.daysPerPeriod,
        self.monthCounter, tostring(self:getCounter("day")), self:getNormalizationFactor()))
    table.insert(lines, string.format("  seen: hour=%s day=%s month=%s year=%s",
        tostring(self.seen.hour), tostring(self.seen.day), tostring(self.seen.month), tostring(self.seen.year)))
    for _, line in ipairs(self.scheduler:getStatusLines()) do
        table.insert(lines, line)
    end
    return table.concat(lines, "\n")
end
