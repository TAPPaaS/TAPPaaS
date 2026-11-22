#!/usr/bin/env bash
#
# test-node-mail.sh — cluster/setup-node-mail.sh (#946) against a fake Postfix.
#
# What it proves: a hash: alias map on a Postfix that no longer reads it is
# moved to the default type, a missing or stale alias database is rebuilt,
# Postfix is reloaded after a change only, check changes nothing, a second
# apply changes nothing, and a node without Postfix is left alone.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
S="${HERE}/../setup-node-mail.sh"
PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/nodemail.XXXXXX")"; trap 'rm -rf "${T}"' EXIT INT TERM
mkdir -p "${T}/bin" "${T}/etc"

# postconf: main.cf is a key=value file; -m lists FAKE_TYPES.
cat > "${T}/bin/postconf" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  -m) printf '%s\n' ${FAKE_TYPES} ;;
  -h) sed -n "s|^$2=||p" "${FAKE_MAINCF}" ;;
  -e) k="${2%%=*}"; grep -v "^${k}=" "${FAKE_MAINCF}" > "${FAKE_MAINCF}.n"; echo "$2" >> "${FAKE_MAINCF}.n"; mv "${FAKE_MAINCF}.n" "${FAKE_MAINCF}" ;;
esac
FAKE
# newaliases: builds <file>.<suffix of the configured type>.
cat > "${T}/bin/newaliases" <<'FAKE'
#!/usr/bin/env bash
[[ -n "${FAKE_NEWALIASES_FAIL:-}" ]] && exit 1
for item in $(sed -n 's|^alias_database=||p' "${FAKE_MAINCF}" | tr ',' ' '); do
  t="${item%%:*}"; f="${item#*:}"
  case "$t" in hash) touch "$f.db" ;; lmdb) touch "$f.lmdb" ;; esac
done
echo newaliases >> "${FAKE_CALLS}"
FAKE
chmod +x "${T}/bin/"*
export PATH="${T}/bin:${PATH}" FAKE_MAINCF="${T}/main.cf" FAKE_CALLS="${T}/calls" \
       TAPPAAS_POSTFIX_RELOAD="touch ${T}/reloaded"
A="${T}/etc/aliases"
run() { bash "${S}" "$@" 2>&1; }
reset() {
    rm -f "${T}/reloaded" "${T}/calls" "${A}" "${A}.db" "${A}.lmdb"
    printf 'root: owner@example.org\n' > "${A}"
    printf 'default_database_type=%s\nalias_maps=%s\nalias_database=%s\n' "$1" "$2" "$3" > "${FAKE_MAINCF}"
}

# 1. Debian 13's Postfix: no hash, a main.cf that still names it
export FAKE_TYPES="lmdb cdb texthash inline"
reset lmdb "hash:${A}" "hash:${A}"
out="$(run check)"; rc=$?
ck "check: the unreadable type is reported (exit 1)" "1" "${rc}"
ck "…naming the map and the type to use" "yes" "$(grep -q "alias_maps names a map type this Postfix cannot read: hash:${A} (use lmdb)" <<<"${out}" && echo yes || echo no)"
ck "…and changes nothing" "hash:${A} no" "$(sed -n 's|^alias_maps=||p' "${FAKE_MAINCF}") $([[ -e ${T}/reloaded ]] && echo yes || echo no)"
out="$(run apply)"; rc=$?
ck "apply succeeds" "0" "${rc}"
ck "…the alias map moves to lmdb, the same file" "lmdb:${A} lmdb:${A}" \
   "$(sed -n 's|^alias_maps=||p' "${FAKE_MAINCF}") $(sed -n 's|^alias_database=||p' "${FAKE_MAINCF}")"
ck "…the database is built" "yes" "$([[ -f ${A}.lmdb ]] && echo yes || echo no)"
ck "…Postfix is reloaded" "yes" "$([[ -e ${T}/reloaded ]] && echo yes || echo no)"
ck "…and it says what it did" "yes" "$(grep -q "alias_maps: hash:${A} → lmdb:${A}" <<<"${out}" && grep -q 'alias database rebuilt' <<<"${out}" && echo yes || echo no)"
rm -f "${T}/reloaded" "${T}/calls"
out="$(run apply)"; rc=$?
ck "a second apply changes nothing, says nothing" "0||no" "${rc}|${out}|$([[ -e ${T}/reloaded ]] && echo yes || echo no)"
ck "…and check is clean" "0" "$(run check >/dev/null; echo $?)"

# 2. the type is fine, the database is missing (or older than /etc/aliases)
export FAKE_TYPES="hash btree lmdb"
reset hash "hash:${A}" "hash:${A}"
ck "a missing .db: check reports it" "1" "$(run check >/dev/null; echo $?)"
run apply >/dev/null
ck "…apply runs newaliases and reloads" "newaliases yes" "$(cat "${T}/calls") $([[ -e ${T}/reloaded ]] && echo yes || echo no)"
touch -t 202001010000 "${A}.db"
ck "an aliases file newer than its .db is stale" "1" "$(run check >/dev/null; echo $?)"

# 3. other maps in the list are kept as they are
export FAKE_TYPES="lmdb"
reset lmdb "hash:${A}, ldap:/etc/postfix/ldap-aliases.cf" "hash:${A}"
run apply >/dev/null
ck "only the unreadable entry changes" "lmdb:${A}, ldap:/etc/postfix/ldap-aliases.cf" "$(sed -n 's|^alias_maps=||p' "${FAKE_MAINCF}")"

# 4. newaliases fails: apply says so and exits 1
export FAKE_TYPES="hash"
reset hash "hash:${A}" "hash:${A}"
out="$(FAKE_NEWALIASES_FAIL=1 run apply)"; rc=$?
ck "newaliases failing: exit 1, said" "1 yes" "${rc} $(grep -q 'newaliases failed' <<<"${out}" && echo yes || echo no)"

# 5. no Postfix: nothing to do
# Hide only the directories holding postconf: a fixed PATH such as /usr/bin:/bin
# has no bash on NixOS (the mothership), and the test then fails on bash itself.
nopf="$(tr ':' '\n' <<<"${PATH}" | while IFS= read -r d; do [[ -x "${d}/postconf" ]] || printf '%s\n' "${d}"; done | paste -sd: -)"
out="$(PATH="${nopf}" "${BASH}" "${S}" apply 2>&1)"; rc=$?
ck "a node without postconf: exit 0, silent" "0|" "${rc}|${out}"

echo
echo "── ${PASS} passed, ${FAIL} failed ──"
[[ "${FAIL}" -eq 0 ]]
