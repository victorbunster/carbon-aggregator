"""HTTP tests for the maintainer API (admin_v1) and its access rules, run
against a local Supabase (CI):

    supabase start
    SUPABASE_URL=... SUPABASE_ANON_KEY=... SUPABASE_SERVICE_KEY=... DATABASE_URL=... python tests/admin_api_tests.py

The service key is used here, server-side, only to create two throwaway test
users through the Auth admin API (sign-up is disabled); every API call is then
made with the anon key and a user's session, as the maintainer console does.
The maintainer list is set with SQL (psql), as documented for the owner.
Changes data: run it on a throwaway database only. Standard library only.
"""
import json
import os
import secrets
import subprocess
import sys
import urllib.error
import urllib.request

URL = os.environ.get("SUPABASE_URL", "http://127.0.0.1:54321").rstrip("/")
ANON = os.environ.get("SUPABASE_ANON_KEY", "")
SERVICE = os.environ.get("SUPABASE_SERVICE_KEY", "")
DATABASE_URL = os.environ.get("DATABASE_URL", "")
if not (ANON and SERVICE and DATABASE_URL):
    sys.exit("Set SUPABASE_ANON_KEY, SUPABASE_SERVICE_KEY and DATABASE_URL (a throwaway local Supabase).")

results = []


def check(name, condition, detail=""):
    results.append((name, bool(condition), detail))


def request(method, path, body=None, key=ANON, token=None, headers=None):
    h = {"apikey": key, "Accept": "application/json", "Content-Type": "application/json"}
    bearer = token or (key if key.startswith("eyJ") else None)
    if bearer:
        h["Authorization"] = "Bearer " + bearer
    h.update(headers or {})
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(URL + path, data=data, headers=h, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw) if raw else None
        except ValueError:
            return e.code, raw.decode(errors="replace")


def admin(fn, args=None, token=None):
    return request("POST", f"/rest/v1/rpc/{fn}", args or {}, token=token,
                   headers={"Content-Profile": "admin_v1", "Accept-Profile": "admin_v1"})


def public_rpc(fn, args):
    return request("POST", f"/rest/v1/rpc/{fn}", args, headers={"Content-Profile": "api_v1", "Accept-Profile": "api_v1"})


def message(body):
    msg = body.get("message", "") if isinstance(body, dict) else str(body)
    try:
        return json.loads(msg).get("message", msg)
    except (ValueError, AttributeError):
        return msg


def sql(statement):
    subprocess.run(["psql", DATABASE_URL, "-v", "ON_ERROR_STOP=1", "-q", "-c", statement], check=True)


def user(email):
    """Create a confirmed test user (Auth admin API) and return a session token."""
    password = secrets.token_urlsafe(24)
    status, body = request("POST", "/auth/v1/admin/users", {"email": email, "password": password, "email_confirm": True},
                           key=SERVICE)
    if status not in (200, 201):
        sys.exit(f"cannot create test user {email}: {status} {body}")
    status, body = request("POST", "/auth/v1/token?grant_type=password", {"email": email, "password": password})
    if status != 200:
        sys.exit(f"cannot sign in test user {email}: {status} {body}")
    return body["access_token"]


# --- setup: one maintainer, one signed-in user who is not a maintainer
suffix = secrets.token_hex(4)
maintainer_email, other_email = f"ci-maintainer-{suffix}@example.org", f"ci-user-{suffix}@example.org"
maintainer, other = user(maintainer_email), user(other_email)
sql(f"SELECT admin.add_maintainer('{maintainer_email}', 'CI Maintainer')")

# --- sign-up is closed
s, b = request("POST", "/auth/v1/signup", {"email": f"stranger-{suffix}@example.org", "password": secrets.token_urlsafe(24)})
check("public sign-up is disabled", s >= 400, f"{s} {b}")

# --- anonymous and non-maintainer access
s, b = admin("whoami")
check("anonymous: the maintainer API is refused", s in (401, 403), f"{s} {b}")
s, b = admin("withdraw_dataset", {"coefficient_id": "coef-0001", "reason": "x"})
check("anonymous: cannot withdraw a dataset", s in (401, 403), f"{s} {b}")
s, b = admin("whoami", token=other)
check("signed-in non-maintainer: whoami says not a maintainer", s == 200 and b["is_maintainer"] is False, f"{s} {b}")
for fn, args in [("overview", {}), ("withdraw_dataset", {"coefficient_id": "coef-0001", "reason": "x"}),
                 ("correct_dataset", {"coefficient_id": "coef-0001", "changes": {"declared_value": 1}, "reason": "x"}),
                 ("approve_run", {"run_id": 1}), ("recent_changes", {})]:
    s, b = admin(fn, args, token=other)
    check(f"signed-in non-maintainer: {fn} returns 403", s == 403 and "Maintainers only" in message(b), f"{s} {b}")
