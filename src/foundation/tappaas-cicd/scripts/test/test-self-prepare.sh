#!/usr/bin/env bash
# test-self-prepare.sh — update-tappaas.service's prepare step (ADR-017 D3/D4).
# A stub refresh stands in for refresh-control-plane.sh: it records whether the
# pull was skipped and exits with the code the case asks for.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
P="${HERE}/../tappaas-self-prepare.sh"

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ✓ $1"; pass=$((pass+1)); else echo "  ✗ $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi; }

# HERMETIC, deliberately. tappaas-self-prepare.sh reads both of these from the
# environment, and this suite runs INSIDE update-tappaas.service during the
# nightly sweep — where systemd sets TRIGGER_UNIT=update-tappaas.timer for a
# timer-triggered run. The script then correctly discards the operator request
# (ADR-017 D4), and the request cases below failed on every scheduled run while
# passing every time a human started the unit by hand. One site's canary caught
# it; nothing else would have.
unset TRIGGER_UNIT TAPPAAS_NO_GIT_PULL

d="$(mktemp -d)"; trap 'rm -rf "${d}"' EXIT
mkdir -p "${d}/config"
cat > "${d}/refresh" <<'STUB'
#!/usr/bin/env bash
echo "${TAPPAAS_NO_GIT_PULL:-0}" > "${STUB_SEEN}"
echo "${TAPPAAS_NO_GIT_PULL:-0}" >> "${STUB_SEEN}.runs"
# STUB_CHANGE=1: the run replaces this file, as the pull replaces the real one
if [[ -n "${STUB_CHANGE:-}" ]]; then
  cp "$0" "$0.new" && echo "# changed $$" >> "$0.new" && mv -f "$0.new" "$0"
fi
exit "${STUB_RC:-0}"
STUB
chmod +x "${d}/refresh"
cat > "${d}/migrate" <<'STUB'
#!/usr/bin/env bash
echo "${TAPPAAS_CONFIG_DIR}" > "${STUB_MIG_SEEN}"
exit "${STUB_MIG_RC:-0}"
STUB
chmod +x "${d}/migrate"
export TAPPAAS_CONFIG_DIR="${d}/config" TAPPAAS_REFRESH_CMD="${d}/refresh" STUB_SEEN="${d}/seen"
export TAPPAAS_MIGRATE_CMD="${d}/migrate" STUB_MIG_SEEN="${d}/mig-seen"
# The licence call is a stub too: a registered mothership running this suite
# must not call home.
cat > "${d}/licence" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${STUB_LIC_SEEN}"
exit "${STUB_LIC_RC:-0}"
STUB
chmod +x "${d}/licence"
export TAPPAAS_LICENCE_CMD="${d}/licence" STUB_LIC_SEEN="${d}/lic-seen"
run() { rm -rf "${d}/run"; RUNTIME_DIRECTORY="${d}/run" bash "${P}" >/dev/null 2>&1; echo $?; }

# refreshed, no request
ck "rc 0 → the step succeeds"      0 "$(STUB_RC=0 run)"
ck "…and hands over 'refreshed'"   refreshed "$(cat "${d}/run/control-plane" 2>/dev/null)"
ck "…with the prepared marker"     yes "$([[ -e "${d}/run/prepared" ]] && echo yes)"
ck "…and the next stage recorded"  rebuild "$(cat "${d}/config/.update-stage")"
ck "…and the pull is not skipped"  0 "$(cat "${STUB_SEEN}")"

ck "…and the licence synced, as the night does" "sync --nightly" "$(tail -1 "${d}/lic-seen" 2>/dev/null)"
ck "a failed licence sync does not stop the night" 0 "$(STUB_LIC_RC=1 STUB_RC=0 run)"
ck "…the refresh still ran"        refreshed "$(cat "${d}/run/control-plane" 2>/dev/null)"

# the config migrations run between the refresh and the hand-over (ADR-025 D2)
ck "…and the migrations ran"       "${d}/config" "$(cat "${d}/mig-seen" 2>/dev/null)"

# a failed migration stops the unit before the rebuild and the sweep (D5)
rm -f "${d}/mig-seen"
ck "a failed migration fails the unit" 1 "$(STUB_MIG_RC=1 STUB_RC=0 run)"
ck "…no prepared marker"           no "$([[ -e "${d}/run/prepared" ]] && echo yes || echo no)"
ck "…stage stays 'migrate'"        migrate "$(cat "${d}/config/.update-stage")"
rm -f "${d}/mig-seen"
# a refresh that never succeeded must not reach the migrations
ck "rc 12 → fails before the migrations" 1 "$(STUB_RC=12 run)"
ck "…the migrations did not run"   no "$([[ -e "${d}/mig-seen" ]] && echo yes || echo no)"

# stale builds are not fatal (#595)
ck "rc 10 → succeeds"              0 "$(STUB_RC=10 run)"
ck "…as 'stale'"                   stale "$(cat "${d}/run/control-plane")"

# a repository that did not sync, or an unusable checkout, is fatal
ck "rc 12 → fails the unit"        1 "$(STUB_RC=12 run)"
ck "…no prepared marker"           no "$([[ -e "${d}/run/prepared" ]] && echo yes || echo no)"
ck "…stage stays 'prepare'"        prepare "$(cat "${d}/config/.update-stage")"
ck "rc 1 → fails the unit"         1 "$(STUB_RC=1 run)"

