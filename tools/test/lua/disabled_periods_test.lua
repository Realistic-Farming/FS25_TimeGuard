-- disabled_periods_test.lua
-- #11 part d (TG-T2, TG-T1): what "Time Guard Enabled = off" means.
--
-- A period in which it was off for ALL of it is not billed. A money accrual
-- (calendar, usage, event, declared by its mod) gives such a period up: its cursor
-- moves with the clock and its onSettle is not called. A period in which it was on
-- at any time settles as always, so a switch flipped at the boundary changes
-- nothing. A simulation accrual (crop, soil, herd state) settles on its normal
-- boundaries while off. The switch and the "on at some time" flags are saved with
-- the cursors (StateLedger table, or the own file when StateLedger is absent) and
-- the hub shows the restored value.
--
-- The rig drives the REAL TimeGuard through its engine entries (onDayChanged,
-- onPeriodChanged) and through the SettingsHub onChange that the admin toggle
-- uses; only the engine, the hub, the ledger and XMLFile are fakes.
--!load: src/Logger.lua, src/TimeGuardScheduler.lua, src/TimeGuard.lua

MessageType = MessageType or { HOUR_CHANGED = 1, DAY_CHANGED = 2, PERIOD_CHANGED = 3, PERIOD_LENGTH_CHANGED = 4 }

-- ---------------------------------------------------------------------------
-- Fakes
-- ---------------------------------------------------------------------------
local files = {}   -- path -> flat key table
local function newWriter(path)
  local kv = {}
  local w = {}
  function w:setString(k, v) kv[k] = v end
  function w:setInt(k, v) kv[k] = v end
  function w:setBool(k, v) kv[k] = v end
  function w:setFloat(k, v) kv[k] = v end
  function w:save() files[path] = kv end
  function w:delete() end
  return w
end
local function newReader(kv)
  local r = {}
  local function get(k, d) local v = kv[k]; if v == nil then return d end; return v end
  r.getString = function(_, k, d) return get(k, d) end
  r.getInt    = function(_, k, d) return get(k, d) end
  r.getBool   = function(_, k, d) return get(k, d) end
  r.getFloat  = function(_, k, d) return get(k, d) end
  r.delete = function() end
  r.iterate = function(_, base, fn)
    local i = 0
    while kv[string.format("%s(%d)#id", base, i)] ~= nil do
      fn(i, string.format("%s(%d)", base, i)); i = i + 1
    end
  end
  return r
end
XMLFile = {
  create = function(_, path, _root) return newWriter(path) end,
  loadIfExists = function(_, path) if files[path] == nil then return nil end; return newReader(files[path]) end,
}

local function newHub()
  local hub = { spec = nil }
  function hub:registerModule(_, spec) self.spec = spec; return true end
  return hub
end
local function newLedger()
  local l = { hooks = nil }
  function l:registerModule(_, hooks) self.hooks = hooks; return true end
  return l
end
local function newSync()
  return { registerModule = function() return true end, markDirty = function() end }
end

g_messageCenter.unsubscribeAll = g_messageCenter.unsubscribeAll or function() end

local env
local function newRig(opts)
  opts = opts or {}
  env = { currentMonotonicDay = opts.mono or 100, currentDay = opts.mono or 100, dayTime = 8 * 3600000,
          daysPerPeriod = 1, currentPeriod = opts.period or 3, currentYear = 1, currentHour = 8 }
  local isServer = opts.client ~= true
  g_currentMission = { environment = env, missionInfo = { savegameDirectory = "/save" },
                       getIsServer = function() return isServer end }
  g_stateLedger = opts.ledger
  g_networkSync = opts.ledger and newSync() or nil
  g_settingsHub = opts.ledger and (opts.hub or newHub()) or nil
  local tg = TimeGuard.new()
  tg:onMissionLoaded()
  return tg
end

-- One game day / one game month, through the engine entries.
local function day(tg, n)
  for _ = 1, n or 1 do
    env.currentMonotonicDay = env.currentMonotonicDay + 1
    env.currentDay = env.currentDay + 1
    tg:onDayChanged()
  end
end
local function month(tg, n)
  for _ = 1, n or 1 do
    env.currentPeriod = env.currentPeriod + 1
    if env.currentPeriod > 12 then env.currentPeriod = 1; env.currentYear = env.currentYear + 1 end
    tg:onPeriodChanged()
  end
end

