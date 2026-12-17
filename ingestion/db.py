"""Database access through psql, so the framework needs no Python driver.

The connection comes from the environment: DATABASE_URL if set, otherwise the
standard PostgreSQL variables (PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE).
Credentials are never written to the repository. Set PSQL to the psql binary
if it is not on the PATH.
"""
import json
import os
import shutil
import subprocess


class DatabaseError(RuntimeError):
    pass


def _psql():
    path = os.environ.get("PSQL") or shutil.which("psql")
    if not path:
        raise DatabaseError("psql was not found: install the PostgreSQL client or set PSQL to its path")
    return path


def _tag(text):
    """A dollar-quote tag that does not occur in the text."""
    i = 0
    while f"$q{i}$" in text:
        i += 1
    return f"$q{i}$"


def text(value):
    """A SQL literal for a string (dollar-quoted, so no escaping is needed)."""
    if value is None:
        return "NULL"
    value = str(value)
    tag = _tag(value)
    return f"{tag}{value}{tag}"


def jsonb(value):
    """A SQL literal for a JSON value."""
    return text(json.dumps(value, ensure_ascii=False)) + "::jsonb"


def query(sql, rollback=False):
    """Run SQL in one transaction and return the last line of output, parsed as JSON.

    The last statement should return a single json/jsonb value. With
    rollback=True the transaction is rolled back (dry runs).
    """
    script = "BEGIN;\n" + sql.strip().rstrip(";") + ";\n" + ("ROLLBACK;" if rollback else "COMMIT;") + "\n"
    args = [_psql(), "-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1"]
    if os.environ.get("DATABASE_URL"):
        args += ["-d", os.environ["DATABASE_URL"]]
    env = dict(os.environ, PGCLIENTENCODING="UTF8")
    proc = subprocess.run(args + ["-f", "-"], input=script, capture_output=True, text=True,
                          encoding="utf-8", errors="replace", env=env)
    if proc.returncode != 0:
        # keep the error, detail and hint; drop psql's location prefix and the PL/pgSQL context
        lines = []
        for line in proc.stderr.splitlines():
            for tag in ("ERROR:", "DETAIL:", "HINT:", "FATAL:"):
                if tag in line:
                    lines.append(line.split(tag, 1)[1].strip() if tag == "ERROR:" else f"{tag[:-1].lower()}: {line.split(tag, 1)[1].strip()}")
                    break
        raise DatabaseError("\n".join(lines) or proc.stderr.strip() or f"psql exited with {proc.returncode}")
    lines = [line for line in proc.stdout.splitlines() if line.strip()]
    return json.loads(lines[-1]) if lines else None