# the request: claimed once, noGitPull applied
echo '{"force": false, "noGitPull": true, "requestedBy": "lars"}' > "${d}/config/.update-request.json"
ck "a request is claimed"          0 "$(STUB_RC=0 run)"
ck "…moved into the run directory" lars "$(jq -r .requestedBy "${d}/run/request.json")"
ck "…and gone from config"         gone "$([[ -e "${d}/config/.update-request.json" ]] && echo left || echo gone)"
ck "…noGitPull skips the pull"     1 "$(cat "${STUB_SEEN}")"

# the timer's run is the scheduled pass: a request it meets is not applied
echo '{"noGitPull": true}' > "${d}/config/.update-request.json"
ck "a timer run ignores a request" 0 "$(TRIGGER_UNIT=update-tappaas.timer STUB_RC=0 run)"
ck "…pull not skipped"             0 "$(cat "${STUB_SEEN}")"
ck "…request not kept"             gone "$([[ -e "${d}/run/request.json" ]] && echo left || echo gone)"

# a stale request is dropped
echo '{"noGitPull": true}' > "${d}/config/.update-request.json"
touch -d '-1 hour' "${d}/config/.update-request.json"
ck "an old request is discarded"   0 "$(STUB_RC=0 run)"
ck "…not applied"                  0 "$(cat "${STUB_SEEN}")"
ck "…and removed"                  gone "$([[ -e "${d}/config/.update-request.json" ]] && echo left || echo gone)"

# The regression itself: an ambient TRIGGER_UNIT must not reach the cases that
# do not set one. Re-running the whole suite under it is the honest check, but a
# single case carries the meaning — a claimed request survives a sweep-shaped
# environment.
echo '{"noGitPull": true, "requestedBy": "lars"}' > "${d}/config/.update-request.json"
ck "an ambient TRIGGER_UNIT does not leak into a manual run" \
   lars "$(TRIGGER_UNIT=update-tappaas.timer bash -c 'unset TRIGGER_UNIT; rm -rf "$1/run"; RUNTIME_DIRECTORY="$1/run" bash "$2" >/dev/null 2>&1; jq -r .requestedBy "$1/run/request.json" 2>/dev/null' _ "${d}" "${P}")"

# ── a pull that changes the refresh itself ────────────────────────────
# The new copy runs once more for the relink and the builds, without the pull;
# a copy that changes on every run still runs only twice.
runs() { tr '\n' ' ' < "${STUB_SEEN}.runs" 2>/dev/null; }
rm -f "${d}/config/.update-request.json" "${STUB_SEEN}.runs"
ck "an unchanged refresh runs once"        "0 " "$(STUB_RC=0 run >/dev/null; runs)"
rm -f "${STUB_SEEN}.runs"
ck "a changed refresh runs again, no pull" "0 1 " "$(STUB_CHANGE=1 STUB_RC=0 run >/dev/null; runs)"
ck "…and the step succeeds"                refreshed "$(cat "${d}/run/control-plane" 2>/dev/null)"
rm -f "${STUB_SEEN}.runs"
ck "a stale build that changed it: again"  "0 1 " "$(STUB_CHANGE=1 STUB_RC=10 run >/dev/null; runs)"
rm -f "${STUB_SEEN}.runs"
ck "a failed sync is not run again"        "1|0 " "$(STUB_CHANGE=1 STUB_RC=12 run)|$(runs)"
rm -f "${STUB_SEEN}.runs"

# ── the console's job lock (ADR-034 D4, the other direction) ──────────
# While the console's runner holds its lock the step waits, bounded; a lock
# whose console is gone is ignored; one released mid-wait ends the wait.
export TAPPAAS_CONSOLE_JOB_LOCK="${d}/console-job.lock" TAPPAAS_CONSOLE_JOB_POLL=1
rm -f "${d}/config/.update-request.json"
printf '{"id":"j1","argv":["module-manager","reconcile","immich","--apply"],"started":"2026-10-18T10:00:00Z","pid":%s}\n' "$$" > "${d}/console-job.lock"
SECONDS=0
ck "a held lock: the step waits up to the bound, then proceeds" 0 "$(TAPPAAS_CONSOLE_JOB_WAIT=2 STUB_RC=0 run)"
ck "…having waited for it"            yes "$([[ ${SECONDS} -ge 2 ]] && echo yes || echo no)"
( sleep 2; rm -f "${d}/console-job.lock" ) &
_rm=$!
SECONDS=0
ck "a lock released during the wait: the step proceeds then" 0 "$(TAPPAAS_CONSOLE_JOB_WAIT=60 STUB_RC=0 run)"
wait "${_rm}" 2>/dev/null
ck "…well before the bound"           yes "$([[ ${SECONDS} -lt 20 ]] && echo yes || echo no)"
printf '{"id":"j3","argv":["site-manager","update"],"started":"2026-10-30T15:47:00Z","pid":%s}\n' "$$" > "${d}/console-job.lock"
ck "a lock held by site-manager update, this run's requester, is not waited for" 0 "$(TAPPAAS_CONSOLE_JOB_WAIT=60 STUB_RC=0 run)"
rm -f "${d}/console-job.lock"
printf '{"id":"j2","pid":4194305}\n' > "${d}/console-job.lock"
SECONDS=0
ck "a lock whose console is gone is ignored" 0 "$(TAPPAAS_CONSOLE_JOB_WAIT=60 STUB_RC=0 run)"
ck "…at once"                         yes "$([[ ${SECONDS} -lt 5 ]] && echo yes || echo no)"
rm -f "${d}/console-job.lock"

echo "── summary: ${pass} pass, ${fail} fail ──"
[[ "${fail}" -eq 0 ]]