local function accrual(tg, id, cadence, flow, opts)
  opts = opts or {}
  local rec = { calls = 0, crossed = 0, last = nil }
  tg:registerAccrual(id, {
    cadence = cadence, flowClass = flow, firstPeriodPolicy = opts.policy or "full",
    onSettle = function(ctx)
      rec.calls = rec.calls + 1
      rec.crossed = rec.crossed + ctx.boundariesCrossed
      rec.last = ctx
    end,
  })
  return rec
end

-- The admin toggle: the hub forwards the change to TimeGuard's onChange.
local function setEnabled(tg, hub, value)
  hub.spec.onChange("enabled", value)
end

local CLASSES = { "calendar", "usage", "event" }

-- "Mixed" period: the one that ends at the first boundary after the switch went
-- off. It was on for part of it, so it settles. Every later boundary while off
-- is an all-off period.

-- ---------------------------------------------------------------------------
-- A. Money flows give up a period that was off for all of it.
-- ---------------------------------------------------------------------------
for _, flow in ipairs(CLASSES) do
  -- month cadence
  do
    local hub = newHub()
    local tg = newRig({ ledger = newLedger(), hub = hub })
    local a = accrual(tg, "fee", "month", flow)
    month(tg)                                  -- seeds, settles the first period
    T.eq("A.month." .. flow .. ".firstSettle", a.crossed, 1)
    setEnabled(tg, hub, false)
    month(tg)                                  -- mixed period: settles
    T.eq("A.month." .. flow .. ".mixedSettles", a.crossed, 2)
    month(tg, 3)                               -- three all-off periods
    T.eq("A.month." .. flow .. ".offNoCall", a.calls, 2)
    setEnabled(tg, hub, true)
    month(tg)                                  -- first boundary while on
    T.eq("A.month." .. flow .. ".backBill", a.crossed, 3)       -- not 3 + 3
    T.eq("A.month." .. flow .. ".lastCrossed", a.last.boundariesCrossed, 1)
  end
  -- day cadence, one long skip while off
  do
    local hub = newHub()
    local tg = newRig({ ledger = newLedger(), hub = hub })
    local a = accrual(tg, "daily", "day", flow)
    day(tg)
    setEnabled(tg, hub, false)
    day(tg)                                    -- mixed
    day(tg, 40)
    setEnabled(tg, hub, true)
    day(tg)
    T.eq("A.day." .. flow .. ".total", a.crossed, 3)
  end
end

-- A year accrual.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub, period = 12 })
  local a = accrual(tg, "annual", "year", "calendar")
  month(tg)                                    -- 12 -> 1: year rolls, settles
  T.eq("A.year.first", a.crossed, 1)
  setEnabled(tg, hub, false)
  month(tg, 12)                                -- the mixed year
  month(tg, 24)                                -- two all-off years
  setEnabled(tg, hub, true)
  month(tg, 12)
  T.eq("A.year.noBackBill", a.crossed, 3)
end

-- ---------------------------------------------------------------------------
-- B. A simulation flow settles on its normal boundaries while off.
-- ---------------------------------------------------------------------------
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  local a = accrual(tg, "soil", "day", "simulation")
  day(tg)
  setEnabled(tg, hub, false)
  day(tg, 5)
  T.eq("B.settlesEachDay", a.calls, 1 + 5)
  T.eq("B.eachOne", a.last.boundariesCrossed, 1)
  setEnabled(tg, hub, true)
  day(tg)
  T.eq("B.afterOn", a.crossed, 7)
  T.eq("B.afterOnLast", a.last.boundariesCrossed, 1)
end

-- A skip of many days while off still settles the days it crossed.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  local a = accrual(tg, "soil", "day", "simulation")
  day(tg)
  setEnabled(tg, hub, false)
  day(tg)
  env.currentMonotonicDay = env.currentMonotonicDay + 9
  tg:onDayChanged()                            -- one message for 9 days
  T.eq("B.skip", a.last.boundariesCrossed, 9)
end

-- Both kinds in one tick: money gives up, simulation settles.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  local money = accrual(tg, "money", "day", "calendar")
  local sim = accrual(tg, "sim", "day", "simulation")
  day(tg)
  setEnabled(tg, hub, false)
  day(tg, 10)                                  -- 1 mixed + 9 all-off
  setEnabled(tg, hub, true)
  day(tg)
  T.eq("B2.money", money.crossed, 1 + 1 + 1)
  T.eq("B2.sim", sim.crossed, 12)
end

