# Roadmap

## 2026-12-10: what "Time Guard Enabled = off" means (#11 part d, draft until the maintainers decide)

- [~] A period in which it was off for all of it is given up by a money accrual (declared `calendar`, `usage` or `event`); a period in which it was on at any time, a `simulation` accrual, and an accrual with no declared class settle as always. The switch and its flags are saved with the cursors, and the hub shows the restored value. Draft: waits for the decisions on the proposal, and for Soil Fertilizer to class its six non-money accruals as `simulation`.

## 2026-12-03: tick crossed count (#11)

- [x] Every tick context (hour, day, month, year) has `boundariesCrossed`: the number of hours, days, months or years that the game clock moved since that tick last fired on this peer. The count comes from the clock, not from the number of engine messages. The hour tick also has `hourIndex`. Nothing is saved, and no mod reads the count yet.
- [x] Tests: `tick_crossed_count_test.lua`, 66 assertions; 51 of them fail on `development`. A battery of 11 mutants: 11 killed.
- [x] In game (single player, 1 day per month): 1x, 120x, sleep, 1000000x, 1x across midnight, a forward clock set of 2 hours by script (no hour message; the next tick gave 3) and three days-per-month changes. The hour count equals the clock hours in each case.
- [~] Not proved: multiplayer (a client seeds at its first tick), and a skip of more than one day by another mod.

## 2026-12-10: reference month 15 (#11)

- [x] `TimeGuard.REFERENCE_DAYS_PER_PERIOD` moves from 30 to 15, the month length of the Soil leaching rule and the Seasonal Crop Stress drought rate (decision on #11). `normalizePerDay`, `getNormalizationFactor` and `getContext().normalizationFactor` halve. No other mod reads them.
- [x] Tests: `reference_month_test.lua`.
- [ ] Follow-ups, each its own PR in its own repo: Soil Fertilizer's 3 day reference and Organic Certification's 30 day fallback move to 15.
