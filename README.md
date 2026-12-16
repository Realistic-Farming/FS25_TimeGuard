# FS25_TimeGuard

**Realistic Farming - Time Guard** is the shared economic-time authority for the Realistic Farming mod ecosystem. It is the 5th core service, alongside StateLedger, NetworkSync, MasterHUD, and SettingsHub.

**Version:** 1.0.0.0

## What it does

The economy mods (IncomeMod, TaxMod, WorkerCosts, FuelCosts, MarketDynamics, RandomWorldEvents) each used to hand-roll their own "has the day/month turned?" detector off the frame loop, only one respected the days-per-month setting, and their accrual basis was inconsistent. Time Guard replaces those private clocks with one:

- It fires on the game's in-game calendar events (`MessageType.DAY_CHANGED` / `PERIOD_CHANGED` / `HOUR_CHANGED`) and republishes canonical economic ticks (`"hour"` / `"day"` / `"month"` / `"year"`) that every economic mod subscribes to via `subscribeTick` (see Public surface below).
- It normalizes the days-per-month setting in ONE place, so a game month, and therefore a year, carries the same economic weight on any save.
- It holds an accrue-and-settle scheduler that invokes each owning mod's settlement callback once, at the right calendar moment, idempotent across save/load.

## The money-safety fence

Time Guard **never writes money**. It is a scheduler, not a money mover. On a settle tick it invokes the owning mod's callback (once, server-side, idempotent); the owner performs its own admin-gated, server-authoritative money write. Time Guard owns CADENCE (when money moves and the once-only guarantee), never MAGNITUDE (how much).

## Handles

```
g_currentMission.timeGuard   -- cross-mod handle, set in Mission00.load, nil on delete
g_timeGuard                  -- getfenv(0) same-mod fallback for early-load access
```

Consumers bind through the mission handle, pcall-wrapped, neutral when absent:

```lua
local tg = (g_currentMission ~= nil and g_currentMission.timeGuard) or g_timeGuard
```

## Public surface

- `tg:subscribeTick(event, id, callback)` — `event` is `"hour"|"day"|"month"|"year"`; callback receives the tick context. Display/read subscribers fire on all peers.
  - `ctx.boundariesCrossed` is how many of this tick's unit passed since the last tick on this peer, read from the game clock. It is per peer, best effort and not saved. It is 0 when no new hour passed: the engine repeats the hour message in the last frames before midnight, and after the clock is set back the count stays 0 until the clock passes the highest hour it reached before. It may be very large after a skip. Do not move money or saved state with it; for exactly-once work use `registerAccrual`, whose cursors are saved.
  - The engine sends one hour message for each hour while the player sleeps, but only one message for several hours when one frame crosses several hours (very high time scales). Count with `boundariesCrossed`, not with the number of ticks.
  - The year tick fires on the month wrap (12 to 1), as before, and also if one month message crosses a year without a wrap (not seen in game; the year settle of accruals then waits for the next wrap).
  - `ctx.cadence` and `ctx.tickEvent` are the tick's event. The hour tick also has `ctx.hourIndex`, the absolute game hour: `currentMonotonicDay * 24 + floor(dayTime / 3600000 + 0.0001)`. The midnight tick comes up to 360 game ms before the day changes, so `ctx.monotonicDay` can still be the old day there; `floor(hourIndex / 24)` is the day of the hour.
- `tg:registerAccrual(id, spec)` — `spec = { cadence = "day"|"month"|"year", flowClass = "calendar"|"usage"|"event"|"simulation", firstPeriodPolicy = "prorate"|"full"|"skip", priority = number, onSettle = function(ctx) ... end }`. `cadence` is required; a missing or unrecognized value is rejected, `registerAccrual` returns `false`, and nothing is registered (no silent daily default). The callback runs server-only, once per crossed boundary, and does its own money write. `simulation` is for non-money state evolution (day-cadence work that must survive skipped days with no forfeit); nothing that writes money may ever register under it.
- `tg:normalizePerDay(rate)`: scale a calendar-rated per-day rate by days-per-month: `rate * REFERENCE_DAYS_PER_PERIOD / daysPerPeriod`. The suite's reference month is 15 days (`TimeGuard.REFERENCE_DAYS_PER_PERIOD`; it was 30 before 2026-12-10), so a per-day rate keeps the weight of a 15 day month on any days-per-month setting. Usage/event flows are not normalized.
- `tg:getContext()`: the current calendar context (period, year, days-per-month, days elapsed in period, normalization factor (`15 / daysPerPeriod`), synced flag).

## Core API connections (delegate-when-present, neutral when absent)

- **StateLedger** — persists the accrual cursors when present; own XML fallback (`RealisticFarming_TimeGuard.xml`) when absent.
- **NetworkSync** — syncs the published context to clients when present; `synced=false` neutral when absent.
- **SettingsHub** — the admin `enabled` toggle via `registerModule`.
- **When the admin toggle is off** — Time Guard keeps counting the calendar and keeps firing tick subscribers. A period (a day, month or year) in which it was off for all of it is not billed: an accrual that declared class `calendar`, `usage` or `event` gives it up (its cursor moves, `onSettle` is not called). A period in which it was on at any time settles as always, so a flip at the boundary changes nothing. A `simulation` accrual, and an accrual with no declared class, settle as always. An accrual whose last settle failed keeps its cursor and is retried. The toggle is saved with the cursors (StateLedger key `__off`, written only while off, with the 'on at any time' flag of each cadence; or `timeGuard#enabled` in the own file); a save with no value reads as on. Ids that start with `__` are not valid accrual ids. Not covered: the cursor of a mod that is not loaded while the toggle is off; the periods after it registers again are settled with the missed ones.
- **MasterHUD** — not required (no overlay); FarmTablet reads the context directly.

## Console command

- `tgStatus` — show the clock state, tick subscribers, and registered accruals.

## Multiplayer

All settlement runs on the server. Clients read a present handle with `synced=false` over zeroed context until NetworkSync delivers the snapshot. Ticks may fire client-side for display; settlement never does.

Zero Precision Farming dependence. 26 languages for any player-facing string.