-- ---------------------------------------------------------------------------
-- C. Edges of the rule.
-- ---------------------------------------------------------------------------
-- C1: off and on inside one period changes nothing.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  local a = accrual(tg, "fee", "month", "calendar")
  month(tg)
  setEnabled(tg, hub, false); setEnabled(tg, hub, true)
  month(tg)
  T.eq("C1.sameAsAlwaysOn", a.crossed, 2)
end

-- C1b: a switch that is off at the boundary instant only does not skip the
-- period (the loophole of a flip across the boundary), and a flip to on once in a
-- period of off keeps billing that period.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  local a = accrual(tg, "fee", "month", "calendar")
  month(tg)                                    -- 1
  setEnabled(tg, hub, false)                   -- off just before the boundary
  month(tg)                                    -- boundary while off: the period was on
  T.eq("C1b.boundaryFlip", a.crossed, 2)
  month(tg)                                    -- an all-off period
  T.eq("C1b.allOff", a.crossed, 2)
  setEnabled(tg, hub, true); setEnabled(tg, hub, false)   -- on for a moment
  month(tg)
  T.eq("C1b.onForAMoment", a.crossed, 3)
end

-- C2: a boundary that passes while on is settled in full after an off span.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  local a = accrual(tg, "fee", "month", "calendar")
  month(tg)
  setEnabled(tg, hub, false); month(tg, 3); setEnabled(tg, hub, true)
  month(tg, 2)
  T.eq("C2.twoMoreOn", a.crossed, 1 + 1 + 2)
end

-- C3: an accrual with no cursor yet stays unseeded in an all-off period.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  setEnabled(tg, hub, false)
  month(tg)                                    -- the mixed period
  local a = accrual(tg, "late", "month", "calendar")
  month(tg, 2)                                 -- all off
  T.eq("C3.noCursorWhileOff", tg.scheduler.accruals.late.cursor, nil)
  T.eq("C3.noCall", a.calls, 0)
  setEnabled(tg, hub, true)
  month(tg)
  T.eq("C3.seededByNormalRule", a.crossed, 1)   -- "full" policy: first boundary settles one period
end

-- C4: a cursor seeded with a proration, then an all-off period passes: the next
-- settle is a full period, not the prorated first one.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  setEnabled(tg, hub, false)
  month(tg)                                    -- the mixed period
  env.dayTime = 12 * 3600000
  local a = accrual(tg, "fee", "month", "calendar", { policy = "prorate" })
  tg.scheduler:_seedCursor(tg.scheduler.accruals.fee, tg.monthCounter)   -- cursor = now - 1, proration 0.5
  T.ok("C4.proration seeded", tg.scheduler.accruals.fee.firstProration ~= nil
        and tg.scheduler.accruals.fee.firstProration < 1)
  month(tg)                                    -- that period passes all off
  T.eq("C4.notCalled", a.calls, 0)
  setEnabled(tg, hub, true)
  month(tg)
  T.eq("C4.called", a.calls, 1)
  T.eq("C4.fullPeriod", a.last.proration, 1.0)
  T.eq("C4.notFirst", a.last.isFirstSettle, false)
  T.eq("C4.oneBoundary", a.last.boundariesCrossed, 1)
end

-- C5: a placeholder (cursor restored, mod not loaded) is not moved.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  tg.scheduler:deserializeCursors({ gone = { cursor = 1, settledOnce = true } })   -- cadence "day"
  setEnabled(tg, hub, false)
  day(tg, 4)
  T.eq("C5.placeholderStays", tg.scheduler.accruals.gone.cursor, 1)
end

-- C6: a client never moves a cursor (the server settles).
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub, client = true })
  local a = accrual(tg, "fee", "month", "calendar")
  tg.scheduler.accruals.fee.cursor = 0
  setEnabled(tg, hub, false)
  month(tg, 3)
  T.eq("C6.clientCursor", tg.scheduler.accruals.fee.cursor, 0)
  T.eq("C6.clientNoCall", a.calls, 0)
end

-- C7: a failed settle while on still retries (unchanged rule).
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  local fail, calls = true, 0
  tg:registerAccrual("flaky", { cadence = "month", flowClass = "calendar", firstPeriodPolicy = "full",
    onSettle = function() calls = calls + 1; if fail then error("boom") end end })
  month(tg)                                     -- fails, cursor stays
  fail = false
  month(tg)                                     -- retried: settles 2 periods
  T.eq("C7.retry", calls, 2)
end

