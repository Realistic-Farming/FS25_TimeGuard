#!/usr/bin/env python3
"""Mutation battery for the Time Guard off rule (#11 part d, TG-T2, TG-T1).

Each mutant is a plausible wrong version of src/TimeGuard.lua or
src/TimeGuardScheduler.lua. The whole suite must turn red for each one. Every
anchor must apply exactly once. The files are restored byte for byte.

Run from the repo root: python3 tools/test/mutate_tg_t2_disabled.py
"""
import subprocess, sys, os

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
SCHED = "src/TimeGuardScheduler.lua"
TG = "src/TimeGuard.lua"

FORF = "FORFEIT_WHILE_OFF = { calendar = true, usage = true, event = true }"
OFFBR = "        self.scheduler:advanceWithoutSettle(cadence)\n        self.scheduler:settle(cadence, \"simulation\")\n"
MUTANTS = [
    ("calendar not given up", SCHED, FORF, "FORFEIT_WHILE_OFF = { usage = true, event = true }"),
    ("usage not given up", SCHED, FORF, "FORFEIT_WHILE_OFF = { calendar = true, event = true }"),
    ("event not given up", SCHED, FORF, "FORFEIT_WHILE_OFF = { calendar = true, usage = true }"),
    ("simulation given up too", SCHED, FORF, "FORFEIT_WHILE_OFF = { calendar = true, usage = true, event = true, simulation = true }"),
    ("cursor does not move", SCHED, "            a.cursor      = currentCounter\n            -- The partial", "            -- The partial"),
    ("cursor one short (bills one period on)", SCHED, "            a.cursor      = currentCounter\n            -- The partial", "            a.cursor      = currentCounter - 1\n            -- The partial"),
    ("unseeded accrual gets a cursor", SCHED, "and a.cursor ~= nil and a.cursor < currentCounter then", "and (a.cursor or 0) < currentCounter then"),
    ("first period stays prorated", SCHED, "            a.settledOnce = true\n            advanced", "            advanced"),
    ("no cadence filter", SCHED, "if a ~= nil and a.cadence == cadence\n           and a.explicitClass", "if a ~= nil\n           and a.explicitClass"),
    ("reserved prefix accepted as an id", SCHED, ' or id:sub(1, #TimeGuardScheduler.RESERVED_PREFIX) == TimeGuardScheduler.RESERVED_PREFIX then', ' then'),
    ("restore takes a reserved key for an accrual", SCHED, "\n           and id:sub(1, #TimeGuardScheduler.RESERVED_PREFIX) ~= TimeGuardScheduler.RESERVED_PREFIX then", " then"),
    ("a defaulted class or a placeholder is given up", SCHED, "           and a.explicitClass and TimeGuardScheduler.FORFEIT", "           and TimeGuardScheduler.FORFEIT"),
    ("a defaulted class counts as declared", SCHED, "local explicitClass = spec.flowClass ~= nil and TimeGuardScheduler.FLOW_CLASSES[spec.flowClass] == true", "local explicitClass = TimeGuardScheduler.FLOW_CLASSES[flowClass] == true"),
    ("failed accrual given up too", SCHED, "           and not a.settleFailed\n", ""),
    ("failure flag never set", SCHED, "                    a.settleFailed = true", "                    a.settleFailed = false"),
    ("failure flag never cleared", SCHED, "                    a.settleFailed = false\n                else", "                else"),
    ("class filter of settle ignored", SCHED, "           and (onlyClass == nil or a.flowClass == onlyClass) then", " then"),
    ("off: nothing moves", TG, OFFBR, "        self.scheduler:settle(cadence, \"simulation\")\n"),
    ("off: money settles anyway", TG, OFFBR, "        self.scheduler:settle(cadence)\n"),
    ("off: simulation not settled", TG, OFFBR, "        self.scheduler:advanceWithoutSettle(cadence)\n"),
    ("on at some time ignored", TG, "if self.enabled or self.onSince[cadence] then", "if self.enabled then"),
    ("flag always true", TG, "    self.onSince[cadence] = self.enabled", "    self.onSince[cadence] = true"),
    ("flag never reset at a boundary", TG, "    -- The next period starts on only if it starts on.\n    self.onSince[cadence] = self.enabled", "    -- never reset"),
    ("turning on does not set the flags", TG, "    if self.enabled then\n        for _, c in ipairs(CADENCES) do self.onSince[c] = true end\n    end", "    -- flags not set"),
    ("hub change bypasses the flags", TG, "                    self:_setEnabled(value ~= false)", "                    self.enabled = value ~= false"),
    ("client moves cursors", TG, "    if g_currentMission == nil or not g_currentMission:getIsServer() then\n        return\n    end\n    if self.enabled or", "    if self.enabled or"),
    ("switch not saved to the ledger", TG, "    if not self.enabled then\n        out[TimeGuard.OFF_KEY] = {", "    if false then\n        out[TimeGuard.OFF_KEY] = {"),
    ("saved flags all true", TG, "day = self.onSince.day == true, month = self.onSince.month == true, year = self.onSince.year == true,", "day = true, month = true, year = true,"),
    ("restore ignores the saved value", TG, "    if type(off) == \"table\" then\n        self.enabled = false", "    if false then\n        self.enabled = false"),
    ("restore ignores the saved flags", TG, "self.onSince[c] = off[c] == true end", "self.onSince[c] = true end"),
    ("client restores the switch", TG, "    if g_currentMission == nil or not g_currentMission:getIsServer() then\n        return\n    end\n    local off =", "    local off ="),
    ("ledger restore not called", TG, "                self:_restoreEnabled(data)\n", ""),
    ("hub shows the default", TG, '                if key == "enabled" then return self.enabled end\n                return nil', "                return nil"),
    ("own file not written", TG, '    xml:setBool("timeGuard#enabled", self.enabled ~= false)\n', ""),
    ("own file flags not written", TG, '        xml:setBool("timeGuard#onSince_" .. c, self.onSince[c] == true)', '        xml:setBool("timeGuard#onSince_" .. c, true)'),
    ("own file not read", TG, '        self.enabled = xml:getBool("timeGuard#enabled", true)\n', "        self.enabled = true\n"),
    ("own file default off", TG, 'xml:getBool("timeGuard#enabled", true)', 'xml:getBool("timeGuard#enabled", false)'),
    ("client reads the own file", TG, "    if g_currentMission ~= nil and g_currentMission:getIsServer() then\n        self.enabled = xml:getBool", "    if g_currentMission ~= nil then\n        self.enabled = xml:getBool"),
    ("switch carries over a mission delete", TG, "    self.enabled      = true   -- the next load sets it again\n", ""),
    ("flags carry over a mission delete", TG, "    self.onSince      = { day = true, month = true, year = true }\n    self.synced", "    self.synced"),
]

def run():
    p = subprocess.run(["node", "tools/test/run-tests.mjs"], cwd=ROOT, capture_output=True, text=True)
    return p.returncode

def main():
    base = run()
    if base != 0:
        print("base suite is not green; stop"); return 2
    killed = 0
    for name, path, anchor, repl in MUTANTS:
        full = os.path.join(ROOT, path)
        orig = open(full).read()
        n = orig.count(anchor)
        if n != 1:
            print(f"ANCHOR ERROR ({n} matches): {name}"); return 2
        try:
            open(full, "w").write(orig.replace(anchor, repl))
            rc = run()
        finally:
            open(full, "w").write(orig)
        status = "KILLED" if rc != 0 else "SURVIVED"
        if rc != 0: killed += 1
        print(f"{status}: {name}")
    print(f"{killed} of {len(MUTANTS)} killed")
    return 0 if killed == len(MUTANTS) else 1

sys.exit(main())
