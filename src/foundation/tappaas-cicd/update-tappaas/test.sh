#!/usr/bin/env bash
# update-tappaas/test.sh — offline smoke: the built CLI loads (argparse help),
# plus a unit test of the defaultEnvironment backfill (ADR-007d #426). Fast +
# non-disruptive; TAPPAAS_TEST_DEEP adds nothing here (a real update run is
# exercised by the module-level deep suites).
set -uo pipefail

# Accept --deep as well as TAPPAAS_TEST_DEEP=1. Every gate below reads the
# variable, so exporting it here is all a flag needs to do — and exporting (not
# just setting) is what carries it into any suite this one dispatches. Without
# this, `test.sh --deep` silently ran the fast path.
for _a in "$@"; do [[ "${_a}" == "--deep" ]] && export TAPPAAS_TEST_DEEP=1; done


passed=0
failed=0

# ── 1) CLI smoke: the built bin loads ────────────────────────────────
if ! command -v update-tappaas >/dev/null 2>&1; then
    echo "update-tappaas: bin not installed — skipping (run install.sh first)"
    exit 0
fi
if update-tappaas --help >/dev/null 2>&1; then
    passed=$((passed + 1))
else
    echo "  ✗ update-tappaas --help FAILED (broken build linked into ~/bin?)"
    failed=$((failed + 1))
fi

# ── 2) Unit: ensure_default_environment backfill (#426) ──────────────
# Import the source module with the same interpreter that runs the built CLI,
# and exercise every branch against temp site.json files (owner→name fallback,
# idempotency, dry-run, and the nothing-to-derive skip).
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
main_py="$here/src/update_tappaas/main.py"
py="$(dirname "$(readlink -f "$(command -v update-tappaas)")")/python3"

