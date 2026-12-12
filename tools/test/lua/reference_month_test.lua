-- reference_month_test.lua
-- #11 (decided 2026-12-10): the suite's reference month length is 15 days, the
-- length that the Soil leaching rule and the Seasonal Crop Stress drought rate
-- already use. normalizePerDay(rate) = rate * REFERENCE_DAYS_PER_PERIOD / daysPerPeriod,
-- so a whole month (daysPerPeriod days of the scaled rate) always weighs
-- 15 days of the rate. Before: 30. Every row goes through the real TimeGuard.
--!load: src/Logger.lua, src/TimeGuardScheduler.lua, src/TimeGuard.lua

local HOUR = 3600000

MessageType = MessageType or { HOUR_CHANGED = 1, DAY_CHANGED = 2, PERIOD_CHANGED = 3, PERIOD_LENGTH_CHANGED = 4 }

local function newTG(dpp, client)
  local isServer = client ~= true
  g_currentMission = {
    environment = {
      currentMonotonicDay = 5, currentDay = 5, dayTime = 8 * HOUR, currentHour = 8,
      daysPerPeriod = dpp, currentPeriod = 3, currentYear = 1,
    },
    missionInfo = {},
    getIsServer = function() return isServer end,
  }
  g_stateLedger, g_networkSync, g_settingsHub = nil, nil, nil
  local tg = TimeGuard.new()
  tg:onMissionLoaded()
  return tg
end

local function near(a, b) return math.abs(a - b) < 1e-9 end

-- AC 1: the constant itself.
T.eq("ac1.constant", TimeGuard.REFERENCE_DAYS_PER_PERIOD, 15)

-- AC 2: the factor and a scaled rate at 1, 3, 15 and 28 days per month.
for _, row in ipairs({ { 1, 15 }, { 3, 5 }, { 15, 1 }, { 28, 15 / 28 } }) do
  local dpp, factor = row[1], row[2]
  local tg = newTG(dpp)
  T.ok("ac2.factor.dpp" .. dpp, near(tg:getNormalizationFactor(), factor),
    "factor " .. tostring(tg:getNormalizationFactor()) .. " want " .. factor)
  T.ok("ac2.rate.dpp" .. dpp, near(tg:normalizePerDay(10), 10 * factor),
    "rate " .. tostring(tg:normalizePerDay(10)))
  T.ok("ac2.ctx.dpp" .. dpp, near(tg:getContext().normalizationFactor, factor), "getContext factor")
  -- the burden of a whole month: dpp days of the scaled rate = 15 days of the rate
  T.ok("ac2.month.dpp" .. dpp, near(dpp * tg:normalizePerDay(2), 15 * 2),
    "month burden " .. tostring(dpp * tg:normalizePerDay(2)))
  T.ok("ac2.settleCtx.dpp" .. dpp, near(tg:buildSettleContext("day").normalizationFactor, factor), "settle ctx factor")
end

-- AC 3: the same value at 3 days per month as the Soil leaching reference (15 / 3).
-- Not 10, which is what the old reference 30 gave at 3 days per month.
do
  local tg = newTG(3)
  T.ok("ac3.notOld", not near(tg:getNormalizationFactor(), 10), "still reads the old reference 30")
end

-- AC 4: save and reload. The factor is derived, not saved: a fresh TimeGuard on
-- the same environment reads the same value.
do
  local a = newTG(28)
  local before = a:getNormalizationFactor()
  local b = newTG(28)
  T.ok("ac4.reload", near(b:getNormalizationFactor(), before) and near(before, 15 / 28), "reload differs")
end

-- AC 5: a multiplayer client gets daysPerPeriod from the server's context state
-- and reads the same factor as the server.
do
  local server = newTG(28)
  local state = server:_onWriteContextState()
  local client = newTG(1, true)               -- stale local value
  client:_onReadContextState(state)
  T.ok("ac5.client", near(client:getNormalizationFactor(), server:getNormalizationFactor()), "client differs")
  T.ok("ac5.clientValue", near(client:getNormalizationFactor(), 15 / 28), "client value")
end

-- AC 6: edge input. A non-number rate passes through; days per month below 1 is
-- clamped to 1 (factor 15, never a divide by zero); tgStatus prints the factor.
do
  local tg = newTG(3)
  T.eq("ac6.nil", tg:normalizePerDay(nil), nil)
  T.eq("ac6.string", tg:normalizePerDay("x"), "x")
  T.ok("ac6.zeroRate", near(tg:normalizePerDay(0), 0), "zero rate")
  local z = newTG(0)
  T.ok("ac6.clamp", near(z:getNormalizationFactor(), 15), "dpp 0 must clamp to 1")
  local c = newTG(1, true)
  c:_onReadContextState({ 1, 1, 3, 0 })       -- a client told 0 days per month
  T.ok("ac6.clientClamp", near(c:getNormalizationFactor(), 15), "client dpp 0 must clamp to 1")
  T.ok("ac6.status", string.find(tg:consoleCommandStatus(), "norm=5.000", 1, true) ~= nil, "status line")
end
