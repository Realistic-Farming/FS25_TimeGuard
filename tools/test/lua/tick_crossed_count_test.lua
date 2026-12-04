-- tick_crossed_count_test.lua
-- #11 part a: every tick context carries boundariesCrossed, the number of hours
-- (days, months, years) the game clock moved since that tick last fired on this
-- peer. It is read from the clock, never from the number of engine messages:
-- the engine sends one HOUR_CHANGED for several hours when one frame crosses
-- several hours (seen in game at 200000x and 1000000x).
--
-- The hour index is monoDay * 24 + floor(dayTime / 3600000 + 0.0001). The
-- 0.0001 h offset is the engine's own: it sets currentHour (and sends
-- HOUR_CHANGED) up to 360 game ms before the hour mark.
--!load: src/Logger.lua, src/TimeGuardScheduler.lua, src/TimeGuard.lua

local HOUR = 3600000
local DAY = 24 * HOUR

MessageType = MessageType or { HOUR_CHANGED = 1, DAY_CHANGED = 2, PERIOD_CHANGED = 3, PERIOD_LENGTH_CHANGED = 4 }

-- ---------------------------------------------------------------------------
-- A model of the engine clock (Environment:update as the decompiled script
-- shows it): one frame adds its game ms to dayTime, then currentHour is set
-- from the UNWRAPPED dayTime with the +0.0001 h offset (HOUR_CHANGED when it
-- changes), then dayTime wraps by at most one day and the day counters move
-- (DAY_CHANGED; PERIOD_CHANGED when the day starts a new period).
-- ---------------------------------------------------------------------------
local Engine = {}
Engine.__index = Engine

function Engine.new(opts)
  opts = opts or {}
  local env = {
    currentMonotonicDay = opts.mono or 5,
    currentDay = opts.mono or 5,
    dayTime = opts.dayTime or 8 * HOUR,
    daysPerPeriod = opts.dpp or 1,
    currentPeriod = opts.period or 3,
    currentYear = opts.year or 1,
  }
  env.currentHour = math.floor(env.dayTime / HOUR + 0.0001)
  local self = setmetatable({ env = env, tg = nil, log = {} }, Engine)
  return self
end

