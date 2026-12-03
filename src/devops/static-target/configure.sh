#!/usr/bin/env bash
# configure.sh — the one command a Stack manager's key may run on a
# static-target (its stackCredential: the stack-target user's line forces
# `sudo -n /var/lib/static-target/bin/configure`). It reads one JSON object on
# standard input, so no token is ever on a command line:
#   {"action":"set", "repository":"<owner>/<repo>", "line":"staging|stable", "store":"<key>",
#    "artifactUrl":"https://…", "artifactToken":"…", "forgeUrl":"…", "forgeToken":"…", "hold":true|false,
#    "siteUrl":"http(s)://…"}
#       what to follow, and the two tokens; then a pass at once
#   {"action":"install", "commit":"<hex>"}   an operator's word: install this build (with hold)
#   {"action":"show"}                        what it follows and where it stands; never a token
set -euo pipefail
STATE="${STATIC_TARGET_STATE:-/var/lib/static-target}"
in="$(head -c 65536)"
say() { echo "$*" >&2; }
jq -e 'type == "object"' >/dev/null 2>&1 <<<"${in}" || { say "configure: one JSON object on standard input"; exit 2; }
action="$(jq -r '.action // ""' <<<"${in}")"
start() { [[ -n "${STATIC_TARGET_NO_SYSTEMCTL:-}" ]] || systemctl start --no-block static-target-follow.service; }
case "${action}" in
  set)
    jq -e '
      (.repository | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]{0,39}/[A-Za-z0-9_-][A-Za-z0-9._-]{0,99}$") and (contains("..") | not)) and
      (.line | type == "string" and test("^[a-z][a-z0-9._-]{0,40}$")) and
      (.store | type == "string" and test("^[a-z0-9][a-z0-9._-]{0,63}$")) and
      (.artifactUrl | type == "string" and test("^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[^\\s]*)?$")) and
      (.forgeUrl | type == "string" and test("^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[^\\s]*)?$")) and
      ((.siteUrl // null) == null or (.siteUrl | type == "string" and test("^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[^\\s]*)?$"))) and
      (.artifactToken | type == "string" and length > 8 and (test("[\\s]") | not)) and
      (.forgeToken | type == "string" and length > 8 and (test("[\\s]") | not)) and
      ((.hold // false) | type == "boolean")' >/dev/null <<<"${in}" \
      || { say "configure: set needs repository <owner>/<repo>, line, store, artifactUrl (https), artifactToken, forgeUrl, forgeToken, hold true or false, and siteUrl, if given, a web address"; exit 2; }
    umask 077
    jq '{repository, line, store, artifactUrl, artifactToken, forgeUrl, forgeToken, hold: (.hold // false), siteUrl}' <<<"${in}" > "${STATE}/settings.json.new"
    mv "${STATE}/settings.json.new" "${STATE}/settings.json"
    start
    echo "following $(jq -r '.repository + " " + .line' <<<"${in}")$( [[ "$(jq -r '.hold // false' <<<"${in}")" == true ]] && echo ', each new build waits for an operator')"
    ;;
  install)
    c="$(jq -r '.commit // ""' <<<"${in}")"
    [[ "${c}" =~ ^[0-9a-f]{7,64}$ ]] || { say "configure: install needs the build's commit"; exit 2; }
    echo "${c}" > "${STATE}/approved"
    start
    echo "${c} will be installed"
    ;;
  show)
    jq -n --slurpfile s <(cat "${STATE}/settings.json" 2>/dev/null || echo '{}') --slurpfile t <(cat "${STATE}/state.json" 2>/dev/null || echo '{}') \
      '($s[0] | {repository, line, store, hold, artifactUrl, forgeUrl}) + {state: $t[0]}'
    ;;
  *) say "configure: action is set, install or show"; exit 2 ;;
esac
