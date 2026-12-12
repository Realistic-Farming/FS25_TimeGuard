# TODO

## 2026-12-03: tick crossed count (#11)

- [x] `src/TimeGuard.lua`: `_clockIndex`, `_crossed` and `_seedCrossed`; every tick context has `boundariesCrossed`; the hour tick has `hourIndex`; `ctx.cadence` is the tick's own event; the year tick also fires when one message crosses a year without a wrap; `tgStatus` shows the seen values.
- [x] `tools/test/lua/tick_crossed_count_test.lua` (66 assertions) and an 11-mutant battery (11 killed).
- [~] Owed: multiplayer test (client seeding at its first tick).
- [ ] Known gap, not part of this change: `monthCounter` and `yearCounter` still count messages, so the month settle of accruals counts one month for one message.

## 2026-12-10: reference month 15 (#11)

- [x] `src/TimeGuard.lua`: `REFERENCE_DAYS_PER_PERIOD = 15`; README, CHANGELOG and `tools/test/lua/reference_month_test.lua` follow.
- [ ] Not in this change: Soil Fertilizer's `REFERENCE_DPP = 3` and Organic Certification's 30 day fallback (own PRs after this one).