function Engine:send(kind)
  self.log[#self.log + 1] = kind
  local tg = self.tg
  if tg == nil then return end
  if kind == "HOUR" then tg:onHourChanged()
  elseif kind == "DAY" then tg:onDayChanged()
  elseif kind == "PERIOD" then tg:onPeriodChanged()
  end -- PERIOD_LENGTH: TimeGuard does not subscribe; the message is only logged
end

function Engine:frame(ms)
  local e = self.env
  e.dayTime = e.dayTime + ms
  local h = math.floor(e.dayTime / HOUR + 0.0001)
  if h ~= e.currentHour then
    e.currentHour = h
    if e.currentHour == 24 then e.currentHour = 0 end
    self:send("HOUR")
  end
  if e.dayTime > DAY then
    e.dayTime = e.dayTime - DAY
    e.currentDay = e.currentDay + 1
    e.currentMonotonicDay = e.currentMonotonicDay + 1
    self:send("DAY")
    if (e.currentMonotonicDay - 1) % e.daysPerPeriod == 0 then
      e.currentPeriod = e.currentPeriod + 1
      if e.currentPeriod > 12 then e.currentPeriod = 1; e.currentYear = e.currentYear + 1 end
      self:send("PERIOD")
    end
  end
end

-- Run frames of `frameMs` real ms at `scale` until `gameMs` of game time passed.
function Engine:run(gameMs, frameMs, scale)
  local step = frameMs * scale
  local done = 0
  while done + step <= gameMs + 1e-6 do
    self:frame(step); done = done + step
  end
  if gameMs - done > 1e-6 then self:frame(gameMs - done) end
end

-- ---------------------------------------------------------------------------
-- A TimeGuard on top of the engine model, with recording tick subscribers.
-- ---------------------------------------------------------------------------
local function newRig(opts)
  opts = opts or {}
  local eng = Engine.new(opts)
  local isServer = opts.client ~= true
  g_currentMission = {
    environment = eng.env,
    missionInfo = {},
    getIsServer = function() return isServer end,
  }
  g_stateLedger, g_networkSync, g_settingsHub = nil, nil, nil
  local tg = TimeGuard.new()
  tg:onMissionLoaded()
  eng.tg = tg
  local rec = { hour = {}, day = {}, month = {}, year = {}, ctx = {} }
  for _, ev in ipairs({ "hour", "day", "month", "year" }) do
    tg:subscribeTick(ev, "rec", function(ctx)
      rec[ev][#rec[ev] + 1] = ctx.boundariesCrossed
      rec.ctx[ev] = ctx
    end)
  end
  return eng, tg, rec
end

local function sum(t) local s = 0; for _, v in ipairs(t) do s = s + v end; return s end
local function count(t, pred) local n = 0; for _, v in ipairs(t) do if pred(v) then n = n + 1 end end; return n end
local function join(t) local o = {}; for i, v in ipairs(t) do o[i] = tostring(v) end; return table.concat(o, ",") end

-- AC 1: normal hours, one at a time: 24 ticks, each 1.
do
  local eng, _, rec = newRig({ dayTime = 8 * HOUR + 7 })
  for _ = 1, 24 do eng:frame(HOUR) end
  T.eq("ac1.ticks", #rec.hour, 24)
  T.eq("ac1.allOne", count(rec.hour, function(v) return v == 1 end), 24)
  T.eq("ac1.dayTickCount", rec.day[1], 1)
end

-- AC 2: replay of the logged 1000000x run (readings of currentHour and monoDay
-- at each HOUR message). Arithmetic only: the log has no dayTime, so dayTime is
-- rebuilt from currentHour % 24. It checks the code, not the engine.
do
  local eng, tg, rec = newRig({ mono = 8, dayTime = 6 * HOUR + 1000 })
  local e = eng.env
  local readings = { {15,8}, {29,9}, {23,9}, {36,10}, {31,11}, {0,12}, {17,12}, {32,13}, {26,14} }
  for _, r in ipairs(readings) do
    e.currentHour, e.currentMonotonicDay = r[1], r[2]
    e.dayTime = (r[1] % 24) * HOUR + 1000
    tg:onHourChanged()
  end
  T.eq("ac2.counts", join(rec.hour), "9,14,18,13,19,17,17,15,18")
  T.eq("ac2.sum", sum(rec.hour), 140)
end

-- AC 3: currentHour = 29 at monoDay 9 (the day already moved, dayTime 5 h),
-- after a tick at 23:00 of day 8, gives 6, not 30.
do
  local eng, tg, rec = newRig({ mono = 8, dayTime = 23 * HOUR + 1000 })
  local e = eng.env
  e.currentHour, e.currentMonotonicDay, e.dayTime = 29, 9, 5 * HOUR + 1000
  tg:onHourChanged()
  T.eq("ac3.count", rec.hour[1], 6)
end

-- AC 3b: the engine says 10 at 359 game ms before the 10:00 mark. That tick gives
-- 1, and the frame that reaches the mark gives nothing extra.
do
  local eng, tg, rec = newRig({ dayTime = 9 * HOUR + 30 * 60000 })
  local e = eng.env
  e.dayTime = 10 * HOUR - 359; e.currentHour = 10
  tg:onHourChanged()
  T.eq("ac3b.early", rec.hour[1], 1)
  e.dayTime = 10 * HOUR + 1
  tg:onHourChanged()  -- a stray message at the mark
  T.eq("ac3b.atMark", rec.hour[2], 0)
  T.eq("ac3b.total", sum(rec.hour), 1)
end

-- AC 4: rewind 10:00 -> 08:00 the same day gives 0; the re-lived 09:00 and 10:00
-- give 0; 11:00 gives 1. Never more hours than the clock moved forward.
do
  local eng, tg, rec = newRig({ dayTime = 9 * HOUR + 1000 })
  local e = eng.env
  eng:frame(HOUR)                          -- 10:00, count 1
  e.dayTime = 8 * HOUR + 1000; e.currentHour = 8
  tg:onHourChanged()                       -- rewind message: 0
  eng:frame(HOUR); eng:frame(HOUR)          -- 09:00, 10:00: 0, 0
  eng:frame(HOUR)                          -- 11:00: 1
  T.eq("ac4.counts", join(rec.hour), "1,0,0,0,1")
  T.eq("ac4.hourIndexMonotone", rec.ctx.hour.hourIndex, 5 * 24 + 11)
end

-- AC 5: one frame adds 50 h from 10:00: one wrap (dayTime left at 36 h, the day
-- moved once), the tick gives 50 at once; the next frame's wrap gives 0 more.
do
  local eng, _, rec = newRig({ mono = 5, dayTime = 10 * HOUR + 1000 })
  eng:frame(50 * HOUR)
  T.eq("ac5.firstTick", rec.hour[1], 50)
  T.eq("ac5.dayAfterOneWrap", eng.env.currentMonotonicDay, 6)
  eng:frame(1000)                           -- wraps again, no new hour
  T.eq("ac5.totalHours", sum(rec.hour), 50)
  T.eq("ac5.days", sum(rec.day), 2)
end

-- AC 6 (observed in game): the game applies a new days-per-month at the next day
-- change and sends DAY, PERIOD_LENGTH_CHANGED, PERIOD in that one frame. It re-maps
-- currentDay but keeps the monotonic day, the period and the year. Every tick
-- in that frame counts 1, and the month is not lost.
do
  local eng, tg, rec = newRig({ mono = 6, dayTime = 23 * HOUR + 30 * 60000, period = 6, year = 1, dpp = 1 })
  local e = eng.env
  e.dayTime = DAY + 1000
  e.currentHour = 0
  eng:send("HOUR")
  e.dayTime = 1000; e.currentMonotonicDay = 7; e.currentDay = 19; e.daysPerPeriod = 3; e.currentPeriod = 7
  eng:send("DAY"); eng:send("PERIOD_LENGTH"); eng:send("PERIOD")
  T.eq("ac6obs.hour", join(rec.hour), "1")
  T.eq("ac6obs.day", join(rec.day), "1")
  T.eq("ac6obs.month", join(rec.month), "1")
  T.eq("ac6obs.noYear", #rec.year, 0)
  eng:frame(HOUR)
  T.eq("ac6obs.nextHour", rec.hour[2], 1)
end

-- AC 6b: a rewind, then a days-per-month change: the re-lived hours are not
-- counted again.
do
  local eng, tg, rec = newRig({ dayTime = 9 * HOUR + 1000 })
  local e = eng.env
  eng:frame(HOUR); eng:frame(HOUR)          -- 10:00, 11:00
  e.dayTime = 8 * HOUR + 1000; e.currentHour = 8
  e.daysPerPeriod = 3
  eng:send("PERIOD_LENGTH")
  eng:frame(HOUR); eng:frame(HOUR); eng:frame(HOUR); eng:frame(HOUR)  -- 9, 10, 11, 12
  T.eq("ac6b.counts", join(rec.hour), "1,1,0,0,0,1")
end

-- AC 7: a day jump of 3 gives 3. One PERIOD_CHANGED across 13 months (period 5 of
-- year 1 to period 6 of year 2) gives month count 13 and fires the year tick, count 1.
do
  local eng, tg, rec = newRig({ mono = 5, period = 5, year = 1 })
  local e = eng.env
  e.currentMonotonicDay = 8
  tg:onDayChanged()
  T.eq("ac7.dayJump", rec.day[1], 3)
  e.currentPeriod, e.currentYear = 6, 2
  tg:onPeriodChanged()
  T.eq("ac7.month13", rec.month[1], 13)
  T.eq("ac7.yearFired", #rec.year, 1)
  T.eq("ac7.yearCount", rec.year[1], 1)
  -- and the year tick does NOT fire on a plain month step
  e.currentPeriod = 7
  tg:onPeriodChanged()
  T.eq("ac7.noYearOnPlainMonth", #rec.year, 1)
  T.eq("ac7.plainMonth", rec.month[2], 1)
end

-- AC 7c: a PERIOD message that wraps the period without a clock year change
-- (a period set back) still fires the year tick, as before, with count 0.
do
  local eng, tg, rec = newRig({ period = 6, year = 2 })
  local e = eng.env
  e.currentPeriod = 3
  tg:onPeriodChanged()
  T.eq("ac7c.yearFired", #rec.year, 1)
  T.eq("ac7c.yearCount", rec.year[1], 0)
  T.eq("ac7c.monthCount", rec.month[1], 0)
end

-- AC 7b: an ordinary year wrap (period 12 -> 1) fires the year tick with count 1.
do
  local eng, tg, rec = newRig({ period = 12, year = 3 })
  local e = eng.env
  e.currentPeriod, e.currentYear = 1, 4
  tg:onPeriodChanged()
  T.eq("ac7b.month", rec.month[1], 1)
  T.eq("ac7b.year", rec.year[1], 1)
end

-- AC 8: ctx.cadence is the tick's own event; the other fields are unchanged.
do
  local eng, tg, rec = newRig({ dayTime = 23 * HOUR + 30 * 60000, dpp = 1 })
  eng:frame(HOUR)                           -- 00:00, DAY, PERIOD
  T.eq("ac8.hourCadence", rec.ctx.hour.cadence, "hour")
  T.eq("ac8.dayCadence", rec.ctx.day.cadence, "day")
  T.eq("ac8.monthCadence", rec.ctx.month.cadence, "month")
  T.eq("ac8.tickEvent", rec.ctx.hour.tickEvent, "hour")
  T.eq("ac8.hourIndex", rec.ctx.hour.hourIndex, 6 * 24)
  T.eq("ac8.monotonicDay", rec.ctx.day.monotonicDay, 6)
  T.eq("ac8.daysPerPeriod", rec.ctx.day.daysPerPeriod, 1)
  T.ok("ac8.noCountInGetContext", tg:getContext().boundariesCrossed == nil, "getContext must not carry a tick count")
end

-- AC 8b: getContext(), buildSettleContext() and a settle between two hour ticks
-- do not change the next tick's count.
do
  local eng, tg, rec = newRig({ dayTime = 9 * HOUR + 1000 })
  eng:frame(HOUR)
  tg:getContext(); tg:buildSettleContext("day"); tg:getContext()
  tg.scheduler:settle("day")
  eng:frame(HOUR)
  T.eq("ac8b.counts", join(rec.hour), "1,1")
end

-- AC 11: the engine model with unaligned frames of 16.67 ms at 1x, 30x and 120x,
-- start 08:00:00.007, 48 game hours: one tick of 1 per hour, sum 48, nothing
-- above 1. Without the +0.0001 offset the index lags the message and gives 0
-- then 2.
-- The model also repeats HOUR_CHANGED in the last 360 game ms before midnight:
-- the offset makes the hour 24, the engine stores it as 0, and the next frame
-- that is still before midnight reads 24 again. Those repeats must give 0.
for _, scale in ipairs({ 1, 30, 120 }) do
  local eng, _, rec = newRig({ dayTime = 8 * HOUR + 7 })
  local hours = (scale == 1) and 18 or 48    -- 1x: 18 hours (through midnight) keeps the test fast
  eng:run(hours * HOUR, 16.67, scale)
  T.eq("ac11.x" .. scale .. ".ones", count(rec.hour, function(v) return v == 1 end), hours)
  T.eq("ac11.x" .. scale .. ".aboveOne", count(rec.hour, function(v) return v > 1 end), 0)
  T.eq("ac11.x" .. scale .. ".sum", sum(rec.hour), hours)
end

-- The repeated midnight message at 1x (the model): several HOUR messages for the
-- one 00:00 hour, and the count is 1 in total.
do
  local eng, _, rec = newRig({ dayTime = 23 * HOUR + 59 * 60000 })
  eng:run(2 * 60000, 16.67, 1)               -- 23:59 to 00:01
  T.ok("midnight.repeats", #eng.log > 2, "engine messages " .. table.concat(eng.log, ","))
  T.eq("midnight.sum", sum(rec.hour), 1)
  T.eq("midnight.day", sum(rec.day), 1)
end

-- AC 11b: long frames (one message for several hours) over 10 days: the sum is the
-- clock hours and no count is negative.
do
  local eng, _, rec = newRig({ dayTime = 8 * HOUR + 7 })
  local start = eng.env.currentMonotonicDay * 24 + 8
  eng:run(240 * HOUR, 16.67, 1000000)
  local e = eng.env
  local now = e.currentMonotonicDay * 24 + math.floor(e.dayTime / HOUR + 0.0001)
  T.eq("ac11b.sum", sum(rec.hour), now - start)
  T.eq("ac11b.noNegative", count(rec.hour, function(v) return v < 0 end), 0)
  T.ok("ac11b.someMulti", count(rec.hour, function(v) return v > 1 end) > 0, "expected multi-hour ticks")
  T.eq("ac11b.days", sum(rec.day), 10)
end

-- AC 13: a client. Its environment at load is stale; by its first tick the
-- server has moved its clock 5 h ahead. The first tick gives 1, then 1 per hour.
do
  local eng, tg, rec = newRig({ client = true, dayTime = 8 * HOUR + 1000 })
  local e = eng.env
  e.dayTime = 13 * HOUR + 30 * 60000; e.currentHour = 13   -- the server's correction
  eng:frame(HOUR)                                            -- 14:30 -> tick
  eng:frame(HOUR)
  T.eq("ac13.counts", join(rec.hour), "1,1")
end

-- AC 13b: a client's first PERIOD message that does not wrap the year must not
-- fire the year tick (nothing seen yet is not a year crossed).
do
  local eng, tg, rec = newRig({ client = true, period = 4, year = 2 })
  local e = eng.env
  e.currentPeriod = 5
  tg:onPeriodChanged()
  T.eq("ac13b.month", rec.month[1], 1)
  T.eq("ac13b.noYear", #rec.year, 0)
  e.currentPeriod, e.currentYear = 6, 2
  tg:onPeriodChanged()
  T.eq("ac13b.noYearLater", #rec.year, 0)
end

-- Late subscriber: a subscriber added after load gets the tick's count, not a count
-- from load time or from its subscribe time.
do
  local eng, tg, rec = newRig({ dayTime = 8 * HOUR + 1000 })
  eng:frame(HOUR); eng:frame(HOUR)
  local late = {}
  tg:subscribeTick("hour", "late", function(ctx) late[#late + 1] = ctx.boundariesCrossed end)
  eng:frame(HOUR)
  T.eq("late.count", late[1], 1)
end

-- Missing environment fields: the count is 1 (the behaviour before this change).
do
  local eng, tg, rec = newRig({})
  local e = eng.env
  e.dayTime = nil
  tg:onHourChanged()
  e.currentYear = nil
  tg:onPeriodChanged()
  T.eq("nil.hour", rec.hour[1], 1)
  T.eq("nil.month", rec.month[1], 1)
end

-- Reload: the count is not saved. A new TimeGuard after a load seeds from the
-- clock and gives 1 at the next hour, never a replay of the hours before the load.
do
  local eng, tg, rec = newRig({ dayTime = 8 * HOUR + 1000 })
  eng:frame(HOUR)
  eng.env.dayTime = eng.env.dayTime + 20 * HOUR   -- time passes with no TimeGuard
  local eng2Tg = TimeGuard.new(); eng2Tg:onMissionLoaded(); eng.tg = eng2Tg
  local got = {}
  eng2Tg:subscribeTick("hour", "r", function(ctx) got[#got + 1] = ctx.boundariesCrossed end)
  eng:frame(HOUR)
  T.eq("reload.firstTick", got[1], 1)
end

-- tgStatus shows the seen values.
do
  local _, tg = newRig({ dayTime = 8 * HOUR + 1000 })
  local s = tg:consoleCommandStatus()
  T.ok("status.seen", s:find("seen:", 1, true) ~= nil and s:find("hour=" .. (5 * 24 + 8), 1, true) ~= nil, s)
end
