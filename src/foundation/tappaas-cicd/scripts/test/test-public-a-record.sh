#!/usr/bin/env bash
# test-public-a-record.sh — public_a_record asks the zone's authoritative
# nameservers, found by walking up the name's labels, and their answer is the
# verdict: a public resolver's stale negative cache cannot hide a record that
# exists. Public resolvers are asked only when no authoritative server answers,
# and a SERVFAIL/REFUSED is "could not check" (2), never "no record" (1).
#
# dig is stubbed from a small table; no network.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${HERE}/../../lib/common-install-routines.sh"
[[ -f "${LIB}" ]] || { echo "common-install-routines.sh not found — cannot run here."; exit 77; }
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: $1 (got '$2', want '$3')"; fi; }

# The stub's world: zone example.org served by ns1/ns2.example.org (NS_STATE:
# ok | servfail | down); the public resolvers answer from PUB_STATE (stale =
# NXDOMAIN for every name below the zone, ok = the truth, servfail, down).
# Names in the zone: www, biz.sub (sub.example.org is not a zone).
mkdir -p "${W}/bin"
cat > "${W}/bin/dig" <<'STUB'
#!/usr/bin/env bash
type="" name="" server="" short=0
for a in "$@"; do
    case "$a" in
        @*) server="${a#@}" ;;
        +short) short=1 ;;
        +*) ;;
        A|NS) type="$a" ;;
        *) name="${a%.}" ;;
    esac
done
echo "${type} ${name} @${server:-local}" >> "${DIG_LOG}"
truth() {   # the zone's real A records
    case "$1" in www.example.org|biz.sub.example.org|example.org) echo "192.0.2.10" ;; esac
}
reply() {   # reply <status> [address]; +short prints the values only
    if [[ ${short} -eq 1 ]]; then [[ -n "${2:-}" ]] && echo "$2"; return 0; fi
    echo ";; ->>HEADER<<- opcode: QUERY, status: $1, id: 1"
    [[ -n "${2:-}" ]] && printf '%s.\t300\tIN\tA\t%s\n' "${name}" "$2"
    return 0
}
if [[ "${type}" == NS ]]; then
    if [[ "${name}" == example.org ]]; then
        if [[ ${short} -eq 1 ]]; then printf 'ns1.example.org.\nns2.example.org.\n'
        else printf 'example.org.\t3600\tIN\tNS\tns1.example.org.\nexample.org.\t3600\tIN\tNS\tns2.example.org.\n'; fi
    fi
    exit 0
fi
case "${server}" in
    ns1.example.org) state="${NS_STATE:-ok}" ;;
    ns2.example.org) state="${NS2_STATE:-${NS_STATE:-ok}}" ;;
    *) state="${PUB_STATE:-ok}" ;;
esac
case "${state}" in
    down) exit 9 ;;
    servfail) reply SERVFAIL ;;
    stale) reply NXDOMAIN ;;
    ok) a="$(truth "${name}")"; if [[ -n "$a" ]]; then reply NOERROR "$a"; else reply NXDOMAIN; fi ;;
esac
STUB
chmod +x "${W}/bin/dig"
export PATH="${W}/bin:${PATH}" DIG_LOG="${W}/dig.log"

# shellcheck source=../../lib/common-install-routines.sh disable=SC1091
. "${LIB}"

run() {   # run <name> → "rc answer"
    local out rc=0
    : > "${DIG_LOG}"
    out="$(public_a_record "$1")" || rc=$?
    echo "${rc} ${out}"
}

# 1. A record that exists, behind a stale public negative cache: authoritative wins.
NS_STATE=ok PUB_STATE=stale; export NS_STATE PUB_STATE
ck "existing name, stale public cache"        "$(run www.example.org)"      "0 192.0.2.10"
ck "public resolvers not asked"               "$(grep -c '@1.1.1.1\|@8.8.8.8' "${DIG_LOG}")" "0"
# 2. Two labels below the zone: the walk finds example.org.
ck "name two labels below the zone"           "$(run biz.sub.example.org)"  "0 192.0.2.10"
ck "walk asked sub.example.org then example.org" \
   "$(grep '^NS' "${DIG_LOG}" | awk '{print $2}' | tr '\n' ' ')" "biz.sub.example.org sub.example.org example.org "
# 3. The zone apex and a trailing dot.
ck "zone apex"                                "$(run example.org)"          "0 192.0.2.10"
ck "trailing dot"                             "$(run www.example.org.)"     "0 192.0.2.10"
# 4. A name the authoritative servers do not have: 1, without asking the public resolvers.
NS_STATE=ok PUB_STATE=ok
ck "absent name"                              "$(run nope.example.org)"     "1 "
ck "absent: public resolvers not asked"       "$(grep -c '@1.1.1.1\|@8.8.8.8' "${DIG_LOG}")" "0"
# 5. Authoritative servers fail: fall back to public resolvers.
NS_STATE=servfail PUB_STATE=ok
ck "authoritative SERVFAIL, public answers"   "$(run www.example.org)"      "0 192.0.2.10"
NS_STATE=down PUB_STATE=ok
ck "authoritative down, public answers"       "$(run www.example.org)"      "0 192.0.2.10"
NS_STATE=down PUB_STATE=ok
ck "authoritative down, public says absent"   "$(run nope.example.org)"     "1 "
# 6. Nothing answers usefully: 2, never 1.
NS_STATE=servfail PUB_STATE=servfail
ck "every server SERVFAIL → could not check"  "$(run www.example.org)"      "2 "
NS_STATE=down PUB_STATE=down
ck "no server reachable → could not check"    "$(run www.example.org)"      "2 "

# 7. public_a_record_everywhere: every authoritative server that answers must
# hold the record. ns2 still NXDOMAIN (the provider has not published to it yet)
# is "not yet", though ns1 has it — public_a_record would already say yes.
run_all() { local out rc=0; : > "${DIG_LOG}"; out="$(public_a_record_everywhere "$1")" || rc=$?; echo "${rc} ${out}"; }
NS_STATE=ok NS2_STATE=stale PUB_STATE=ok; export NS2_STATE
ck "one server has the new record: public_a_record says yes" "$(run www.example.org)" "0 192.0.2.10"
ck "…everywhere says not yet"                 "$(run_all www.example.org)"  "1 "
NS_STATE=ok NS2_STATE=ok
ck "everywhere: both servers have it"         "$(run_all www.example.org)"  "0 192.0.2.10"
ck "…both were asked"                         "$(grep -c '^A www.example.org @ns' "${DIG_LOG}")" "2"
NS_STATE=ok NS2_STATE=down
ck "everywhere: an unreachable server is left out" "$(run_all www.example.org)" "0 192.0.2.10"
NS_STATE=down NS2_STATE=down PUB_STATE=ok
ck "everywhere: none reachable → public resolvers" "$(run_all www.example.org)" "0 192.0.2.10"
NS_STATE=ok NS2_STATE=ok
ck "everywhere: absent name"                  "$(run_all nope.example.org)" "1 "
unset NS2_STATE

echo "test-public-a-record: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
