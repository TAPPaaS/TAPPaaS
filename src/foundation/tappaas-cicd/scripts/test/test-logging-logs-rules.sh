#!/usr/bin/env bash
# test-logs-rules.sh — logging:logs reconciles a consumer's firewall rules on
# install, and on update leaves that to the consumer's own network:rules.
# Offline: the rules update and the config reader are stubs.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
LOG="${T}/log"
cat > "${T}/rules-update.sh" <<EOF
#!/usr/bin/env bash
echo "rules \$1" >> "${LOG}"
EOF
chmod +x "${T}/rules-update.sh"

run() {  # run <deps-json> <args...> → what the rules update saw
    : > "${LOG}"
    (
        export TAPPAAS_BIN="${HERE}/../../lib"
        # shellcheck source=../../../logging/services/logs/_common.sh disable=SC1091
        . "${HERE}/../../../logging/services/logs/_common.sh" app >/dev/null 2>&1
        _RULES_UPDATE="${T}/rules-update.sh"
        read_module_config() { printf '{"dependsOn":%s}\n' "${DEPS}"; }
        logs_reconcile_consumer_rules "$@" >/dev/null 2>&1
    )
    cat "${LOG}"
}

ck "install: rules reconciled" "rules app" "$(DEPS='["cluster:vm","network:rules"]' run strict)"
ck "update with network:rules: left to the consumer's own" "" "$(DEPS='["cluster:vm","network:rules"]' run strict update)"
ck "no mode given: rules reconciled (unchanged)" "rules app" "$(DEPS='["network:rules"]' run)"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