if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PY'
import importlib.util, json, sys, tempfile, logging
from pathlib import Path
logging.disable(logging.CRITICAL)
spec = importlib.util.spec_from_file_location("m", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
d = Path(tempfile.mkdtemp()); p = d / "site.json"

# owner backfill
cfg = {"name": "rossen", "owner": "rossen"}; p.write_text(json.dumps(cfg, indent=2))
m.ensure_default_environment(cfg, False, p)
assert json.loads(p.read_text())["defaultEnvironment"] == "rossen", "owner backfill"

# idempotent (no rewrite once present)
cfg2 = json.loads(p.read_text()); before = p.read_text()
m.ensure_default_environment(cfg2, False, p)
assert p.read_text() == before, "idempotent"

# fallback to name when owner absent
cfg3 = {"name": "acme"}; p.write_text(json.dumps(cfg3, indent=2))
m.ensure_default_environment(cfg3, False, p)
assert json.loads(p.read_text())["defaultEnvironment"] == "acme", "name fallback"

# dry-run writes nothing
cfg4 = {"name": "foo", "owner": "foo"}; p.write_text(json.dumps(cfg4, indent=2)); b4 = p.read_text()
m.ensure_default_environment(cfg4, True, p)
assert p.read_text() == b4 and "defaultEnvironment" not in json.loads(p.read_text()), "dry-run"

# nothing to derive -> skip, no crash
cfg5 = {"name": "", "owner": ""}; p.write_text(json.dumps(cfg5, indent=2))
m.ensure_default_environment(cfg5, False, p)
assert "defaultEnvironment" not in json.loads(p.read_text()), "skip when undecidable"
PY
    then
        passed=$((passed + 1))
    else
        echo "  ✗ ensure_default_environment backfill unit test FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ backfill unit test skipped (source or env python not found)"
fi

# ── 2a) Unit: which config/*.json the sweep treats as modules ─────────
# The same shape rule as module-manager's discovery. A `kind: machine` instance
# (a debianhost, a pvehost) has no vmname and, since #611, no `kind: module`
# marker — the old `marker or vmname` rule dropped every one of them from the
# sweep. A satellite is a machine module like them: swept while managed, out of
# the lifecycle once locked down (management: unmanaged, ADR-010 §8.4).
if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PYSEL'
import importlib.util, json, sys, tempfile, logging
from pathlib import Path
logging.disable(logging.CRITICAL)
spec = importlib.util.spec_from_file_location("m", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
d = Path(tempfile.mkdtemp())
def w(name, obj): (d / name).write_text(json.dumps(obj))
w("nextcloud.json",   {"kind": "vm", "vmname": "nextcloud", "moduleSource": "/x/nextcloud"})
w("dh-test1.json",    {"kind": "machine", "address": "10.0.0.90", "moduleSource": "/x/debianhost", "stack": "foundation"})
w("tappaas2.json",    {"kind": "machine", "address": "tappaas2.mgmt.internal", "moduleSource": "/x/pvehost", "stack": "foundation"})
# #676: a config the merge has not yet given a stack still reads its retired tier
w("tappaas1.json",    {"kind": "machine", "address": "tappaas1.mgmt.internal", "moduleSource": "/x/pvehost", "tier": "foundation"})
w("labbox.json",      {"kind": "machine", "address": "10.0.0.91", "moduleSource": "/x/debianhost"})   # no stack: environment-scoped
# #676: the stack decides — a tier that contradicts it is ignored
w("mailbox.json",     {"kind": "machine", "address": "10.0.0.92", "moduleSource": "/x/debianhost", "stack": "communication", "tier": "foundation"})
w("old.json",         {"vmname": "old"})
w("marker.json",      {"kind": "module"})
w("provider.json",    {"provides": ["nixos"]})
w("satellite-s1.json",{"kind": "machine", "status": "external", "moduleSource": "/x/satellite"})  # before §8.4
w("satellite.json",   {"kind": "machine", "management": "managed", "address": "203.0.113.7", "moduleSource": "/x/satellite"})
w("vault.json",       {"kind": "machine", "management": "unmanaged", "address": "198.51.100.9", "moduleSource": "/x/satellite"})
w("pull-buddy.json",  {"remoteHost": "h", "moduleSource": "/x"})
w("tappaas-nixos.json", {"stack": "template", "vmid": 8080, "vmname": "tappaas-nixos",
                         "moduleSource": "/x/templates"})  # #741: a template to clone, not a module
w("paused.json",      {"kind": "vm", "vmname": "paused", "suspended": True, "moduleSource": "/x/paused"})  # #428
w("site.json",        {"name": "site", "location": {"country": "DK"}})
w("last-update-result.json", {"ok": True, "total": 3})
w("list.json", ["not", "an", "object"])
(d / "broken.json").write_text("{ broken")
m.CONFIG_DIR = d
got = sorted(m.get_installed_apps())
want = sorted(["nextcloud", "dh-test1", "tappaas1", "tappaas2", "labbox", "mailbox", "old", "marker", "provider",
               "satellite-s1", "satellite", "vault", "tappaas-nixos", "paused"])
assert got == want, f"modules: {got} != {want}"
to_update, skipped = m.partition_by_lifecycle(got)
assert "dh-test1" in to_update and "tappaas2" in to_update, to_update
assert "satellite" in to_update, "a managed satellite is swept (ADR-010 §8.4.2)"
assert ("vault", "management=unmanaged") in skipped, f"a locked-down one is not: {skipped}"
assert ("satellite-s1", "status=external") in skipped, f"the pre-§8.4 stop-gap still holds: {skipped}"
# #741: a Proxmox VM template is discovered (module-manager lists it) but has no
# source to reconcile, so it must never enter the update queue -- it failed every
# sweep for 13 days on the reporter's site. `stack` is the declared signal.
assert ("tappaas-nixos", "stack=template") in skipped, f"a VM template is not updatable: {skipped}"
assert "tappaas-nixos" not in to_update, "a VM template must never be queued for update"
# #428: a suspended module's guest is stopped on purpose -- not in the main passes.
assert ("paused", "suspended") in skipped and "paused" not in to_update, f"a suspended module is skipped: {skipped}"
# #890: ...but the closing pass patches it, unless suspend --no-update said not to.
w("broken.json", {"kind": "vm", "vmname": "broken", "suspended": True, "suspendedNoUpdate": True, "moduleSource": "/x/b"})
assert m.suspended_to_patch(got + ["broken"], None) == ["paused"], f"patched: {m.suspended_to_patch(got + ['broken'], None)}"
(d / "broken.json").write_text("{ broken")
# #832: a config whose VMID no guest on the cluster has was never installed --
# the sweep skips it (and names `module add`) instead of deferring it nightly.
w("hosting.json", {"kind": "vm", "vmname": "hosting", "vmid": 777, "moduleSource": "/x/hosting"})
w("nested.json", {"kind": "vm", "moduleSource": "/x/n", "config": {"cluster:vm": {"vmid": 778}}})
assert m.module_vmid("hosting") == 777 and m.module_vmid("nested") == 778 and m.module_vmid("old") is None
tu, sk = m.partition_by_lifecycle(["hosting", "nested", "old"], {778})
assert "nested" in tu and "old" in tu, f"a deployed guest and one without a vmid are swept: {tu}"
assert any(n == "hosting" and r.startswith("not deployed") for n, r in sk), f"undeployed skipped: {sk}"
tu, sk = m.partition_by_lifecycle(["hosting"], None)
assert tu == ["hosting"], "cluster unknown: nothing is skipped for want of a guest"
(d / "hosting.json").unlink(); (d / "nested.json").unlink()

# Foundation machines leave the app phase and run right after `cluster`:
# cluster nodes (pvehost) first, then other machines, each group by name (#665).
fm = m.foundation_machines(got)
assert fm == ["tappaas1", "tappaas2", "dh-test1"], fm
assert m.foundation_order(["cluster", "tappaas-cicd", "backup"], fm) == \
    ["cluster", "tappaas1", "tappaas2", "dh-test1", "tappaas-cicd", "backup"]
assert m.foundation_order(["tappaas-cicd"], fm) == fm + ["tappaas-cicd"], "no cluster: machines lead"
assert "labbox" not in fm, "a machine without the foundation stack is environment-scoped"
assert "mailbox" not in fm, "a machine is site-scoped by its stack, not by a tier that says otherwise (#676)"
assert m.module_scope({"stack": "foundation"}) == "site" and m.module_scope({"tier": "foundation"}) == "site"
assert m.module_scope({"stack": "ai", "tier": "foundation"}) == "environment" and m.module_scope({}) == "environment"
PYSEL
    then
        passed=$((passed + 1))
    else
        echo "  ✗ sweep module selection unit test FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ sweep module selection unit test skipped (source or env python not found)"
fi

# ── 2b) Unit: the dry run asks the migration runner what is pending ──
# ADR-025 D6: an operator sees a migration before it happens. A runner that is
# missing or broken must degrade to one line, never fail the preview.
if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PY2'
import importlib.util, os, sys, tempfile, logging, stat
from pathlib import Path
logging.disable(logging.CRITICAL)
d = Path(tempfile.mkdtemp())

def load(cmd):
    os.environ["RUN_MIGRATIONS_CMD"] = str(cmd)
    spec = importlib.util.spec_from_file_location("m", sys.argv[1])
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
    return m

stub = d / "run-migrations.sh"
stub.write_text("#!/usr/bin/env bash\necho '  0003  updateSchedule becomes an object'\n")
stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
out = load(stub).pending_migrations()
assert any("0003" in line for line in out), f"pending listed: {out}"

# a runner that labels its own line prints it once, without the label or colour
lab = d / "labelled.sh"
lab.write_text("#!/usr/bin/env bash\nprintf '\\033[32m[Info]\\033[m Config migrations: none pending\\n'\n")
lab.chmod(lab.stat().st_mode | stat.S_IEXEC)
out = load(lab).pending_migrations()
assert out == ["  Config migrations: none pending"], f"labelled runner: {out}"

# a runner this site has not pulled yet
out = load(d / "nope.sh").pending_migrations()
assert len(out) == 1 and "not on this site yet" in out[0], f"missing runner: {out}"

# a runner that fails says so, and says nothing else
bad = d / "bad.sh"
bad.write_text("#!/usr/bin/env bash\nexit 3\n")
bad.chmod(bad.stat().st_mode | stat.S_IEXEC)
out = load(bad).pending_migrations()
assert len(out) == 1 and "could not list" in out[0], f"failing runner: {out}"
PY2
    then
        passed=$((passed + 1))
    else
        echo "  ✗ pending_migrations unit test FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ pending_migrations unit test skipped (source or env python not found)"
fi

# ── 2b) Unit: the ADR-020 D8 deferral contract ───────────────────────
# Two invariants that are easy to break and expensive to notice:
#   - update-tappaas NEVER passes --force to `module modify`. Its own --force
#     means "run the sweep now"; forwarding it as DISRUPTION authority would let
#     a routine hourly update reboot production guests.
#   - a converge's DEFERRED: lines are collected, so the sweep can end with one
#     summary of what is still pending instead of leaving them in per-module logs.
if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PYDEFER'
import importlib.util, sys, logging
logging.disable(logging.CRITICAL)
spec = importlib.util.spec_from_file_location("m", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

seen = {}

class R:
    def __init__(self, rc=0, out="", err=""):
        self.returncode, self.stdout, self.stderr = rc, out, err

# update_module streams through Popen; wrap a run()-style fake into one whose
# stdout yields its stdout then stderr lines (the real call merges the two).
def as_popen(run):
    class P:
        def __init__(self, argv, **kw):
            r = run(argv, **kw); self.returncode = r.returncode
            self.stdout = iter((r.stdout + r.stderr).splitlines(True))
        def __enter__(self): return self
        def __exit__(self, *a): return False
    return P

def fake_run(argv, **kw):
    seen["argv"] = argv
    return R(0,
             "  applying cores\n"
             "[Warning] DEFERRED: demo net0 needs a disruptive change that is not authorized\n",
             "[Warning] DEFERRED: demo node needs downtime\n")

m.subprocess.Popen = as_popen(fake_run)
m.DEFERRED_CHANGES.clear()
assert m.update_module("demo") is True, "a deferral is not a failure"

argv = seen["argv"]
assert "--force" not in argv, "update-tappaas must never forward --force: %r" % (argv,)
assert "--allow-disruption" not in argv, "the unattended sweep never authorizes downtime per module: %r" % (argv,)
assert argv[2] == "update", "the sweep calls the update verb (#655): %r" % (argv,)
assert argv[1:3] == ["module", "update"], "unexpected invocation: %r" % (argv,)

# Both streams are scanned: a provider may warn on either.
assert len(m.DEFERRED_CHANGES) == 2, m.DEFERRED_CHANGES
assert m.DEFERRED_CHANGES[0].startswith("demo net0"), m.DEFERRED_CHANGES
assert any(d.startswith("demo node") for d in m.DEFERRED_CHANGES), m.DEFERRED_CHANGES

# A clean converge adds nothing.
m.subprocess.Popen = as_popen(lambda argv, **kw: R(0, "  in sync\n", ""))
m.DEFERRED_CHANGES.clear()
m.update_module("demo")
assert m.DEFERRED_CHANGES == [], "a clean converge must not invent deferrals"

# A real failure is still a failure.
m.subprocess.Popen = as_popen(lambda argv, **kw: R(1, "", "boom"))
assert m.update_module("demo") is False, "a non-zero converge is a failed module"

# #633: site-manager update --force (TAPPAAS_MODULE_FORCE=1) runs every module
# now; it must NOT reach `module modify` as --force, which would override
# rebootOk:false on the whole fleet. It opens the window instead, so only
# rebootOk modules may be disrupted.
m.subprocess.Popen = as_popen(fake_run)
m.os.environ["TAPPAAS_MODULE_FORCE"] = "1"
try:
    m.update_module("demo")
    assert "--force" in seen["argv"], "ADR-020 v0.10: the fleet --force forwards --force: %r" % (seen["argv"],)
    assert "--allow-disruption" not in seen["argv"], "--force must not authorize downtime: %r" % (seen["argv"],)
    assert not m.disruption_window_open(False, False, False), "--force alone opens no disruption window"
    assert m.disruption_window_open(False, False, True), "--allow-disruption opens the window even without automaticReboot"
finally:
    del m.os.environ["TAPPAAS_MODULE_FORCE"]
assert m.disruption_window_open(True, True, False), "the scheduled run with automaticReboot opens the window"
assert not m.disruption_window_open(True, False, False), "ADR-017 v0.2 D8: a plain operator run opens no window"
assert not m.disruption_window_open(False, True, False), "no automaticReboot, no --allow-disruption: the window stays shut"

# ADR-017 D3/D4: the unit path reads the prepare step's markers and the claimed
# request; the legacy path claims config/.update-request.json itself, once.
import tempfile, pathlib, json as _j, os as _os, time as _t
_d = pathlib.Path(tempfile.mkdtemp())
m.RUN_DIR = _d / "run"; m.RUN_DIR.mkdir()
m.REQUEST_PATH = _d / ".update-request.json"; m.STAGE_PATH = _d / ".update-stage"
ctx = m.run_context()
assert ctx["path"] == "legacy" and ctx["request"] is None, ctx
m.REQUEST_PATH.write_text(_j.dumps({"force": True, "noGitPull": False}))
ctx = m.run_context()
assert ctx["request"] == {"force": True, "noGitPull": False} and not m.REQUEST_PATH.exists(), "legacy claims the request once"
m.REQUEST_PATH.write_text("{}"); _old = _t.time() - 3600; _os.utime(m.REQUEST_PATH, (_old, _old))
assert m.run_context()["request"] is None and not m.REQUEST_PATH.exists(), "a stale request is discarded"
(m.RUN_DIR / "prepared").touch(); (m.RUN_DIR / "control-plane").write_text("stale\n")
(m.RUN_DIR / "request.json").write_text(_j.dumps({"force": False, "noGitPull": True}))
ctx = m.run_context()
assert ctx == {"path": "unit", "request": {"force": False, "noGitPull": True}, "control_plane": "stale"}, ctx
m.set_stage("sweep"); assert m.STAGE_PATH.read_text().strip() == "sweep"
m.set_stage(None); assert not m.STAGE_PATH.exists()
PYDEFER
    then
        passed=$((passed + 1))
    else
        echo "  ✗ ADR-020 deferral / no-force-forwarding unit test FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ deferral unit test skipped (source or env python not found)"
fi

# ── 2c) Unit: a TEST-WARN line lands in TEST_WARNINGS, not DEFERRED (#635) ──
# update-module.sh's post-update grading (#635) prints "TEST-WARN: <module>: …"
# for checks that already failed before the update — a different remedy
# (fix what the check points at) than a DEFERRED: line (authorize a disruptive
# change), so the two must never share a bucket.
if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PYWARN'
import importlib.util, sys, logging
logging.disable(logging.CRITICAL)
spec = importlib.util.spec_from_file_location("m", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

class R:
    def __init__(self, rc=0, out="", err=""):
        self.returncode, self.stdout, self.stderr = rc, out, err

# update_module streams through Popen; wrap a run()-style fake into one whose
# stdout yields its stdout then stderr lines (the real call merges the two).
def as_popen(run):
    class P:
        def __init__(self, argv, **kw):
            r = run(argv, **kw); self.returncode = r.returncode
            self.stdout = iter((r.stdout + r.stderr).splitlines(True))
        def __enter__(self): return self
        def __exit__(self, *a): return False
    return P

def fake_run_warn(argv, **kw):
    return R(0,
             "  applying cores\n"
             "[Warning] TEST-WARN: demo: 1 check(s) failing before and after the update — some-check\n",
             "")

m.subprocess.Popen = as_popen(fake_run_warn)
m.DEFERRED_CHANGES.clear()
m.TEST_WARNINGS.clear()
assert m.update_module("demo") is True, "a TEST-WARN is not a failure"
assert len(m.TEST_WARNINGS) == 1, m.TEST_WARNINGS
assert m.TEST_WARNINGS[0].startswith("demo:"), m.TEST_WARNINGS
assert m.DEFERRED_CHANGES == [], "a TEST-WARN line must not also land in DEFERRED_CHANGES: %r" % (m.DEFERRED_CHANGES,)

# A run with both kinds of line sorts each into its own bucket.
def fake_run_both(argv, **kw):
    return R(0,
             "[Warning] DEFERRED: demo net0 needs a disruptive change that is not authorized\n"
             "[Warning] TEST-WARN: demo: 1 check(s) failing before and after the update — other-check\n",
             "")

m.subprocess.Popen = as_popen(fake_run_both)
m.DEFERRED_CHANGES.clear()
m.TEST_WARNINGS.clear()
m.update_module("demo")
assert len(m.DEFERRED_CHANGES) == 1 and m.DEFERRED_CHANGES[0].startswith("demo net0"), m.DEFERRED_CHANGES
assert len(m.TEST_WARNINGS) == 1 and m.TEST_WARNINGS[0].startswith("demo:"), m.TEST_WARNINGS
PYWARN
    then
        passed=$((passed + 1))
    else
        echo "  ✗ TEST-WARN / DEFERRED bucket separation unit test FAILED (#635)"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ TEST-WARN bucket unit test skipped (source or env python not found)"
fi

# ── 3) Unit: decommissioned modules stay out of the sweep (#441) ─────
# archived (#215) and external (#216) configs keep their kind/vmname, so the
# module selectors still match them and they used to enter Phase 1/2 — where the
# snapshot found no VM and the pre-update test aborted them as FAILED updates.
if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PY'
import importlib.util, json, sys, tempfile, logging
from pathlib import Path
logging.disable(logging.CRITICAL)
spec = importlib.util.spec_from_file_location("m", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

d = Path(tempfile.mkdtemp())
m.CONFIG_DIR = d
def w(name, **kw):
    (d / f"{name}.json").write_text(json.dumps({"kind": "module", "vmname": name, **kw}))

# Apps: two decommissioned, four that must still be swept.
w("gone",       status="archived", dependsOn=["cluster:vm"])
w("pfsense",    status="external")
w("shouty",     status="Archived")            # case-insensitive
w("nextcloud",  status="Production", dependsOn=["cluster:vm"])
w("beta",       status="Testing")
w("old",        status="Deprecated")          # unmaintained != decommissioned
w("plain")                                    # no status at all

apps, skipped = m.partition_by_lifecycle(m.get_installed_apps())
assert sorted(apps) == ["beta", "nextcloud", "old", "plain"], f"apps kept: {sorted(apps)}"
assert sorted(n for n, _ in skipped) == ["gone", "pfsense", "shouty"], f"skipped: {skipped}"
assert all(r in ("status=archived", "status=external") for _, r in skipped), f"skip reason is the status: {skipped}"

# Foundation loop is filtered by the same predicate (it selects on file
# existence alone, so an archived foundation module entered Phase 1 too).
w("logging", status="archived")
w("identity", status="Production")
found = [n for f in m.FOUNDATION_MODULES if (n := m.deployed_foundation_name(f))]
active, skipped_f = m.partition_by_lifecycle(found)
assert active == ["identity"], f"foundation kept: {active}"
assert [n for n, _ in skipped_f] == ["logging"], f"foundation skipped: {skipped_f}"

# An archived PROVIDER must not distort the order of what remains: filtering
# happens before the sort, so the dependent just loses that edge.
d2 = Path(tempfile.mkdtemp()); m.CONFIG_DIR = d2
(d2 / "litellm.json").write_text(json.dumps({"kind": "module", "vmname": "litellm", "status": "archived"}))
(d2 / "openwebui.json").write_text(json.dumps(
    {"kind": "module", "vmname": "openwebui", "status": "Production", "dependsOn": ["litellm:models"]}))
apps2, skipped2 = m.partition_by_lifecycle(m.get_installed_apps())
order = m.topological_sort(apps2)
assert order == ["openwebui"], f"dependent still planned exactly once: {order}"
assert [n for n, _ in skipped2] == ["litellm"], f"archived provider skipped: {skipped2}"

# An unreadable/absent config must not crash the partition (defaults to active,
# so a malformed config is still attempted rather than silently dropped).
assert m.module_status("does-not-exist") == "", "missing config -> no status"
(d2 / "broken.json").write_text("{ not json")
assert m.module_status("broken") == "", "unparseable config -> no status"

# A module that lists one of its OWN provided capabilities in dependsOn (to
# sequence its per-service scripts) must not self-loop into a false circular-
# dependency flag — nor strand modules that legitimately depend on it. (#514)
d3 = Path(tempfile.mkdtemp()); m.CONFIG_DIR = d3
(d3 / "alfen.json").write_text(json.dumps(
    {"kind": "module", "vmname": "alfen", "status": "Production",
     "dependsOn": ["cluster:vm", "alfen:nat"]}))
(d3 / "hassanova.json").write_text(json.dumps(
    {"kind": "module", "vmname": "hassanova", "status": "Production",
     "dependsOn": ["alfen:nat", "alfen:mqtt", "alfen:modbus"]}))
apps3, _ = m.partition_by_lifecycle(m.get_installed_apps())
order3 = m.topological_sort(apps3)
assert set(order3) == {"alfen", "hassanova"}, f"both planned: {order3}"
assert order3.index("alfen") < order3.index("hassanova"), f"alfen before hassanova: {order3}"
PY
    then
        passed=$((passed + 1))
    else
        echo "  ✗ #441 decommissioned-module skip unit test FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ #441 skip unit test skipped (source or env python not found)"
fi

# ── 4) Unit: between-module shared-dependency invariant (#517) ───────
# Drive run_update_phase with stubbed update_module / probes: a healthy sweep
# updates everything and records last_good; a probe that flips to DOWN after
# module "b" halts the phase, names the boundary, and leaves "c" not attempted.
if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PY'
import importlib.util, sys, logging
logging.disable(logging.CRITICAL)
spec = importlib.util.spec_from_file_location("m", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

# Keep the test hermetic: stub the evidence collector (it would ssh a validator).
m.collect_dependency_evidence = lambda failures: {"unbound_checkconf": "STUB"}

def newdep():
    return {"down": False, "culprit": None, "last_good": None, "failures": [], "evidence": {}}

# All modules update fine; shared deps stay healthy.
m.update_module = lambda name: True
m.check_shared_dependencies = lambda: []
failed = []; dep = newdep()
na = m.run_update_phase(["a", "b", "c"], "app", failed, dep)
assert failed == [] and na == [], f"healthy: failed={failed} not_attempted={na}"
assert dep["down"] is False and dep["last_good"] == "c", f"healthy last_good: {dep}"
assert dep["evidence"] == {}, f"healthy sweep collects no evidence: {dep}"

# Resolver dies right after "b": boundary is b, last_good a, c not attempted.
calls = {"n": 0}
def flip():
    calls["n"] += 1
    # healthy after "a" (call 1); down after "b" (call 2 onward)
    return [] if calls["n"] < 2 else [{"dependency": "unbound-dns", "detail": "down"}]
m.update_module = lambda name: True
m.check_shared_dependencies = flip
failed = []; dep = newdep()
na = m.run_update_phase(["a", "b", "c"], "app", failed, dep)
assert dep["down"] is True, f"expected down: {dep}"
assert dep["culprit"] == "b", f"culprit should be b: {dep}"
assert dep["last_good"] == "a", f"last_good should be a: {dep}"
assert na == ["c"], f"c should be not attempted: {na}"
assert failed == [], f"no per-module failures on a clean update: {failed}"
assert dep["evidence"] == {"unbound_checkconf": "STUB"}, f"evidence captured: {dep}"

# Once dep is down entering a phase, every module is not attempted.
m.check_shared_dependencies = lambda: []  # would be healthy, but dep is already down
failed = []; dep = {"down": True, "culprit": "x", "last_good": "w", "failures": [], "evidence": {}}
na = m.run_update_phase(["p", "q"], "foundation", failed, dep)
assert na == ["p", "q"] and failed == [], f"already-down phase skips all: na={na}"

# relog_output keeps a bash script's own label, never "[Info]   [Info] …".
import logging
class _Cap(logging.Handler):
    def __init__(self): super().__init__(); self.rows = []
    def emit(self, r): self.rows.append((r.levelno, r.getMessage()))
logging.disable(logging.NOTSET)   # this suite silences logging; this case reads it
_cap = _Cap(); m.log.addHandler(_cap); _lvl = m.log.level; m.log.setLevel(logging.DEBUG)
m.relog_output("\x1b[32m[Info]\x1b[m collation: 2 database(s) reconciled\n[Debug] detail\n[Warning] careful")
m.log.removeHandler(_cap); m.log.setLevel(_lvl)
logging.disable(logging.CRITICAL)
assert _cap.rows == [(logging.INFO, "  collation: 2 database(s) reconciled"), (logging.DEBUG, "  detail"),
                     (logging.WARNING, "  careful")], f"relog levels: {_cap.rows}"

# How a run ends: broken (1) vs completed with failed app modules (3).
ro = m.run_outcome
assert ro([], [], False, True, "refreshed") == (0, "ok")
assert ro([], ["hue", "sonos"], False, True, "refreshed") == (3, "degraded"), "app failures only: degraded"
assert ro(["network"], ["hue"], False, True, "refreshed") == (1, "broken"), "a foundation failure breaks the run"
assert ro([], [], True, True, "refreshed") == (1, "broken"), "a shared dependency down breaks the run"
assert ro([], ["hue"], False, False, "refreshed") == (1, "broken"), "a failed reboot pass breaks the run"
assert ro([], [], False, True, "stale") == (1, "broken"), "a stale control plane breaks the run"

# #833/#891: the capacity pre-flight — the modules whose growth does not fit.
import os, stat, tempfile
from pathlib import Path
d = tempfile.mkdtemp()
hm = os.path.join(d, "hm")
def stub(rc, out):
    with open(hm, "w") as f:
        f.write(f"#!/bin/sh\ncat <<'EOF'\n{out}\nEOF\nexit {rc}\n")
    os.chmod(hm, 0o755)
os.environ["HEALTH_MANAGER_CMD"] = hm
stub(0, '{"status": "pass", "detail": "every node under 95%", "rows": [], "held": []}')
assert m.check_update_capacity() == [], "a node with room: nothing held"
stub(0, '{"status": "warn", "detail": "already so", "rows": [{"text": "tappaas1: 33.0/31.2G 106% after the update (already so, nothing grows)"}], "held": []}')
assert m.check_update_capacity() == [], "over-committed already, nothing grows: warned, nothing held"
stub(0, '{"status": "warn", "detail": "identity on tappaas1 does not fit", "rows": [], "held": [{"module": "identity", "node": "tappaas1", "from": 1879048192, "to": 4294967296}]}')
held = m.check_update_capacity()
assert [h["module"] for h in held] == ["identity"] and held[0]["node"] == "tappaas1", f"growth that does not fit is held, named: {held}"
assert m._gib(held[0]["to"]) == "4.0G"
stub(0, "not json")
assert m.check_update_capacity() == [], "no verdict holds nothing"
os.environ["HEALTH_MANAGER_CMD"] = os.path.join(d, "missing")
assert m.check_update_capacity() == [], "a health-manager that cannot run never blocks the sweep"

# #890: the patch pass — resume, update, suspend each, one at a time; one that
# does not fit is recorded; a pass that died is finished by the next run.
calls = []
mm = os.path.join(d, "mm")
with open(mm, "w") as f:
    f.write(f"#!/bin/sh\necho \"$*\" >> {d}/mm.log\n[ \"$1 $2\" = 'resume nostart' ] && exit 1\nexit 0\n")
os.chmod(mm, 0o755)
m.MODULE_MANAGER_CMD = mm
stub(0, '{"status": "pass", "held": []}')
os.environ["HEALTH_MANAGER_CMD"] = hm
m.SUSPENDED_PASS_MARKER = Path(d) / "marker"
_update = m.update_module
m.update_module = lambda name: (calls.append(name), name != "flaky")[1]
dep = {"down": False}
r = m.patch_suspended(["a", "flaky", "nostart"], dep)
log_ = open(f"{d}/mm.log").read().split("\n")
assert r["patched"] == ["a"] and r["failed"] == ["flaky"], f"patch result: {r}"
assert [n["module"] for n in r["not_patched"]] == ["nostart"], f"one that did not start: {r}"
assert log_[:3] == ["resume a", "suspend a", "resume flaky"], f"one at a time, suspended again: {log_}"
assert "suspend flaky" in log_ and "suspend nostart" in log_, "a failed update or a failed start is suspended again"
assert calls == ["a", "flaky"], f"updated between resume and suspend: {calls}"
assert not m.SUSPENDED_PASS_MARKER.exists(), "the marker is gone once the module is suspended again"
stub(1, '{"status": "fail", "detail": "starting big would reach 95%", "held": []}')
r = m.patch_suspended(["big"], dep)
assert r["not_patched"] == [{"module": "big", "reason": "does not fit on its node (starting big would reach 95%)"}], f"no room: {r}"
r = m.patch_suspended(["x"], {"down": True})
assert r["not_patched"][0]["reason"] == "a shared service is down"
open(f"{d}/mm.log", "w").close()
m.SUSPENDED_PASS_MARKER.write_text("left\n")
m.recover_suspended_pass()
assert open(f"{d}/mm.log").read().strip() == "suspend left" and not m.SUSPENDED_PASS_MARKER.exists(), "a pass that died: suspended again"

# #891: room for a while — pauseOk modules paused in the window, resumed after.
m.PAUSE_LIST = Path(d) / "paused"
open(f"{d}/mm.log", "w").close()
stub(0, '{"fits": false, "possible": true, "pause": ["wiki", "ai"], "detail": "media fits once wiki, ai are paused"}')
assert m.make_room("--room-for", "media", False) is False and not m.PAUSE_LIST.exists(), "outside the window nothing is paused"
assert m.make_room("--room-for", "media", True) is True, "in the window: paused, room made"
assert m.paused_by_update() == ["wiki", "ai"], f"the update's own list: {m.paused_by_update()}"
assert open(f"{d}/mm.log").read().split() == ["suspend", "wiki", "suspend", "ai"], "suspended through module-manager"
stub(0, '{"fits": true, "possible": true, "pause": [], "detail": "fits"}')
assert m.make_room("--drain", "tappaas1", True) is True and m.paused_by_update() == ["wiki", "ai"], "fits: nothing more paused"
stub(1, '{"fits": false, "possible": false, "pause": [], "detail": "does not fit even with every pauseOk module paused"}')
assert m.make_room("--drain", "tappaas1", True) is False, "impossible: nothing paused, False"
open(f"{d}/mm.log", "w").close()
with open(mm, "w") as f:   # ai does not start again
    f.write(f"#!/bin/sh\necho \"$*\" >> {d}/mm.log\n[ \"$1 $2\" = 'resume ai' ] && exit 1\nexit 0\n")
rr = m.resume_paused("test")
assert rr == {"resumed": ["wiki"], "not_resumed": ["ai"]}, f"resume: {rr}"
assert m.paused_by_update() == ["ai"], "one that did not resume stays on the list for the next run"
m.PAUSE_LIST.unlink()
assert m.resume_paused("test") == {"resumed": [], "not_resumed": []} and not m.PAUSE_LIST.exists()

# The patch pass makes room for a suspended module that does not fit.
open(f"{d}/mm.log", "w").close()
seq = iter(['{"status": "fail", "detail": "no room", "held": []}',
            '{"fits": false, "possible": true, "pause": ["wiki"], "detail": "fits once wiki is paused"}',
            '{"status": "pass", "held": []}'])
def _hm(*a, **k):
    class R: pass
    r = R(); r.stdout = next(seq); r.returncode = 0
    return r
_run = m.subprocess.run
m.subprocess.run = lambda args, **k: _hm() if "capacity" in args else _run(args, **k)
m.update_module = lambda name: True
r = m.patch_suspended(["media"], {"down": False}, True)
m.subprocess.run = _run
assert r["patched"] == ["media"] and m.paused_by_update() == ["wiki"], f"room made, then patched: {r} {m.paused_by_update()}"
assert open(f"{d}/mm.log").read().split("\n")[:3] == ["suspend wiki", "resume media", "suspend media"], open(f"{d}/mm.log").read()
m.PAUSE_LIST.unlink()

# The nodes the reboot pass will reboot, from its own plan.
rc = Path(d) / "reboot-cluster.sh"
rc.write_text("#!/bin/sh\nprintf '\\033[33m[Info]\\033[m   \\033[33m↻\\033[m tappaas2: 6.8.12-1 running, 6.8.12-4 installed — reboot needed\\n'\nprintf '[Info]   ↻ tappaas3: a running, b installed — reboot needed\\n'\n")
m.reboot_cluster_script = lambda: rc
assert m.nodes_needing_reboot() == ["tappaas2", "tappaas3"], f"plan: {m.nodes_needing_reboot()}"
m.update_module = _update

# #874: does a key stick hold the backup keys as they are — asked on every run.
bm = os.path.join(d, "bm")
def bstub(rc, out):
    with open(bm, "w") as f:
        f.write(f"#!/bin/sh\n[ \"$1 $2 $3\" = 'key status --json' ] || exit 2\nprintf '%s\\n' '{out}'\nexit {rc}\n")
    os.chmod(bm, 0o755)
os.environ["BACKUP_MANAGER_CMD"] = bm
bstub(0, '{"escrowed":4,"fingerprint":"ab","stick":{"fingerprint":"cd","written":"2026-10-20T10:00:00+02:00"},"current":false}')
bk = m.backup_key_status()
assert bk == {"current": False, "escrowed": 4, "stick_written": "2026-10-20T10:00:00+02:00"}, f"stale stick: {bk}"
bstub(0, '{"escrowed":4,"fingerprint":"ab","stick":null,"current":false}')
assert m.backup_key_status()["stick_written"] is None, "no stick ever written"
bstub(0, '{"escrowed":4,"fingerprint":null,"stick":null,"current":null}')
assert m.backup_key_status() is None, "a key that could not be read is not knowing — no claim either way"
bstub(1, "")
assert m.backup_key_status() is None, "a backup-manager that fails says nothing"
os.environ["BACKUP_MANAGER_CMD"] = os.path.join(d, "missing")
assert m.backup_key_status() is None, "a missing backup-manager never derails the summary"
w = m.backup_key_warnings({"current": False, "escrowed": 4, "stick_written": None})
assert w and w[-1].startswith("Write one now"), f"no stick ever: write one, not 'again': {w}"
w = m.backup_key_warnings({"current": False, "escrowed": 4, "stick_written": "2026-10-20T10:00:00+02:00"})
assert "2026-10-20" in w[0] and w[-1].startswith("Write the sticks again"), f"stale stick: {w}"
assert m.backup_key_warnings({"current": True, "escrowed": 4, "stick_written": "x"}) == [], "current: silent"
assert m.backup_key_warnings(None) == [], "unknown: silent"
PY
    then
        passed=$((passed + 1))
    else
        echo "  ✗ #517 shared-dependency invariant unit test FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ #517 invariant unit test skipped (source or env python not found)"
fi

# ── 4a) Unit: a graceful stop (site-manager update --stop) ───────────
# The request names the run by its InvocationID. Asked while "b" updates, b
# finishes and c, d are not attempted; the request is consumed. A request for
# another run, or a run without an InvocationID, stops nothing, and the stale
# file is removed.
if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PY'
import importlib.util, json, os, sys, tempfile, logging
from pathlib import Path
logging.disable(logging.CRITICAL)
spec = importlib.util.spec_from_file_location("m", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.check_shared_dependencies = lambda: []
m.STOP_PATH = Path(tempfile.mkdtemp()) / ".update-stop"
def newdep():
    return {"down": False, "culprit": None, "last_good": None, "failures": [], "evidence": {}}
def ask(inv):
    m.STOP_PATH.write_text(json.dumps({"requestedBy": "erik", "at": "2026-10-27T20:00:00Z", "invocation": inv}))

os.environ["INVOCATION_ID"] = "run-1"
done = []
def upd(name):
    done.append(name)
    if name == "b":
        ask("run-1")          # the operator asks while b is updating
    return True
m.update_module = upd
failed = []; dep = newdep()
na = m.run_update_phase(["a", "b", "c", "d"], "app", failed, dep)
assert done == ["a", "b"], f"b finishes, nothing after: {done}"
assert na == ["c", "d"], f"the rest is not attempted: {na}"
assert dep["stop"]["after_module"] == "b" and dep["stop"]["requestedBy"] == "erik", dep
assert not m.STOP_PATH.exists(), "the request is consumed"
na2 = m.run_update_phase(["e"], "app", failed, dep)
assert na2 == ["e"], "a later phase of the same run stays stopped"
assert m.stopping(dep) is True

# Asked before the first module: nothing is updated.
m.update_module = lambda name: done.append(name) or True
done.clear(); ask("run-1"); dep = newdep()
na = m.run_update_phase(["a", "b"], "foundation", [], dep)
assert done == [] and na == ["a", "b"] and dep["stop"]["after_module"] is None, (done, na, dep)

# A request for another run is stale: it stops nothing and is removed.
done.clear(); ask("run-0"); dep = newdep()
na = m.run_update_phase(["a", "b"], "app", [], dep)
assert done == ["a", "b"] and na == [] and "stop" not in dep, (done, na, dep)
assert not m.STOP_PATH.exists(), "the stale request is removed"

# A run with no InvocationID (by hand, outside the unit) ignores requests.
del os.environ["INVOCATION_ID"]
m.update_module = lambda name: True
ask("run-1"); dep = newdep()
assert m.run_update_phase(["a"], "app", [], dep) == [] and "stop" not in dep

# The <N> priority code only when stdout IS the journal stream: a console job
# inherits JOURNAL_STREAM from the console's unit while its stdout is a pipe.
import logging as _lg, sys as _sys
rec = _lg.LogRecord("x", _lg.INFO, "", 0, "hello", None, None)
os.environ["JOURNAL_STREAM"] = "1:2"; os.environ["INVOCATION_ID"] = "run-1"
line = m.SystemdPriorityFormatter("%(message)s").format(rec)
assert not line.startswith("<6>") and line.endswith("hello"), f"a pipe gets no priority code: {line!r}"
st = os.fstat(_sys.stdout.fileno()); os.environ["JOURNAL_STREAM"] = f"{st.st_dev}:{st.st_ino}"
assert m.SystemdPriorityFormatter("%(message)s").format(rec).startswith("<6>"), "the journal stream does"
del os.environ["JOURNAL_STREAM"]; del os.environ["INVOCATION_ID"]
PY
    then
        passed=$((passed + 1))
    else
        echo "  ✗ graceful stop unit test FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ graceful stop unit test skipped (source or env python not found)"
fi

# ── 5) Unit: preflight guard refuses root (#533) ─────────────────────
# require_operator() must exit(1) when euid is 0 (a manual `sudo update-tappaas`)
# and be a no-op otherwise. os.geteuid is monkeypatched so the test needs no
# actual root.
if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PY'
import importlib.util, sys, logging
logging.disable(logging.CRITICAL)
spec = importlib.util.spec_from_file_location("m", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

# non-root euid -> returns without raising
m.os.geteuid = lambda: 1000
m.require_operator()

# root euid -> SystemExit(1)
m.os.geteuid = lambda: 0
raised = None
try:
    m.require_operator()
except SystemExit as e:
    raised = e
assert raised is not None and raised.code == 1, f"root must exit(1), got {raised!r}"
PY
    then
        passed=$((passed + 1))
    else
        echo "  ✗ #533 require_operator guard unit test FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ #533 guard unit test skipped (source or env python not found)"
fi

# ── 6) Unit: Phase 0 control-plane refresh classification (#595) ─────
# refresh_control_plane() maps the script's exit code to the word that reaches
# the summary and last-update-result.json. rc 10 must read "stale" and NOT halt
# the sweep; a missing script (a checkout predating it) must read "skipped", not
# "failed" — the old pre-update.sh still does the refresh on such a system.
if [[ -f "$main_py" && -x "$py" ]]; then
    if "$py" - "$main_py" <<'PYCP'
import importlib.util, sys, logging
logging.disable(logging.CRITICAL)
spec = importlib.util.spec_from_file_location("m", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

class R:
    def __init__(self, rc): self.returncode = rc

m.os.path.exists = lambda p: True

m.subprocess.run = lambda argv, **kw: R(0)
assert m.refresh_control_plane() == "refreshed", "rc 0 is a clean refresh"

# rc 10 == built, but a component group failed: the bins are STALE. Reported,
# never fatal — the previous build still works and the sweep must go on.
m.subprocess.run = lambda argv, **kw: R(m.REFRESH_RC_STALE)
assert m.refresh_control_plane() == "stale", "rc 10 is stale, not failed"

m.subprocess.run = lambda argv, **kw: R(1)
assert m.refresh_control_plane() == "failed", "any other non-zero rc is a failure"

def boom(argv, **kw): raise OSError("no such file")
m.subprocess.run = boom
assert m.refresh_control_plane() == "failed", "an unrunnable refresh is a failure"

# A checkout that predates the script: not an error — the old pre-update.sh
# still refreshes inline, and its pull is what puts the script on disk.
m.os.path.exists = lambda p: False
m.subprocess.run = lambda argv, **kw: R(0)
assert m.refresh_control_plane() == "skipped", "a missing script is skipped, not failed"
PYCP
    then
        passed=$((passed + 1))
    else
        echo "  ✗ #595 control-plane refresh classification unit test FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ #595 refresh classification unit test skipped (source or env python not found)"
fi

# ── 7) Unit: src/tests (python -m unittest) ──────────────────────────
# The scheduler (modules side by side by dependsOn), the concurrency default,
# per-module output and the cluster-node group with its quorum tripwire. They
# read only this source tree, so the update's runtime-only tests skip them.
if [[ "${TAPPAAS_TEST_RUNTIME_ONLY:-0}" == "1" ]]; then
    echo "  ⊘ src/tests unit tests skipped (--runtime-only: live checks only)"
elif [[ -d "$here/src/tests" && -x "$py" ]]; then
    if _ut="$(cd "$here/src" && "$py" -m unittest discover -s tests 2>&1)"; then
        passed=$((passed + 1))
    else
        printf '%s\n' "${_ut}" | tail -20
        echo "  ✗ src/tests unit tests FAILED"
        failed=$((failed + 1))
    fi
else
    echo "  ⊘ src/tests unit tests skipped (source or env python not found)"
fi

echo "update-tappaas test: $passed passed, $failed failed"
[[ "$failed" -eq 0 ]]
