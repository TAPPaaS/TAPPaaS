#!/usr/bin/env bash
# test-update-module-provider-lock.sh — run_provider_service (update-module.sh
# Step 3.5) takes the per-provider lock only in a parallel sweep. Offline.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPD="${HERE}/../../manager/module-manager/update-module.sh"
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

FN="$(sed -n '/^run_provider_service() {/,/^}/p' "${UPD}")"
ck "run_provider_service extracts" "yes" "$([[ -n "${FN}" ]] && echo yes || echo no)"
eval "${FN}"

T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
LOG="${T}/log"
mkdir -p "${T}/bin"
# A stand-in flock: records the lock file and the held mark, then runs the rest.
cat > "${T}/bin/flock" <<EOF
#!/usr/bin/env bash
printf 'flock %s held=%s\n' "\$3" "\${TAPPAAS_PROVIDER_LOCK_HELD:-}" >> "${LOG}"
shift 3
exec "\$@"
EOF
cat > "${T}/svc.sh" <<EOF
#!/usr/bin/env bash
printf 'svc %s\n' "\$1" >> "${LOG}"
exit \${SVC_RC:-0}
EOF
chmod +x "${T}/bin/flock" "${T}/svc.sh"
export PATH="${T}/bin:${PATH}" TAPPAAS_LOCK_DIR="${T}/locks"

unset TAPPAAS_PROVIDER_LOCKS TAPPAAS_PROVIDER_LOCK_HELD
: > "${LOG}"; run_provider_service network "${T}/svc.sh" app; rc=$?
ck "serial sweep: no lock" "svc app" "$(cat "${LOG}")"
ck "serial sweep: rc 0" "0" "${rc}"

export TAPPAAS_PROVIDER_LOCKS=1
: > "${LOG}"; run_provider_service network "${T}/svc.sh" app
ck "parallel sweep: the provider's lock, marked held" \
   "flock ${T}/locks/provider-network.lock held=network|svc app" "$(paste -sd'|' - < "${LOG}")"

: > "${LOG}"; SVC_RC=3 run_provider_service network "${T}/svc.sh" app; rc=$?
ck "parallel sweep: the script's failure comes through" "3" "${rc}"

: > "${LOG}"; run_provider_service templates "${T}/svc.sh" app
ck "templates: never locked" "svc app" "$(cat "${LOG}")"

: > "${LOG}"; TAPPAAS_PROVIDER_LOCK_HELD=identity,network run_provider_service network "${T}/svc.sh" app
ck "already held: not taken again" "svc app" "$(cat "${LOG}")"

: > "${LOG}"; TAPPAAS_PROVIDER_LOCK_HELD=identity run_provider_service network "${T}/svc.sh" app
ck "another held: this one added" "flock ${T}/locks/provider-network.lock held=identity,network|svc app" \
   "$(paste -sd'|' - < "${LOG}")"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