for path, profile in [("/rest/v1/change_log", "admin"), ("/rest/v1/maintainer", "admin"),
                      ("/rest/v1/carbon_coefficient", "public"), ("/rest/v1/import_run", "ingestion")]:
    s, b = request("GET", path, token=other, headers={"Accept-Profile": profile})
    check(f"internal tables are not reachable ({profile})", s >= 400, f"{s}")
s, b = request("PATCH", "/rest/v1/datasets?coefficient_id=eq.coef-0001", {"status": "withdrawn"}, token=maintainer,
               headers={"Content-Profile": "api_v1"})
check("the public API is read-only, even for a maintainer", s >= 400, f"{s} {b}")

# --- maintainer workflow
s, b = admin("whoami", token=maintainer)
check("maintainer: whoami", s == 200 and b["is_maintainer"] and b["name"] == "CI Maintainer", f"{s} {b}")
s, b = admin("overview", {"days": 90}, token=maintainer)
check("maintainer: monitoring overview", s == 200 and {"import_status", "failed_runs", "pending_reviews",
                                                        "documents_expiring", "quality_counts"} <= set(b), f"{s}")
s, b = admin("correct_dataset", {"coefficient_id": "coef-0002", "changes": {"declared_value": 250}, "reason": "CI correction"},
             token=maintainer)
new_id = b.get("new_coefficient_id") if isinstance(b, dict) else None
check("maintainer: a correction creates a new dataset", s == 200 and new_id, f"{s} {b}")
s, b = request("GET", "/rest/v1/datasets?coefficient_id=eq.coef-0002&select=status,superseded_by,status_reason,declared_value")
check("API: the corrected dataset is kept, superseded, with its successor and reason",
      s == 200 and b == [{"status": "superseded", "superseded_by": new_id, "status_reason": "CI correction", "declared_value": 241}],
      f"{s} {b}")
s, b = public_rpc("dataset_history", {"coefficient_id": "coef-0002"})
actions = [(h["action"], h["actor"]) for h in b] if s == 200 else b
check("API: the history shows the correction by the maintainer's name",
      s == 200 and ("superseded", "CI Maintainer") in actions and ("corrected", "CI Maintainer") in actions, f"{s} {actions}")
check("API: the history never shows an email", s == 200 and not any("@" in (h["actor"] or "") for h in b), f"{actions}")
s, b = admin("withdraw_dataset", {"coefficient_id": new_id, "reason": ""}, token=maintainer)
check("maintainer: a withdrawal without a reason is refused (400)", s == 400 and "reason" in message(b), f"{s} {b}")
s, b = admin("withdraw_dataset", {"coefficient_id": "no-such-id", "reason": "x"}, token=maintainer)
check("maintainer: an unknown dataset gives 404", s == 404, f"{s} {b}")
s, b = admin("verify_dataset", {"coefficient_id": new_id, "checked_against": "EPD p. 12"}, token=maintainer)
check("maintainer: cannot check their own correction", s == 400, f"{s} {b}")
s, b = admin("recent_changes", {"max_rows": 5}, token=maintainer)
check("maintainer: the change log lists the correction", s == 200 and any(c["action"] == "corrected" for c in b), f"{s}")
s, b = request("GET", "/rest/v1/materials?select=id,classifications&limit=1")
check("API: materials carry the additive classifications field", s == 200 and "classifications" in b[0], f"{s} {b}")

# --- a removed maintainer loses access at once
sql(f"SELECT admin.remove_maintainer('{maintainer_email}', 'CI: removal test')")
s, b = admin("overview", token=maintainer)
check("a removed maintainer is refused", s == 403, f"{s} {b}")

width = max(len(n) for n, _, _ in results)
failed = 0
for name, ok, detail in results:
    failed += not ok
    print(f"{'PASS' if ok else 'FAIL'}  {name.ljust(width)}  {detail if not ok else ''}")
print(f"\n{len(results) - failed} of {len(results)} maintainer API tests passed")
sys.exit(1 if failed else 0)
