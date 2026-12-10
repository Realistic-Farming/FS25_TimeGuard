#!/usr/bin/env python3
"""#11 reference month 15: does reference_month_test.lua catch the wrong versions?

Each mutant is a plausible wrong edit of src/TimeGuard.lua and must turn the
whole suite (run-tests.mjs) RED. Every anchor must apply exactly once, a bar
that crashes counts as red, and restore is proved by sha256.

Run from the repo root or tools/test:  python3 mutate_tg_reference_month.py
"""
import hashlib, os, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
SRC = os.path.join(ROOT, "src", "TimeGuard.lua")
CLAMP = "if self.daysPerPeriod < 1 then self.daysPerPeriod = 1 end"
FACT = "return TimeGuard.REFERENCE_DAYS_PER_PERIOD / self.daysPerPeriod"
NORM = "return rate * self:getNormalizationFactor()"

# (id, what, anchor, replacement, anchor count in the file)
M = [
 ("M1", "the old reference 30", "TimeGuard.REFERENCE_DAYS_PER_PERIOD = 15", "TimeGuard.REFERENCE_DAYS_PER_PERIOD = 30", 1),
 ("M2", "reference 10", "TimeGuard.REFERENCE_DAYS_PER_PERIOD = 15", "TimeGuard.REFERENCE_DAYS_PER_PERIOD = 10", 1),
 ("M3", "reference 16 (off by one)", "TimeGuard.REFERENCE_DAYS_PER_PERIOD = 15", "TimeGuard.REFERENCE_DAYS_PER_PERIOD = 16", 1),
 ("M4", "factor inverted", FACT, "return self.daysPerPeriod / TimeGuard.REFERENCE_DAYS_PER_PERIOD", 1),
 ("M5", "factor multiplies", FACT, "return TimeGuard.REFERENCE_DAYS_PER_PERIOD * self.daysPerPeriod", 1),
 ("M6", "factor off by one in the divisor", FACT, "return TimeGuard.REFERENCE_DAYS_PER_PERIOD / (self.daysPerPeriod + 1)", 1),
 ("M7", "factor integer division", FACT, "return math.floor(TimeGuard.REFERENCE_DAYS_PER_PERIOD / self.daysPerPeriod)", 1),
 ("M8", "factor ignores the days per month", FACT, "return TimeGuard.REFERENCE_DAYS_PER_PERIOD", 1),
 ("M9", "normalizePerDay does not scale", NORM, "return rate", 1),
 ("M10", "normalizePerDay divides", NORM, "return rate / self:getNormalizationFactor()", 1),
 ("M11", "normalizePerDay floors the result", NORM, "return math.floor(rate * self:getNormalizationFactor())", 1),
 ("M12", "normalizePerDay has no type guard", 'if type(rate) ~= "number" then return rate end', "", 1),
 ("M13", "getContext reports a fixed factor", "normalizationFactor = self:getNormalizationFactor(),", "normalizationFactor = 1,", 1),
 ("M14", "client does not take the server's days per month", "self.daysPerPeriod = arr[4] or self.daysPerPeriod", "", 1),
 ("M15", "no clamp on a client's days per month", CLAMP, "", 2, 1),   # the 2nd occurrence is the client read
 ("M16", "no clamp on the seeded days per month", CLAMP, "", 2, 0),
]

def sha(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()

def run():
    r = subprocess.run(["node", os.path.join(HERE, "run-tests.mjs")], cwd=ROOT, capture_output=True, text=True)
    return r.returncode, (r.stdout + r.stderr)

if os.path.exists(SRC + ".bak"):
    sys.exit("stale .bak: restore by hand")
orig = open(SRC, encoding="utf-8").read()
h0 = sha(SRC)
rc, out = run()
if rc != 0:
    sys.exit("baseline is not green:\n" + out[-800:])
killed = 0
try:
    for m in M:
        mid, what, a, b, n = m[:5]
        which = m[5] if len(m) > 5 else 0
        if orig.count(a) != n:
            sys.exit("%s: anchor count %d, want %d" % (mid, orig.count(a), n))
        idx = -1
        for _ in range(which + 1):
            idx = orig.index(a, idx + 1)
        mutated = orig[:idx] + b + orig[idx + len(a):]
        open(SRC, "w", encoding="utf-8").write(mutated)
        rc, out = run()
        red = rc != 0
        killed += red
        first = next((l.strip() for l in out.splitlines() if "FAIL" in l or "error" in l.lower()), "")
        print("%-4s %-52s %s  %s" % (mid, what, "KILLED" if red else "SURVIVED", first[:70]))
finally:
    open(SRC, "w", encoding="utf-8").write(orig)
assert sha(SRC) == h0, "restore failed"
print("%d/%d killed; source restored (sha256 equal)" % (killed, len(M)))
sys.exit(0 if killed == len(M) else 1)