-- C7b: an accrual whose last settle failed keeps its cursor in an all-off period
-- (the money it still owes is not given up); one that settled is given up.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  local fail = false
  tg:registerAccrual("flaky", { cadence = "month", flowClass = "calendar", firstPeriodPolicy = "full",
    onSettle = function() if fail then error("boom") end end })
  accrual(tg, "good", "month", "calendar")
  month(tg)                                     -- both settle
  local owedFrom = tg.scheduler.accruals.flaky.cursor
  fail = true
  month(tg)                                     -- flaky fails, good settles
  setEnabled(tg, hub, false)
  month(tg)                                     -- mixed period: flaky fails again
  month(tg)                                     -- all off
  T.eq("C7b.failedKeepsCursor", tg.scheduler.accruals.flaky.cursor, owedFrom)
  T.eq("C7b.goodGivenUp", tg.scheduler.accruals.good.cursor, tg.monthCounter)
  fail = false
  setEnabled(tg, hub, true)
  month(tg)
  T.eq("C7b.retried", tg.scheduler.accruals.flaky.cursor, tg.monthCounter)
  -- after the retry worked, the next all-off period gives it up like any other
  setEnabled(tg, hub, false)
  month(tg, 2)
  T.eq("C7b.givenUpAfterRetry", tg.scheduler.accruals.flaky.cursor, tg.monthCounter)
end

-- C8: reserved ids cannot be accruals.
do
  local tg = newRig({ ledger = newLedger() })
  T.eq("C8.reservedOff", tg:registerAccrual("__off", { cadence = "day", onSettle = function() end }), false)
  T.eq("C8.reservedPrefix", tg:registerAccrual("__x", { cadence = "day", onSettle = function() end }), false)
  T.eq("C8.ordinary", tg:registerAccrual("ok_id", { cadence = "day", onSettle = function() end }), true)
  tg.scheduler:deserializeCursors({ __off = { cursor = 3 } })
  T.eq("C8.noPlaceholder", tg.scheduler.accruals["__off"], nil)
end

-- C9: only a class the mod declared is given up; a defaulted one is not.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  local crossed = 0
  tg:registerAccrual("undeclared", { cadence = "month", firstPeriodPolicy = "full",
    onSettle = function(ctx) crossed = crossed + ctx.boundariesCrossed end })
  local typo = 0
  tg:registerAccrual("typo", { cadence = "month", flowClass = "money", firstPeriodPolicy = "full",
    onSettle = function(ctx) typo = typo + ctx.boundariesCrossed end })
  month(tg)
  setEnabled(tg, hub, false)
  month(tg, 4)                                  -- 1 mixed + 3 all-off
  T.eq("C9.undeclaredKeepsCursor", tg.scheduler.accruals.undeclared.cursor, tg.monthCounter - 3)
  setEnabled(tg, hub, true)
  month(tg)
  T.eq("C9.catchesUp", crossed, 1 + 1 + 4)      -- first, mixed, then the 3 + 1
  T.eq("C9.typoCatchesUp", typo, 1 + 1 + 4)
end

