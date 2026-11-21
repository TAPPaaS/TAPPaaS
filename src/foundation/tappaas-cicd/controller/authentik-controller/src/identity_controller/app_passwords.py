"""User app passwords: the age rules (#952). Pure functions; the API calls are
in AuthentikManager (app_password_*).

Authentik's ``default_token_duration`` (30 minutes on a default site) is also the
longest any EXPIRING token may live, so an app password for a mail, CalDAV or
WebDAV client cannot be given a months-long expiry. TAPPaaS keeps that site-wide
default as it is and issues user app passwords as NON-expiring tokens instead,
then revokes them itself once they are older than the identity module's
``appPasswordMaxAge`` (default 180 days).

The token API carries no creation time, so the age comes from, in order:

  1. a ``created`` field on the token row, should a later Authentik add one;
  2. the ``[tappaas issued=…]`` marker TAPPaaS writes into the description of
     an app password it issues;
  3. the ``[tappaas seen=…]`` marker the prune writes onto an app password it
     finds without either — one a user made in Authentik's own UI. Its age
     counts from that first sighting: it is never revoked the day it is first
     seen, and lives at most the max age from then.
"""

from __future__ import annotations

import json
import os
import re
from datetime import datetime, timedelta, timezone
from pathlib import Path

DEFAULT_MAX_AGE = "180d"
MAX_AGE_LIMIT_DAYS = 3650
# Users whose app passwords the prune revokes. Service accounts' tokens are
# non-expiring by design (identity:accessControl's machine callers).
REAL_USER_TYPES = ("internal", "external")

_MAX_AGE_RE = re.compile(r"^([0-9]+)d$")
_MARKER_RE = re.compile(r"\[tappaas (issued|seen)=([0-9TZ:+.-]+)\]")


def parse_max_age(value: str | None) -> int:
    """'180d' -> 180. Whole days, 1 to 3650; anything else is refused."""
    raw = (value if value is not None else DEFAULT_MAX_AGE).strip()
    m = _MAX_AGE_RE.match(raw)
    if not m:
        raise ValueError(f"appPasswordMaxAge {raw!r}: give a number of days, e.g. 180d")
    days = int(m.group(1))
    if not 1 <= days <= MAX_AGE_LIMIT_DAYS:
        raise ValueError(f"appPasswordMaxAge {raw!r}: between 1d and {MAX_AGE_LIMIT_DAYS}d")
    return days


def configured_max_age(config_dir: str | None = None) -> str:
    """The identity module's appPasswordMaxAge, or the default when unset."""
    base = config_dir or os.environ.get("TAPPAAS_CONFIG", "/home/tappaas/config")
    path = Path(base) / "identity.json"
    try:
        cfg = json.loads(path.read_text())
    except (OSError, ValueError):
        return DEFAULT_MAX_AGE
    value = cfg.get("appPasswordMaxAge")
    return str(value) if value not in (None, "") else DEFAULT_MAX_AGE


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


def stamp(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _parse_time(text: str) -> datetime | None:
    try:
        dt = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return None
    return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)


def issued_at(token: dict) -> tuple[datetime | None, str]:
    """(when, source) for a token row: source is created, issued, seen or ''."""
    created = token.get("created")
    if isinstance(created, str):
        dt = _parse_time(created)
        if dt:
            return dt, "created"
    found: dict[str, datetime] = {}
    for kind, text in _MARKER_RE.findall(token.get("description") or ""):
        dt = _parse_time(text)
        if dt and kind not in found:
            found[kind] = dt
    for kind in ("issued", "seen"):
        if kind in found:
            return found[kind], kind
    return None, ""


def label_of(token: dict) -> str:
    """The description without TAPPaaS's markers."""
    return _MARKER_RE.sub("", token.get("description") or "").strip()


def issued_description(label: str, when: datetime) -> str:
    return f"{label} [tappaas issued={stamp(when)}]".strip()


def seen_description(description: str, when: datetime) -> str:
    return f"{(description or '').strip()} [tappaas seen={stamp(when)}]".strip()


def slug(text: str) -> str:
    """A token identifier part: Authentik identifiers are slugs."""
    return re.sub(r"[^A-Za-z0-9_-]+", "-", text).strip("-").lower() or "x"


def identifier_for(username: str, label: str, when: datetime) -> str:
    return f"app-{slug(username)}-{slug(label)}-{when.astimezone(timezone.utc):%Y%m%d%H%M%S}"[:250]


def is_over(when: datetime, max_age_days: int, now: datetime) -> bool:
    """Older than the max age: exactly max_age_days old is still kept."""
    return now - when > timedelta(days=max_age_days)
