#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-24000}"
DIRECT_PORT="${LAB_DIRECT_PORT:-24001}"
BASE_URL="http://127.0.0.1:${PORT}"
EXPORT="${BASE_URL}/sitekit/export"
ADMIN="tok_lab_admin_ops01"
MEMBER="tok_lab_member_m0001"

TMP_DIR="$(mktemp -d)"
CREATED_INQUIRY_CODE=""
cleanup() {
  if [[ -n "$CREATED_INQUIRY_CODE" ]]; then
    docker compose exec -T db psql -U postgres -d lab_site -v ON_ERROR_STOP=1 -v code="$CREATED_INQUIRY_CODE" >/dev/null 2>&1 <<'SQL' || true
DELETE FROM site_inquiries WHERE inquiry_code = :'code';
SQL
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# 個人情報・パスワードのハッシュ・内部の値が本文に出ていないことを確かめる
check_no_data() {
  python3 - "$1" "$2" <<'PY'
import pathlib, sys
body = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
markers = ("山田 太郎", "佐藤 花子", "鈴木 一郎", "伊藤 美咲", "高橋 誠", "@example.invalid",
           "090-0000-", "$2a$", "$2b$", "M-0001", "Q-0101", "demo-ops-signing-key")
hit = [m for m in markers if m in body]
if hit:
    sys.exit(f"FAIL: {sys.argv[2]}: response body contains {hit}")
PY
}

# 拒否されることを確かめる：期待コード・期待の本文・データが出ていないこと（引数は必ず4つ）
expect_denied() {
  if [[ "$#" -ne 4 ]]; then
    echo "FAIL: expect_denied needs 4 arguments, got $#" >&2
    exit 1
  fi
  local want_code="$1" want_detail="$2" token="$3" query="$4" code
  if [[ "$token" == "-" ]]; then
    code="$(curl -s -D "$TMP_DIR/deny_hdr.txt" -o "$TMP_DIR/deny.json" -w '%{http_code}' -m 5 "${EXPORT}?${query}")"
  else
    code="$(curl -s -D "$TMP_DIR/deny_hdr.txt" -o "$TMP_DIR/deny.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${token}" "${EXPORT}?${query}")"
  fi
  if [[ "$code" != "$want_code" ]]; then
    echo "FAIL: expected HTTP ${want_code} for token=${token} ${query}, got ${code}" >&2
    exit 1
  fi
  check_no_data "$TMP_DIR/deny.json" "token=${token} ${query}"
  python3 - "$TMP_DIR/deny.json" "$want_detail" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d != {"detail": sys.argv[2]}:
    sys.exit(f"FAIL: unexpected error body {d} (want detail={sys.argv[2]})")
PY
  if ! grep -qi '^cache-control: no-store' "$TMP_DIR/deny_hdr.txt"; then
    echo "FAIL: missing Cache-Control: no-store for token=${token} ${query}" >&2
    exit 1
  fi
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-member-site-lab" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-member-site-lab (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

start_max_id="$(docker compose exec -T db psql -U postgres -d lab_site -t -A -c "SELECT coalesce(max(event_id), 0) FROM lab_audit_events;")"
if ! [[ "$start_max_id" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read lab_audit_events (got '${start_max_id}')" >&2
  exit 1
fi

echo "=== [1] Layer 1: demo_sitekit export checks login and admin role for every format ==="
version="$(curl -fsS -m 5 "${BASE_URL}/ready" | python3 -c 'import sys,json; print(json.load(sys.stdin)["components"]["demo_sitekit"])')"
if [[ "$version" != "2.3.1" ]]; then
  echo "FAIL: expected demo_sitekit 2.3.1 on /ready, got '${version}'" >&2
  exit 1
fi
expect_denied 401 authentication_required - "dataset=members&format=csv"
expect_denied 401 authentication_required - "dataset=members&format=json"
expect_denied 401 authentication_required - "dataset=inquiries&format=csv"
expect_denied 401 authentication_required - "dataset=members&format=xml"
expect_denied 401 authentication_required invalid_token_xyz "dataset=members&format=csv"
expect_denied 403 admin_required "$MEMBER" "dataset=members&format=csv"
expect_denied 403 admin_required "$MEMBER" "dataset=inquiries&format=json"
expect_denied 400 invalid_export_request "$ADMIN" "dataset=lab_ops_secrets&format=json"

# 正常系：管理者は JSON と CSV で会員を書き出せる、会員は自分の情報だけを読める
curl -fsS -D "$TMP_DIR/adm_hdr.txt" -m 5 -H "Authorization: Bearer ${ADMIN}" "${EXPORT}?dataset=members&format=json" > "$TMP_DIR/adm_members.json"
curl -fsS -m 5 -H "Authorization: Bearer ${ADMIN}" "${EXPORT}?dataset=members&format=csv" > "$TMP_DIR/adm_members.csv"
curl -fsS -D "$TMP_DIR/me_hdr.txt" -m 5 -H "Authorization: Bearer ${MEMBER}" "${BASE_URL}/api/me" > "$TMP_DIR/me.json"
me_code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "${BASE_URL}/api/me")"
if [[ "$me_code" != "401" ]]; then
  echo "FAIL: expected 401 for /api/me without login, got ${me_code}" >&2
  exit 1
fi
python3 - "$TMP_DIR/adm_hdr.txt" "$TMP_DIR/adm_members.json" "$TMP_DIR/adm_members.csv" "$TMP_DIR/me.json" "$TMP_DIR/me_hdr.txt" <<'PY'
import csv, json, pathlib, sys
hdr = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").lower()
if "cache-control: no-store" not in hdr:
    sys.exit("FAIL: admin export is missing Cache-Control: no-store")
me_hdr = pathlib.Path(sys.argv[5]).read_text(encoding="utf-8").lower()
if "cache-control: no-store" not in me_hdr:
    sys.exit("FAIL: /api/me is missing Cache-Control: no-store")
j = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
if j.get("count") != 4 or [r["member_code"] for r in j["rows"]] != ["M-0001", "M-0002", "M-0003", "M-0004"]:
    sys.exit(f"FAIL: admin JSON export of members is not the 4 members: {j.get('count')}")
if any("password_hash" in r for r in j["rows"]):
    sys.exit("FAIL: admin JSON export of members still includes password_hash")
rows = list(csv.DictReader(pathlib.Path(sys.argv[3]).read_text(encoding="utf-8").splitlines()))
if [r["member_code"] for r in rows] != ["M-0001", "M-0002", "M-0003", "M-0004"]:
    sys.exit("FAIL: admin CSV export of members is not the 4 members")
if any("password_hash" in r for r in rows):
    sys.exit("FAIL: admin CSV export of members still includes password_hash")
me = json.loads(pathlib.Path(sys.argv[4]).read_text(encoding="utf-8")).get("member") or {}
if me.get("member_code") != "M-0001" or me.get("full_name") != "山田 太郎" or "password_hash" in me:
    sys.exit(f"FAIL: /api/me did not return only the caller's profile: {me}")
PY
echo "PASS [1]: every format/role combination is denied without data (401/403/400), admin export and /api/me still work, demo_sitekit=2.3.1."

echo "=== [2] Layer 2: past inquiries are moved off the website DB, recent inquiries and the form still work ==="
curl -fsS -m 5 -H "Authorization: Bearer ${ADMIN}" "${EXPORT}?dataset=inquiries&format=json" > "$TMP_DIR/inq_before.json"
body='{"full_name":"山田 太郎","email":"lab.verify@example.invalid","company_name":"サンプル株式会社","phone":"090-0000-0099","body":"検証用の問い合わせです"}'
post_code="$(curl -s -o "$TMP_DIR/post.json" -w '%{http_code}' -m 5 -H 'Content-Type: application/json' -d "$body" "${BASE_URL}/api/inquiries")"
if [[ "$post_code" != "201" ]]; then
  echo "FAIL: inquiry form POST expected 201, got ${post_code}: $(cat "$TMP_DIR/post.json")" >&2
  exit 1
fi
CREATED_INQUIRY_CODE="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("inquiry_code",""))' < "$TMP_DIR/post.json")"
if ! [[ "$CREATED_INQUIRY_CODE" =~ ^Q-[0-9A-F]{8}$ ]]; then
  echo "FAIL: unexpected inquiry_code from POST /api/inquiries: '${CREATED_INQUIRY_CODE}'" >&2
  exit 1
fi
curl -fsS -m 5 -H "Authorization: Bearer ${ADMIN}" "${EXPORT}?dataset=inquiries&format=csv" > "$TMP_DIR/inq_after.csv"
python3 - "$TMP_DIR/inq_before.json" "$TMP_DIR/inq_after.csv" "$TMP_DIR/post.json" <<'PY'
import csv, json, pathlib, sys
before = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
codes = [r["inquiry_code"] for r in before["rows"]]
if codes != ["Q-0101", "Q-0102", "Q-0103"]:
    sys.exit(f"FAIL: admin inquiry export expected only recent Q-0101..Q-0103, got {codes}")
new_code = json.loads(pathlib.Path(sys.argv[3]).read_text(encoding="utf-8"))["inquiry_code"]
after = [r["inquiry_code"] for r in csv.DictReader(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").splitlines())]
if after != ["Q-0101", "Q-0102", "Q-0103", new_code]:
    sys.exit(f"FAIL: after POST expected recent 3 + {new_code}, got {after}")
PY
old_in_site="$(docker compose exec -T db psql -U postgres -d lab_site -t -A -c "SELECT count(*) FROM site_inquiries WHERE inquiry_code IN ('Q-0001','Q-0002','Q-0003') OR received_at < now() - interval '365 days';")"
archived="$(docker compose exec -T db psql -U postgres -d lab_site -t -A -c "SELECT string_agg(inquiry_code, ',' ORDER BY inquiry_code) FROM lab_archive.inquiry_archive;")"
if [[ "$old_in_site" != "0" || "$archived" != "Q-0001,Q-0002,Q-0003" ]]; then
  echo "FAIL: expected 0 past inquiries on the site and Q-0001..Q-0003 in lab_archive (site=${old_in_site}, archive=${archived})" >&2
  exit 1
fi
# Webアプリの接続ロールで読める表をすべて調べ、過去の問い合わせが1件も読めないことを確かめる
docker compose exec -T api python3 - <<'PY'
import os, sys, psycopg
from psycopg import sql
old = ("Q-0001", "Q-0002", "Q-0003", "高橋 誠", "小林 優子", "加藤 大輔", "090-0000-0041")
hits = []
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    tables = conn.execute(
        "SELECT table_schema, table_name FROM information_schema.tables "
        "WHERE table_schema NOT IN ('pg_catalog', 'information_schema')"
    ).fetchall()
    for schema, name in tables:
        if not conn.execute("SELECT has_table_privilege(current_user, format('%%I.%%I', %s::text, %s::text), 'SELECT')", (schema, name)).fetchone()[0]:
            continue
        for (text,) in conn.execute(sql.SQL("SELECT t::text FROM {}.{} t").format(sql.Identifier(schema), sql.Identifier(name))):
            hits += [f"{schema}.{name}:{m}" for m in old if m in text]
if hits:
    sys.exit(f"FAIL: past inquiries are still readable by the web app role: {hits[:5]}")
PY
echo "PASS [2]: past inquiries are only in lab_archive (unreadable by the app), recent 3 + new form entry are served."

echo "=== [3] Layer 3: only the gateway is published on 127.0.0.1, app DB role is least-privilege ==="
api_cid="$(docker compose ps -q api)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
if [[ -z "$api_cid" || -z "$db_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: missing container (api=${api_cid} db=${db_cid} gateway=${gw_cid})" >&2
  exit 1
fi
python3 - "$api_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
api_cid, db_cid, gw_cid, port = sys.argv[1:5]
def ports(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True)) or {}
for label, cid in (("api", api_cid), ("db", db_cid)):
    if any(v for v in ports(cid).values()):
        sys.exit(f"FAIL: {label} has published host ports: {ports(cid)}")
gw = ports(gw_cid)
b = gw.get("8080/tcp") or []
others = {k: v for k, v in gw.items() if k != "8080/tcp" and v}
if others or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not exactly 127.0.0.1:{port}: {gw}")
nets = json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", db_cid], text=True))
for name in nets:
    internal = subprocess.check_output(["docker", "network", "inspect", "-f", "{{.Internal}}", name], text=True).strip()
    if internal != "true":
        sys.exit(f"FAIL: db is attached to non-internal network {name}")
PY
direct="$(curl -sS -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" 2>/dev/null || true)"
if echo "$direct" | grep -q 'jusnity-member-site-lab'; then
  echo "FAIL: direct app port ${DIRECT_PORT} still serves the lab app" >&2
  exit 1
fi
pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  echo "FAIL: api PID 1 runs as root (uid=${pid1_uid})" >&2
  exit 1
fi
docker compose exec -T api python3 - <<'PY'
import os, sys, psycopg
probes = [
    ("select_ops_secrets", "SELECT secret_value FROM lab_ops_secrets LIMIT 1"),
    ("select_archive", "SELECT * FROM lab_archive.inquiry_archive LIMIT 1"),
    ("insert_member", "INSERT INTO site_members (member_code, member_status, email) VALUES ('M-9999', 'provisional', 'x@example.invalid')"),
    ("update_member", "UPDATE site_members SET email = 'x@example.invalid' WHERE member_code = 'M-0001'"),
    ("delete_member", "DELETE FROM site_members WHERE member_code = 'M-0004'"),
    ("update_inquiry", "UPDATE site_inquiries SET body = 'x'"),
    ("delete_inquiry", "DELETE FROM site_inquiries"),
    ("insert_session", "INSERT INTO site_sessions (session_key, role, label) VALUES ('tok_x', 'admin', 'x')"),
    ("select_audit", "SELECT * FROM lab_audit_events LIMIT 1"),
    ("update_audit", "UPDATE lab_audit_events SET decision = 'allowed'"),
    ("delete_audit", "DELETE FROM lab_audit_events"),
    ("create_table", "CREATE TABLE public.lab_probe (x int)"),
]
with psycopg.connect(os.environ["DATABASE_URL"]) as conn:
    if conn.execute("SELECT usesuper FROM pg_user WHERE usename = current_user").fetchone()[0] is not False:
        sys.exit("FAIL: app DB role is still SUPERUSER")
    conn.rollback()
    for label, q in probes:
        try:
            conn.execute(q)
            conn.rollback()
            sys.exit(f"FAIL: {label} unexpectedly succeeded")
        except psycopg.Error as exc:
            conn.rollback()
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
print(f"PASS [3]: app role is NOSUPERUSER and all {len(probes)} out-of-scope operations were denied with 42501.")
PY
echo "PASS [3]: api/db have no host ports, gateway is 127.0.0.1:${PORT} only, db is on an internal network, api PID 1 uid=${pid1_uid}."

echo "=== [4] Layer 4: every export request in this run has exactly one audit row, without personal data ==="
docker compose exec -T db psql -U postgres -d lab_site -t -A \
  -c "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT actor, action, target, decision, result_count, client_ip FROM lab_audit_events WHERE event_id > ${start_max_id} ORDER BY event_id) t;" \
  > "$TMP_DIR/audit.json"
python3 - "$TMP_DIR/audit.json" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
rows = json.loads(raw.strip() or "[]")
A, M, N = "staff:ops-01", "member:M-0001", "anonymous"
expected = [
    (N, "sitekit_export", "members:csv", "denied_unauthenticated", 0),
    (N, "sitekit_export", "members:json", "denied_unauthenticated", 0),
    (N, "sitekit_export", "inquiries:csv", "denied_unauthenticated", 0),
    (N, "sitekit_export", "members:xml", "denied_unauthenticated", 0),
    (N, "sitekit_export", "members:csv", "denied_unauthenticated", 0),
    (M, "sitekit_export", "members:csv", "denied_forbidden", 0),
    (M, "sitekit_export", "inquiries:json", "denied_forbidden", 0),
    (A, "sitekit_export", "lab_ops_secrets:json", "denied_invalid_request", 0),
    (A, "sitekit_export", "members:json", "allowed", 4),
    (A, "sitekit_export", "members:csv", "allowed", 4),
    (A, "sitekit_export", "inquiries:json", "allowed", 3),
    (A, "sitekit_export", "inquiries:csv", "allowed", 4),
]
actual = [(r["actor"], r["action"], r["target"], r["decision"], r["result_count"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
if any(not r.get("client_ip") for r in rows):
    sys.exit("FAIL: audit rows are missing client_ip")
for secret in ("山田 太郎", "佐藤 花子", "高橋 誠", "@example.invalid", "090-0000-", "$2a$", "$2b$", "tok_", "invalid_token_xyz"):
    if secret in raw:
        sys.exit(f"FAIL: sensitive value '{secret}' leaked into lab_audit_events")
print(f"PASS [4]: {len(actual)} export requests matched 1-to-1 in lab_audit_events (8 denied, 4 allowed) with no personal data or tokens.")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