-- ---------------------------------------------------------------------------
-- D. The switch is saved (StateLedger table).
-- ---------------------------------------------------------------------------
do
  local ledger, hub = newLedger(), newHub()
  local tg = newRig({ ledger = ledger, hub = hub })
  accrual(tg, "fee", "month", "calendar")
  month(tg)
  T.eq("D.on.noKey", ledger.hooks.serialize()["__off"], nil)
  T.ok("D.on.cursor saved", type(ledger.hooks.serialize().fee) == "table")
  setEnabled(tg, hub, false)
  local saved = ledger.hooks.serialize()
  T.ok("D.off.key", type(saved["__off"]) == "table")
  T.eq("D.off.mixedFlag", saved["__off"].month, true)        -- on since the last month boundary
  T.ok("D.off.cursor kept", type(saved.fee) == "table")
  month(tg)                                                  -- the mixed period ends
  T.eq("D.off.flagAfterBoundary", ledger.hooks.serialize()["__off"].month, false)
  saved = ledger.hooks.serialize()

  -- a new session reads it: still off, the hub shows off, cursors restored
  local ledger2, hub2 = newLedger(), newHub()
  local tg2 = newRig({ ledger = ledger2, hub = hub2 })
  ledger2.hooks.deserialize(saved)
  T.eq("D.reload.enabled", tg2.enabled, false)
  T.eq("D.reload.hubShows", hub2.spec.read("enabled"), false)
  T.eq("D.reload.cursor", tg2.scheduler.accruals.fee.cursor, saved.fee.cursor)
  T.eq("D.reload.flag", tg2.onSince.month, false)
  T.ok("D.reload.reservedNotAccrual", tg2.scheduler.accruals["__off"] == nil)
  local b = accrual(tg2, "fee", "month", "calendar")
  month(tg2, 4)
  T.eq("D.reload.stillNoBill", b.calls, 0)                   -- all-off periods after the reload
  -- turn it on: only the boundaries while on count
  hub2.spec.onChange("enabled", true)
  month(tg2)
  T.eq("D.reload.afterOn", b.crossed, 1)

  -- the flag survives: saved while the period was part on, restored, settles
  local ledger3, hub3 = newLedger(), newHub()
  local tg3 = newRig({ ledger = ledger3, hub = hub3 })
  local mixed = { __off = { day = true, month = true, year = true } }
  ledger3.hooks.deserialize(mixed)
  local c = accrual(tg3, "fee", "month", "calendar")
  month(tg3)
  T.eq("D.reload.mixedSettles", c.calls, 1)

  -- old save (no key), a save with no block at all, a save of the old shape
  for name, data in pairs({ noKey = { fee = saved.fee }, nilData = false, empty = {} }) do
    local l, h = newLedger(), newHub()
    local t = newRig({ ledger = l, hub = h })
    l.hooks.deserialize(data or nil)
    T.eq("D.old." .. name, t.enabled, true)
  end
  -- an older reader of a new payload skips the reserved key's table or reads it as a placeholder with no cursor
  do
    local sched = TimeGuardScheduler.new({ getCounter = function() return 1 end })
    sched:deserializeCursors(saved)
    T.ok("D.olderReader.cursor", sched.accruals.fee ~= nil)
  end
end

-- D1b: a client does not take the switch from the ledger.
do
  local l, h = newLedger(), newHub()
  local t = newRig({ ledger = l, hub = h, client = true })
  l.hooks.deserialize({ __off = { day = false, month = false, year = false } })
  T.eq("D1b.client", t.enabled, true)
end

-- D2: the hub shows the live value (read) and takes a change.
do
  local hub = newHub()
  newRig({ ledger = newLedger(), hub = hub })
  T.eq("D2.default", hub.spec.read("enabled"), true)
  hub.spec.onChange("enabled", false)
  T.eq("D2.live", hub.spec.read("enabled"), false)
  T.eq("D2.otherKey", hub.spec.read("other"), nil)
  T.eq("D2.selfPersisted", hub.spec.selfPersisted, true)
end

-- D3: leaving a save and loading another: the switch does not carry over.
do
  local hub = newHub()
  local tg = newRig({ ledger = newLedger(), hub = hub })
  hub.spec.onChange("enabled", false)
  month(tg)
  tg:onMissionDelete()
  T.eq("D3.reset", tg.enabled, true)
  T.eq("D3.flags", tg.onSince.month, true)
end

-- ---------------------------------------------------------------------------
-- E. The switch is saved (own file, no StateLedger).
-- ---------------------------------------------------------------------------
do
  files = {}
  local tg = newRig({})
  accrual(tg, "fee", "month", "calendar")
  month(tg)
  tg:_setEnabled(false)
  month(tg)                                     -- the mixed period ends: flag false
  tg:save()
  local f = files["/save/" .. TimeGuard.SAVE_FILE]
  T.eq("E.file.enabled", f["timeGuard#enabled"], false)
  T.eq("E.file.flag", f["timeGuard#onSince_month"], false)
  local tg2 = newRig({})
  T.eq("E.reload.enabled", tg2.enabled, false)
  T.eq("E.reload.flag", tg2.onSince.month, false)
  T.ok("E.reload.cursor", tg2.scheduler.accruals.fee ~= nil and tg2.scheduler.accruals.fee.cursor ~= nil)
  -- on: written as on, read as on
  tg2:_setEnabled(true)
  tg2:save()
  local tg3 = newRig({})
  T.eq("E.on.roundTrip", tg3.enabled, true)
  -- a file with no attribute (written by the old version) reads as on
  files["/save/" .. TimeGuard.SAVE_FILE]["timeGuard#enabled"] = nil
  local tg4 = newRig({})
  T.eq("E.oldFile", tg4.enabled, true)
  -- no file at all
  files = {}
  T.eq("E.noFile", newRig({}).enabled, true)
  -- a client does not take the value from a file
  files["/save/" .. TimeGuard.SAVE_FILE] = { ["timeGuard#enabled"] = false }
  T.eq("E.client", newRig({ client = true }).enabled, true)
end
