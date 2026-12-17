"""Retrieving source files: from a URL (official downloads and APIs) or a local file.

Every request identifies the client, honours robots.txt and waits between
requests to the same host. Only the location and content hash of a file are
recorded; the content itself is never stored or published.
"""
import hashlib
import mimetypes
import os
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

from . import VERSION

USER_AGENT = f"carbon-aggregator-ingestion/{VERSION} (+https://github.com/victorbunster/carbon-aggregator)"
MIN_INTERVAL = float(os.environ.get("INGESTION_MIN_INTERVAL", "2"))  # seconds between requests to one host
_last_request = {}
_robots = {}


@dataclass
class Retrieved:
    location: str          # URL, or the file name of a local file
    data: bytes
    retrieved_at: str      # ISO 8601
    media_type: str | None = None
    path: Path | None = None  # local copy, for tools that need a file (pdftotext)

    @property
    def sha256(self):
        return hashlib.sha256(self.data).hexdigest()

    @property
    def name(self):
        return self.path.name if self.path else Path(urllib.parse.urlparse(self.location).path).name

    def as_file(self, key, unchanged=False):
        return {"key": key, "location": self.location, "retrieved_at": self.retrieved_at, "sha256": self.sha256,
                "bytes": len(self.data), "media_type": self.media_type, "unchanged": unchanged}


def now():
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def from_file(path):
    path = Path(path)
    if not path.is_file():
        raise FileNotFoundError(f"{path} not found")
    return Retrieved(location=path.name, data=path.read_bytes(), retrieved_at=now(),
                     media_type=mimetypes.guess_type(path.name)[0], path=path)


def _wait(host):
    elapsed = time.monotonic() - _last_request.get(host, -1e9)
    if elapsed < MIN_INTERVAL:
        time.sleep(MIN_INTERVAL - elapsed)
    _last_request[host] = time.monotonic()


def _robots_allows(url):
    """True unless the site's robots.txt disallows the path for this client or for all clients."""
    parts = urllib.parse.urlparse(url)
    base = f"{parts.scheme}://{parts.netloc}"
    if base not in _robots:
        rules, agent_applies = [], False
        try:
            _wait(parts.netloc)
            req = urllib.request.Request(base + "/robots.txt", headers={"User-Agent": USER_AGENT})
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = resp.read().decode("utf-8", "replace")
            for line in body.splitlines():
                line = line.split("#", 1)[0].strip()
                if ":" not in line:
                    continue
                key, value = (s.strip() for s in line.split(":", 1))
                if key.lower() == "user-agent":
                    agent_applies = value == "*" or value.lower() in USER_AGENT.lower()
                elif key.lower() == "disallow" and agent_applies and value:
                    rules.append(value)
        except urllib.error.HTTPError as err:
            if err.code in (401, 403):
                rules = ["/"]
        except urllib.error.URLError:
            pass
        _robots[base] = rules
    return not any(parts.path.startswith(rule) for rule in _robots[base])


def from_url(url, headers=None):
    parts = urllib.parse.urlparse(url)
    if parts.scheme not in ("https", "http"):
        raise ValueError(f"not an http(s) URL: {url}")
    if not _robots_allows(url):
        raise PermissionError(f"robots.txt of {parts.netloc} disallows {parts.path}")
    _wait(parts.netloc)
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, **(headers or {})})
    with urllib.request.urlopen(req, timeout=120) as resp:
        data = resp.read()
        media_type = resp.headers.get_content_type()
    return Retrieved(location=url, data=data, retrieved_at=now(), media_type=media_type)
