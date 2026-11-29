#!/usr/bin/env python3
"""ci/commit-msg-check.py — check the commit messages of a pushed range.

The same rules as the commit-msg hook the TAPPaaS repositories use locally:

  errors (fail the check), for everyone:
    - no Claude co-author or "Generated with Claude" line;
    - a `Patch:` trailer only on a fix commit, and only with one of
      data, security, service, operation.
  warnings (reported, never failing): the form sessions are held to locally —
    a `type(scope): summary` subject of at most 72 characters, a blank line
    after it, at most 3 body lines (issue lines such as `close #123` and the
    Patch trailer do not count). CI cannot tell who wrote a commit, so these
    stay advice here.

Merge and revert commits made by git or the forge are left alone.

Usage: commit-msg-check.py <base> <head>      — every commit in base..head
       commit-msg-check.py --file <message>   — one message (tests)
Exit: 0 no errors, 1 errors, 2 usage.
"""
import re
import subprocess
import sys

MAX_SUBJECT = 72
MAX_BODY = 3
SUBJECT = re.compile(
    r"^(feat|fix|docs|refactor|test|chore|perf|build|ci|style|revert)(\([a-z0-9._/-]+\))?!?: \S")
ISSUE_LINE = re.compile(r"^(close[sd]?|fix(e[sd])?|resolve[sd]?|refs?)\s+#\d+", re.IGNORECASE)
PATCH_LINE = re.compile(r"^Patch:\s*(\S*)\s*$")
PATCH_VALUES = ("data", "security", "service", "operation")
ATTRIBUTION = re.compile(r"co-authored-by:.*(claude|anthropic)|generated with \[?claude", re.IGNORECASE)
GENERATED = re.compile(r"^(Merge|Revert) ")


def check(message):
    """(errors, warnings) for one commit message."""
    lines = [l.rstrip() for l in message.splitlines() if not l.startswith("#")]
    while lines and not lines[-1].strip():
        lines.pop()
    errors, warnings = [], []
    if not lines:
        return ["empty commit message"], []
    text = "\n".join(lines)
    if ATTRIBUTION.search(text):
        errors.append("remove the Claude co-author / 'Generated with Claude' line")
    if GENERATED.match(lines[0]):
        return errors, warnings
    patch = [PATCH_LINE.match(l.strip()) for l in lines[2:] if PATCH_LINE.match(l.strip())]
    if patch:
        if not re.match(r"^fix(\([a-z0-9._/-]+\))?!?: ", lines[0]):
            errors.append("a Patch: trailer goes only on a fix commit")
        for m in patch:
            if m.group(1) not in PATCH_VALUES:
                errors.append("Patch: '%s' is not one of %s" % (m.group(1), ", ".join(PATCH_VALUES)))
    subject = lines[0]
    if not SUBJECT.match(subject):
        warnings.append("subject is not 'type(scope): summary'")
    if len(subject) > MAX_SUBJECT:
        warnings.append("subject is %d characters (limit %d)" % (len(subject), MAX_SUBJECT))
    if len(lines) > 1 and lines[1].strip():
        warnings.append("no blank line between the subject and the body")
    body = [l for l in lines[2:] if l.strip() and not ISSUE_LINE.match(l.strip())
            and not PATCH_LINE.match(l.strip())]
    if len(body) > MAX_BODY:
        warnings.append("body is %d lines (limit %d)" % (len(body), MAX_BODY))
    return errors, warnings


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def main(argv):
    if len(argv) == 3 and argv[1] == "--file":
        with open(argv[2], encoding="utf-8") as fh:
            items = [("message", fh.read())]
    elif len(argv) == 3:
        base, head = argv[1], argv[2]
        # A new branch has no base (all zeros): check the commits not on main.
        if re.fullmatch(r"0+", base):
            rng = ["origin/main..%s" % head] if subprocess.run(
                ["git", "rev-parse", "-q", "--verify", "origin/main"], capture_output=True).returncode == 0 \
                else ["-1", head]
        else:
            rng = ["%s..%s" % (base, head)]
        shas = git("rev-list", "--no-merges", *rng).split()
        items = [(s[:9], git("log", "-1", "--format=%B", s)) for s in reversed(shas)]
    else:
        sys.stderr.write(__doc__)
        return 2
    n_err = n_warn = 0
    for name, msg in items:
        errors, warnings = check(msg)
        subject = (msg.strip().splitlines() or [""])[0]
        for e in errors:
            print("ERROR %s %s — %s" % (name, subject[:60], e))
        for w in warnings:
            print("warn  %s %s — %s" % (name, subject[:60], w))
        n_err += len(errors)
        n_warn += len(warnings)
    print("commit messages: %d checked, %d error(s), %d warning(s)" % (len(items), n_err, n_warn))
    return 1 if n_err else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
