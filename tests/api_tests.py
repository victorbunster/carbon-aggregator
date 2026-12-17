"""HTTP tests for the api_v1 REST API, run against a running Supabase.

Needs the API URL and the public (anon / publishable) key, never the service
key:

    supabase start
    SUPABASE_URL=http://127.0.0.1:54321 SUPABASE_ANON_KEY=<anon key> python tests/api_tests.py

Checks status codes, response shapes, pagination, CORS and that only the api_v1
schema is exposed. Read-only: it changes no data. Standard library only.
"""
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

URL = os.environ.get("SUPABASE_URL", "http://127.0.0.1:54321").rstrip("/")
KEY = os.environ.get("SUPABASE_ANON_KEY", "")
if not KEY:
    sys.exit("Set SUPABASE_ANON_KEY to the project's anon (publishable) key.")

results = []


def request(method, path, params=None, headers=None, body=None):
    """Returns (status, headers, parsed JSON body or None)."""
    query = "?" + urllib.parse.urlencode(params) if params else ""
    h = {"apikey": KEY, "Accept": "application/json"}
    if KEY.startswith("eyJ"):  # legacy JWT keys also go in Authorization
        h["Authorization"] = "Bearer " + KEY
    h.update(headers or {})
    data = json.dumps(body).encode() if body is not None else None
    if data is not None:
        h["Content-Type"] = "application/json"
    req = urllib.request.Request(URL + path + query, data=data, headers=h, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return r.status, r.headers, json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            parsed = json.loads(raw) if raw else None
        except ValueError:
            parsed = raw.decode(errors="replace")
        return e.code, e.headers, parsed


def check(name, condition, detail=""):
    results.append((name, bool(condition), detail))


def field(body, key):
    """A key of an error body, or None when the body is not a JSON object."""
    return body.get(key) if isinstance(body, dict) else None


def get(path, **params):
    return request("GET", "/rest/v1" + path, params)


try:
    urllib.request.urlopen(URL, timeout=10)
except urllib.error.HTTPError:
    pass  # the server answered
except urllib.error.URLError as e:
    sys.exit(f"Cannot reach the API at {URL}: {e.reason}. Is Supabase running (supabase start)?")

FIXED = {"assessment_date": "2026-12-31"}

# ---------------------------------------------------------------- materials
s, _, body = get("/rpc/search_materials", q="steel")
check("GET /materials: text search", s == 200 and len(body) == 3, f"{s} {body if s != 200 else len(body)}")
s, _, body = get("/rpc/search_materials", category="metals")
check("GET /materials: category includes subcategories", s == 200 and len(body) == 4, f"{s}")
s, _, body = get("/rpc/search_materials")
check("GET /materials: no filters lists all", s == 200 and len(body) == 15, f"{s}")
first = body[0] if s == 200 and body else {}
check("GET /materials: response fields",
      {"id", "name", "category_path", "functional_unit", "dataset_count", "product_dataset_count"} <= set(first),
      ",".join(sorted(first)))
s, h, body = request("GET", "/rest/v1/rpc/search_materials", {"limit": 5, "offset": 10},
                     {"Prefer": "count=exact"})
check("pagination: limit and offset", s in (200, 206) and len(body) == 5, f"{s}")
check("pagination: total count in Content-Range", (h.get("Content-Range") or "").endswith("/15"), h.get("Content-Range"))
s, _, body = get("/rpc/search_materials", category="no-such-category")
check("GET /materials: unknown category -> 400", s == 400 and field(body, "code") == "invalid_parameter", f"{s} {body}")

# ---------------------------------------------------------------- datasets
s, _, body = get("/rpc/material_datasets", material_id="concrete-ready-mix-32mpa")
check("GET /materials/{id}/datasets: all datasets", s == 200 and len(body) == 4, f"{s}")
row = body[0] if s == 200 and body else {}
check("datasets: provenance, scope and licence fields",
      {"gwp_value", "gwp_unit", "declared_value", "declared_unit", "gwp_indicator", "system_boundary", "modules",
       "geography_code", "is_australian", "source_type", "source_identifier", "dataset_version",
       "publication_date", "valid_until", "source_url", "source_record_id", "licence", "redistribution",
       "value_withheld", "withheld_reason"} <= set(row), ",".join(sorted(row)))
s, _, body = get("/rpc/material_datasets", material_id="concrete-ready-mix-32mpa", source_type="EPD")
check("datasets: source_type filter", s == 200 and len(body) == 3, f"{s}")
s, _, body = get("/rpc/material_datasets", material_id="concrete-ready-mix-32mpa", geography_code="eq.AU")
check("datasets: standard REST filters also work", s == 200 and len(body) == 1, f"{s}")
s, _, body = get("/rpc/material_datasets", material_id="no-such-material")
check("datasets: unknown material -> 404", s == 404 and field(body, "code") == "not_found", f"{s} {body}")

# ---------------------------------------------------------------- products
s, _, body = get("/rpc/material_products", material_id="concrete-ready-mix-32mpa", location="AU-VIC", **FIXED)
check("GET /materials/{id}/products: three EPD options", s == 200 and len(body) == 3, f"{s}")
check("products: the default is marked", s == 200 and body and body[0]["is_default_selection"] and body[0]["coefficient_id"] == "coef-0001",
      f"{body[0] if s == 200 and body else body}")

# ---------------------------------------------------------------- factor
s, _, body = get("/rpc/material_factor", material_id="concrete-ready-mix-32mpa", location="AU-VIC", **FIXED)
check("GET /materials/{id}/factor: selected", s == 200 and body["status"] == "selected"
      and body["selected"]["coefficient_id"] == "coef-0001", f"{s} {body if s != 200 else body['status']}")
check("factor: explains the choice", s == 200 and body["reason"]["decided_by"] == "highest_value"
      and body["rule_version"] == "1.1", f"{field(body, 'reason')}")
s, _, body = get("/rpc/material_factor", material_id="concrete-ready-mix-32mpa", location="AU-VIC",
                 product_id="prd-readymix-n32-lc", **FIXED)
check("factor: designer's choice honoured", s == 200 and body["selection_mode"] == "designer_choice"
      and body["selected"]["coefficient_id"] == "coef-0002", f"{s}")
s, _, body = get("/rpc/material_factor", material_id="brick-clay-fired", location="AU-VIC",
                 product_id="prd-brick-std", **FIXED)
check("factor: incompatible choice reported", s == 200 and body["status"] == "incompatible_choice"
      and body["selected"] is None, f"{s}")
s, _, body = get("/rpc/material_factor", material_id="block-concrete-masonry", **FIXED)
check("factor: no compatible dataset", s == 200 and body["status"] == "no_compatible_dataset", f"{s}")
s, _, body = get("/rpc/material_factor", material_id="cement-general-purpose", unit="t", **FIXED)
check("factor: unit conversion", s == 200 and body["selected"]["gwp_unit"] == "kgCO2e/t"
      and float(body["selected"]["gwp_value"]) == 862, f"{s}")
s, _, body = get("/rpc/material_factor", material_id="concrete-ready-mix-32mpa", unit="t")
check("factor: impossible unit conversion -> 400 naming the parameter",
      s == 400 and field(body, "details") == "parameter: unit", f"{s} {body}")
s, _, body = get("/rpc/material_factor", material_id="no-such-material")
check("factor: unknown material -> 404", s == 404 and field(body, "code") == "not_found", f"{s} {body}")
s, _, body = get("/rpc/material_factor", material_id="cement-general-purpose", coefficient_id="coef-9999")
check("factor: unknown dataset -> 404", s == 404, f"{s} {body}")
s, _, body = get("/rpc/material_factor", material_id="cement-general-purpose", location="GLO")
check("factor: location outside Australia -> 400", s == 400, f"{s} {body}")

# ---------------------------------------------------------------- publication rules
s, _, body = get("/datasets", coefficient_id="eq.coef-0010")
row = body[0] if s == 200 and body else {}
check("withheld value: provenance shown, value null", row.get("value_withheld") is True and row.get("gwp_value") is None
      and row.get("declared_value") is None and row.get("source_identifier") and row.get("withheld_reason"), f"{s} {row}")
s, _, body = get("/rpc/material_factor", material_id="steel-sheet-coated-painted", indicator="GWP-GHG", **FIXED)
check("withheld value: never selected", s == 200 and body["status"] == "no_compatible_dataset"
      and body["excluded_by_reason"]["value_withheld"] == 1, f"{s}")
s, _, body = get("/rpc/material_factor", material_id="cement-general-purpose", assessment_date="2029-01-01")
check("attribution: returned with the selected dataset", s == 200
      and body["selected"]["attribution"] == "Carbon Aggregator custom fallback factors, CC BY 4.0", f"{s}")

# ---------------------------------------------------------------- views
s, _, body = get("/materials", id="eq.timber-glulam")
check("view /materials: lookup by id", s == 200 and len(body) == 1, f"{s}")
s, _, body = get("/datasets", coefficient_id="eq.coef-0001")
check("view /datasets: lookup by id", s == 200 and len(body) == 1, f"{s}")
s, _, body = get("/geographies")
check("view /geographies", s == 200 and len(body) == 11, f"{s}")
s, _, body = get("/source_types", order="priority_rank")
check("view /source_types in priority order", s == 200 and [r["code"] for r in body] == ["EPD", "PCF", "NABERS", "AUSLCI", "CUSTOM"], f"{s}")

# ---------------------------------------------------------------- access
s, _, _ = get("/material")
check("tables are not exposed (/material)", s >= 400, f"{s}")
s, _, _ = get("/carbon_coefficient")
check("tables are not exposed (/carbon_coefficient)", s >= 400, f"{s}")
s, _, _ = request("GET", "/rest/v1/material", headers={"Accept-Profile": "public"})
check("the public schema cannot be selected", s >= 400, f"{s}")
s, _, _ = request("POST", "/rest/v1/materials", body={"id": "x", "name": "x"})
check("writes are rejected", s >= 400, f"{s}")

# ---------------------------------------------------------------- CORS
s, h, _ = request("OPTIONS", "/rest/v1/rpc/search_materials",
                  headers={"Origin": "https://example.org", "Access-Control-Request-Method": "GET",
                           "Access-Control-Request-Headers": "apikey,authorization"})
check("CORS: preflight allowed for another origin", s < 400 and h.get("Access-Control-Allow-Origin") in ("*", "https://example.org"),
      f"{s} {h.get('Access-Control-Allow-Origin')}")
s, h, _ = request("GET", "/rest/v1/rpc/search_materials", headers={"Origin": "https://example.org"})
check("CORS: response allows another origin", h.get("Access-Control-Allow-Origin") in ("*", "https://example.org"),
      f"{h.get('Access-Control-Allow-Origin')}")

# ---------------------------------------------------------------- report
width = max(len(n) for n, _, _ in results)
for name, ok, detail in results:
    print(f"{'PASS' if ok else 'FAIL'}  {name.ljust(width)}  {detail if not ok else ''}")
failed = sum(1 for _, ok, _ in results if not ok)
print(f"\n{len(results) - failed} of {len(results)} API tests passed")
sys.exit(1 if failed else 0)
