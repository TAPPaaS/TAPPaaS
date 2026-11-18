#!/usr/bin/env python3
"""convert.py — the Sigma part of the security rule pack (ADR-050 D3).

Reads the rules sigma-rules.json picks from a SigmaHQ release, converts each to
LogQL with pySigma's Loki backend, and writes them as ADR-039 rules to
../logging-security-alerts.json, which is committed: a stalled converter stops
new conversions, not detection. Run by convert.sh, which fetches the pinned
release and provides pySigma; run it again when the pick or the release changes.

The field mapping, per log source of the pick:
  caddy   Caddy's access log on the firewall (unit caddy-access), JSON: Sigma's
          web fields to the names Loki's json parser gives Caddy's fields
          (cs-uri-query, c-uri, cs-uri-stem → request_uri, cs-method →
          request_method, sc-status → status)
  journal every host's journal and syslog, Sigma's keyword rules as a line
          filter; the logging VM's Loki, Grafana and CrowdSec lines are left
          out, because they log the queries that hold the very keywords
  audit   the audit records: Sigma's `type` is the record's first word on a
          NixOS guest (journald's audit transport, "PATH item=0 name=...") and
          its type= field in auditd's syslog on nodes and Debian hosts; the
          rest are key=value fields (logfmt)

Usage: convert.py <sigma-release-dir> [--check]   (--check: exit 1 when the
committed file differs from what the conversion gives)
"""

import json
import os
import re
import sys

from sigma.backends.loki import LogQLBackend
from sigma.collection import SigmaCollection
from sigma.processing.conditions import LogsourceCondition
from sigma.processing.pipeline import ProcessingItem, ProcessingPipeline
from sigma.processing.transformations import FieldMappingTransformation

HERE = os.path.dirname(os.path.abspath(__file__))
PICK = os.path.join(HERE, "sigma-rules.json")
OUT = os.path.join(HERE, "..", "logging-security-alerts.json")
WINDOW = 300
LEVELS = {"informational": "info", "low": "info", "medium": "warning", "high": "warning", "critical": "critical"}
WEB_FIELDS = {"cs-uri-query": "request_uri", "c-uri": "request_uri", "cs-uri-stem": "request_uri",
              "cs-uri": "request_uri", "c-uri-query": "request_uri", "cs-method": "request_method",
              "sc-status": "status"}
NOT_SELF = ' | unit !~ "(loki|grafana|alloy|crowdsec)\\\\.service"'

PIPELINE = ProcessingPipeline(name="tappaas", priority=20, items=[
    ProcessingItem(identifier="tappaas-caddy-fields",
                   transformation=FieldMappingTransformation(WEB_FIELDS),
                   rule_conditions=[LogsourceCondition(category="webserver")]),
])


def camel(s):
    return "".join(w[:1].upper() + w[1:] for w in re.split(r"[^A-Za-z0-9]+", s) if w)


def ascii_line(s, n):
    s = re.sub(r"\s+", " ", s.encode("ascii", "replace").decode()).strip()
    return s if len(s) <= n else s[: n - 3].rstrip() + "..."


def body(query):
    """The backend's query without its catch-all selector: the pipeline after it."""
    m = re.match(r'^\{job=~"\.\+"\}\s*(.*)$', query, re.S)
    if not m:
        raise ValueError(f"unexpected selector: {query[:80]}")
    return m.group(1).strip()


def audit_body(b):
    """Sigma's `type` (the record type, the line's first word) as a line filter
    in front of the logfmt fields."""
    m = re.match(r"^\| logfmt \| type=~?`(?:\(\?i\)\^)?([A-Z_]+)\$?` and (.*)$", b, re.S)
    if not m or "type=" in m.group(2):
        raise ValueError(f"an audit rule must select one record type first: {b[:80]}")
    return f'|~ "^(type=)?{m.group(1)} " | logfmt | {m.group(2)}'


def rule_for(pick, sr, query):
    src = pick["source"]
    b = body(query)
    if src == "caddy":
        if b.startswith("| logfmt"):
            b = b.replace("| logfmt |", "| json |", 1)
        else:
            # A keyword rule: its line filter first, then the two fields its
            # finding names (which published name, which client).
            b = b + ' | json request_host="request.host", request_client_ip="request.client_ip"'
        b = '| unit="caddy-access" ' + b
        by = "host, tappaas_ci_id, request_host, request_client_ip"
        extra = {"scope": ["network"]}
        explore = "__SELECTOR__ " + b
    elif src == "journal":
        if b.startswith("| logfmt"):
            raise ValueError("a journal rule must be a keyword rule")
        by = "host, tappaas_ci_id"
        b = b + NOT_SELF
        extra = {"scope": "all"}
        explore = "__SELECTOR__ " + b
    elif src == "audit":
        b = audit_body(b)
        by = "host, tappaas_ci_id"
        extra = {"scope": "all"}
        explore = "__SELECTOR__ " + b
    else:
        raise ValueError(f"unknown source {src}")
    sel = "__SELECTOR__"
    level = pick.get("security") or LEVELS.get(str(sr.level.name if sr.level else "medium").lower(), "warning")
    title = pick.get("title") or ("Sigma" + camel(os.path.basename(pick["path"]).rsplit(".", 1)[0].split("_", 1)[1]))
    author = ascii_line(str(sr.author or "SigmaHQ"), 120)
    desc = ascii_line(str(sr.description or sr.title), 700)
    r = {
        "name": pick["name"],
        "title": ascii_line(title, 80),
        "headline": ascii_line(str(sr.title), 80),
        "kind": "event",
        "security": level,
        "window": WINDOW,
        **extra,
        "_comment": f"Sigma {sr.id} ({pick['path']}), by {author}; Detection Rule License 1.1. Converted by sigma/convert.py: do not edit here."
                    + (f" {pick['note']}" if pick.get("note") else ""),
        "expr": f"sum by ({by}) (count_over_time({sel} {b} [{WINDOW}s]))",
        "summary": ascii_line(desc + (f" {pick['summary']}" if pick.get("summary") else ""), 1000),
        # The Explore query its mail links; a long keyword list gives the
        # streams it reads, and the rule's comment names the Sigma rule.
        "query": explore if len(explore) <= 1000 else "__SELECTOR__" + (NOT_SELF if src == "journal" else ""),
    }
    return r


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    root, check = argv[1], "--check" in argv[2:]
    with open(PICK) as f:
        pick = json.load(f)
    backend = LogQLBackend(processing_pipeline=PIPELINE)
    rules = []
    for p in pick["rules"]:
        coll = SigmaCollection.load_ruleset([os.path.join(root, p["path"])])
        (sr,) = coll.rules
        (q,) = backend.convert_rule(sr)
        rules.append(rule_for(p, sr, q))
    doc = {"_comment": f"The Sigma part of the security rule pack (ADR-050 D3), from SigmaHQ {pick['release']}. GENERATED by sigma/convert.py from sigma/sigma-rules.json: do not edit here.",
           "rules": rules}
    text = json.dumps(doc, indent=2, ensure_ascii=True) + "\n"
    if check:
        with open(OUT) as f:
            same = f.read() == text
        print("up to date" if same else "logging-security-alerts.json differs from the conversion")
        return 0 if same else 1
    with open(OUT, "w") as f:
        f.write(text)
    print(f"{len(rules)} rules written to {os.path.relpath(OUT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
