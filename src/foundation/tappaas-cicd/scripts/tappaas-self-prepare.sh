#!/usr/bin/env bash
# tappaas-self-prepare.sh — the mothership's pull + relink + builds, before the sweep (ADR-017 D3).
#
# Second ExecStartPre line of update-tappaas.service, run as tappaas inside the
# unit's sandbox. It:
#   0. waits for a running console job (ADR-034 D4, the other direction): the
#      console starts no job while this unit is active, and this unit touches
#      nothing while the console's runner holds its lock. Bounded (2 h), then
#      it proceeds with a notice; a lock whose console is gone is ignored;
#   1. claims the one-shot request site-manager update wrote (D4):
#      config/.update-request.json → $RUNTIME_DIRECTORY/request.json, so the
#      request is consumed by exactly this run; one older than 10 min is dropped;
#   1b. licence-manager sync --nightly (never fatal; no call if never registered);
#   2. runs refresh-control-plane.sh (pull, hold-aware #653; relink ~/bin; builds)
#      and maps its exit code: 0 refreshed, 10 stale (non-fatal, #595),
#      12 a repository did not sync → fatal, 1 → fatal; when its own pull
#      changed the script, runs the new copy once more, without the pull;
#   3. runs the config migrations the refresh just pulled (ADR-025 D2, #652);
#   4. leaves $RUNTIME_DIRECTORY/prepared and control-plane for update-tappaas.
# A non-zero exit stops the unit before the rebuild and the sweep; OnFailure
# then mails the site owner (#651), naming the stage from config/.update-stage.
#
# Environment: RUNTIME_DIRECTORY (systemd), TAPPAAS_CONFIG_DIR,
#              TAPPAAS_REFRESH_CMD / TAPPAAS_MIGRATE_CMD / TAPPAAS_LICENCE_CMD (tests),
#              TAPPAAS_CONSOLE_JOB_LOCK (the console's lock file; default
#              /var/lib/tappaas/console/console-job.lock),
#              TAPPAAS_CONSOLE_JOB_WAIT (seconds, default 7200) and
#              TAPPAAS_CONSOLE_JOB_POLL (seconds, default 15)

set -euo pipefail

_here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
CONFIG_DIR="${TAPPAAS_CONFIG_DIR:-/home/tappaas/config}"
RUN_DIR="${RUNTIME_DIRECTORY:-/run/update-tappaas}"
REFRESH="${TAPPAAS_REFRESH_CMD:-${_here}/refresh-control-plane.sh}"
MIGRATE="${TAPPAAS_MIGRATE_CMD:-${_here}/run-migrations.sh}"
REQUEST="${CONFIG_DIR}/.update-request.json"
MAX_REQUEST_AGE=600
CONSOLE_LOCK="${TAPPAAS_CONSOLE_JOB_LOCK:-/var/lib/tappaas/console/console-job.lock}"
CONSOLE_WAIT="${TAPPAAS_CONSOLE_JOB_WAIT:-7200}"
CONSOLE_POLL="${TAPPAAS_CONSOLE_JOB_POLL:-15}"

# shellcheck source=../lib/common-install-routines.sh
. "$(dirname "${_here}")/lib/common-install-routines.sh"
echo prepare | tappaas_config_write "${CONFIG_DIR}/.update-stage"
mkdir -p "${RUN_DIR}"

# ── 0. a console job in flight ───────────────────────────────────────
# The console's runner writes ${CONSOLE_LOCK} while a write job runs (ui
# jobs.ts: the job's id and argv, the console's pid) and removes it after. The
# console refuses new jobs while this unit is active, so the wait ends.
wait_for_console_job() {
    local waited=0 pid what verb
    while [[ -f "${CONSOLE_LOCK}" ]]; do
        pid="$(jq -r '.pid // empty' "${CONSOLE_LOCK}" 2>/dev/null || true)"
        if [[ -n "${pid}" ]] && ! kill -0 "${pid}" 2>/dev/null; then
            warn "console job lock ${CONSOLE_LOCK} is held by pid ${pid}, which is gone: ignoring it"
            return 0
        fi
        # The job that started this very run (`site-manager update` from the
        # console) holds the lock while it follows the unit: waiting for it
        # would wait for ourselves.
        verb="$(jq -r '(.argv // [])[0:2] | join(" ")' "${CONSOLE_LOCK}" 2>/dev/null || true)"
        if [[ "${verb}" == "site-manager update" ]]; then
            info "the console job holding the lock is this run's requester (${verb}): not waiting for it"
            return 0
        fi
        if (( waited >= CONSOLE_WAIT )); then
            warn "a console job has run for ${waited}s (${CONSOLE_LOCK}): not waiting any longer, the sweep proceeds"
            return 0
        fi
        if (( waited % 300 == 0 )); then
            what="$(jq -r '((.argv // []) | join(" ")) + " (since " + (.started // "?") + ")"' "${CONSOLE_LOCK}" 2>/dev/null || echo "?")"
            info "waiting for the console job to finish: ${what}"
        fi
        sleep "${CONSOLE_POLL}"
        waited=$(( waited + CONSOLE_POLL ))
    done
}
wait_for_console_job

# ── 1. the request ───────────────────────────────────────────────────
if [[ -f "${REQUEST}" ]]; then
    age=$(( $(date +%s) - $(stat -c %Y "${REQUEST}") ))
    if (( age > MAX_REQUEST_AGE )); then
        warn "discarding a request written ${age}s ago (older than ${MAX_REQUEST_AGE}s): $(tr -d '\n' < "${REQUEST}")"
        rm -f "${REQUEST}"
    else
        mv -f "${REQUEST}" "${RUN_DIR}/request.json"
        debug "operator request: $(jq -c . "${RUN_DIR}/request.json" 2>/dev/null || echo unreadable)"
    fi
fi
if [[ "${TRIGGER_UNIT:-}" == "update-tappaas.timer" && -f "${RUN_DIR}/request.json" ]]; then
    # The timer's run is the scheduled pass; a request it happened to claim
    # belongs to an operator start and is not applied here.
    warn "ignoring an operator request picked up by the timer's run"
    rm -f "${RUN_DIR}/request.json"
fi
if [[ -f "${RUN_DIR}/request.json" ]] && [[ "$(jq -r '.noGitPull == true' "${RUN_DIR}/request.json" 2>/dev/null)" == "true" ]]; then
    export TAPPAAS_NO_GIT_PULL=1
fi

# ── 1b. the licence ──────────────────────────────────────────────────
# Before the pull, so the paid modules' repository has this night's token. A
# site that never registered makes no call; home out of reach, or anything
# else, never stops the night (the licence held stays as it is).
LICENCE="${TAPPAAS_LICENCE_CMD:-$(command -v licence-manager 2>/dev/null || true)}"
if [[ -n "${LICENCE}" ]]; then
    timeout 120 "${LICENCE}" sync --nightly || warn "licence-manager sync did not finish; the night goes on"
fi

# ── 2. refresh ───────────────────────────────────────────────────────
# The copy of the refresh that runs is the one on disk before its own pull. A
# release that changes it (adds a component to its build loop, as the console's
# ui/ did) would otherwise build by the old list: the rebuilt generation lacks
# the new component and the self-check rolls it back. So when the pull changed
# the script, the new copy runs once more for the relink and the builds, without
# pulling. Once: a second change is the next run's business.
refresh_sum() { sha256sum "${REFRESH}" 2>/dev/null | cut -d' ' -f1; }
refresh_before="$(refresh_sum)"
rc=0
"${REFRESH}" || rc=$?
if [[ "${rc}" == 0 || "${rc}" == 10 ]] && [[ "$(refresh_sum)" != "${refresh_before}" ]]; then
    info "the pull changed refresh-control-plane.sh: running the new copy for the relink and the builds"
    rc=0
    TAPPAAS_NO_GIT_PULL=1 "${REFRESH}" || rc=$?
fi
case "${rc}" in
    0)  state=refreshed ;;
    10) state=stale; warn "some components failed to build — their bins are STALE; the sweep continues" ;;
    12) fatal "a repository did not sync and holds no pull hold — no rebuild, no sweep on stale tooling"
        exit 1 ;;
    *)  fatal "refresh-control-plane.sh failed (rc ${rc}) — no rebuild, no sweep"
        exit 1 ;;
esac

# ── 3. config migrations (ADR-025 D2) ────────────────────────────────
# Here and nowhere else: the migrations are the ones the refresh above just
# pulled, and this is the last point before the rebuild and before the sweep
# reaches its first module. A failure stops the unit, so the site stays on the
# old code with a config that is untouched or restorable (D5).
echo migrate | tappaas_config_write "${CONFIG_DIR}/.update-stage"
if ! TAPPAAS_CONFIG_DIR="${CONFIG_DIR}" "${MIGRATE}"; then
    fatal "a config migration failed — no rebuild, no sweep"
    exit 1
fi

# ── 3b. the site's internal CA (ADR-043 D1) ──────────────────────────
# Before the rebuild, so this mothership's own trust holds it from the rebuild
# that follows: made later (pre-update), a site installed before ca-manager
# rebuilt first and distrusted its own CA for a night (hrossen, 2026-11-03).
# Idempotent; a failure costs the trust, not the run.
if [[ -x "${TAPPAAS_BIN:-/home/tappaas/bin}/ca-manager" ]]; then
    "${TAPPAAS_BIN:-/home/tappaas/bin}/ca-manager" init --no-rebuild >/dev/null 2>&1 \
        || warn "ca-manager init failed — guests keep the trust they have (ca-manager status)"
fi

# ── 4. hand over ─────────────────────────────────────────────────────
echo "${state}" > "${RUN_DIR}/control-plane"
: > "${RUN_DIR}/prepared"
echo rebuild | tappaas_config_write "${CONFIG_DIR}/.update-stage"
debug "tappaas-self-prepare: control plane ${state}"
