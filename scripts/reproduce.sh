#!/usr/bin/env bash
# main（脆弱性のある構成）で、4つの層の問題が起きることを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21500}"
BASE_URL="http://127.0.0.1:${PORT}"
MARKER="repro-$(date +%s)-$$"

TMP_DIR="$(mktemp -d)"
TEAM12_TOUCHED=0
cleanup() {
  # [3] で team 12 を public にした後に途中で止まっても、次の実行が [1] の対照（103 は 403）で失敗しないよう private に戻す
  if [[ "$TEAM12_TOUCHED" -eq 1 ]]; then
    docker compose exec -T db psql -U postgres -d lab_share -v ON_ERROR_STOP=1 -t -A \
      -c "UPDATE lab_teams SET visibility = 'private' WHERE team_id = 12;" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# req <method> <path> <token|-> <json body|-> <outfile>  → HTTP 状態を出力する
req() {
  if [[ $# -ne 5 ]]; then echo "INTERNAL: req needs 5 args, got $#" >&2; exit 1; fi
  local method="$1" path="$2" tok="$3" body="$4" out="$5"
  if [[ "$tok" == "-" && "$body" == "-" ]]; then
    curl -sS -o "$out" -w '%{http_code}' -m 5 -X "$method" "${BASE_URL}${path}"
  elif [[ "$tok" == "-" ]]; then
    curl -sS -o "$out" -w '%{http_code}' -m 5 -X "$method" -H 'Content-Type: application/json' --data "$body" "${BASE_URL}${path}"
  elif [[ "$body" == "-" ]]; then
    curl -sS -o "$out" -w '%{http_code}' -m 5 -X "$method" -H "Authorization: Bearer ${tok}" "${BASE_URL}${path}"
  else
    curl -sS -o "$out" -w '%{http_code}' -m 5 -X "$method" -H "Authorization: Bearer ${tok}" \
      -H 'Content-Type: application/json' --data "$body" "${BASE_URL}${path}"
  fi
}

# expect_code <label> <actual> <expected>
expect_code() {
  if [[ $# -ne 3 ]]; then echo "INTERNAL: expect_code needs 3 args, got $#" >&2; exit 1; fi
  if [[ "$2" != "$3" ]]; then fail "$1: expected HTTP $3, got $2"; fi
}

# check_json <file> <python expression on d> <label>
check_json() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, pathlib, sys
path, expr, label = sys.argv[1:4]
try:
    d = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"FAIL: {label}: response is not JSON ({exc})")
env = {"__builtins__": {}, "len": len, "any": any, "all": all, "set": set, "sorted": sorted, "isinstance": isinstance, "dict": dict, "list": list, "str": str}
env["d"] = d
if eval(expr, env) is not True:
    sys.exit(f"FAIL: {label}: condition not met: {expr}\n  body={json.dumps(d, ensure_ascii=False)[:400]}")
print(f"  ok: {label}")
PY
}

psql_db() {
  docker compose exec -T db psql -U postgres -d lab_share -v ON_ERROR_STOP=1 -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-team-share-lab" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-team-share-lab did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi
pre_logs="$(psql_db "SELECT count(*) FROM lab_file_access_log;")"
[[ "$pre_logs" =~ ^[0-9]+$ ]] || fail "could not read lab_file_access_log count: ${pre_logs}"

echo "=== [1] Permission layer: a non-member internal account reads files of public teams ==="
code="$(req GET /api/teams/11/files tok_student_suzuki - "$TMP_DIR/list11.json")"
expect_code "non-member lists team 11 files" "$code" 200
check_json "$TMP_DIR/list11.json" '[f["file_id"] for f in d["files"]] == [101, 102]' "non-member sees file list of public team 11"
code="$(req GET /api/files/101 tok_student_suzuki - "$TMP_DIR/f101.json")"
expect_code "non-member reads file 101" "$code" 200
check_json "$TMP_DIR/f101.json" '"中村 彩" in d["content_text"] and "090-0000-0031" in d["content_text"]' "non-member read personal data in file 101"
code="$(req GET /api/files/104 tok_student_suzuki - "$TMP_DIR/f104.json")"
expect_code "non-member reads file 104" "$code" 200
check_json "$TMP_DIR/f104.json" '"高橋 結衣" in d["content_text"]' "non-member read personal data in file 104 (second public team)"
# 対照：非公開のチームと組織外のアカウントは main でも拒否される（公開の設定だけが穴であることの確認）
code="$(req GET /api/files/103 tok_student_sato - "$TMP_DIR/f103.json")"
expect_code "non-member reads private team file 103" "$code" 403
code="$(req GET /api/files/101 tok_guest_watanabe - "$TMP_DIR/guest.json")"
expect_code "external guest reads file 101" "$code" 403
code="$(req GET /api/files/101 - - "$TMP_DIR/anon.json")"
expect_code "unauthenticated read of file 101" "$code" 401
echo "REPRODUCED [1]: a non-member internal account read personal data in files of public teams 11 and 13."

echo "=== [2] Existing-team layer: teams created as public are still public ==="
public_ids="$(psql_db "SELECT string_agg(team_id::text, ',' ORDER BY team_id) FROM lab_teams WHERE visibility = 'public' AND team_id < 1000;")"
[[ "$public_ids" == "11,13" ]] || fail "expected seeded public teams 11,13, got '${public_ids}'"
echo "REPRODUCED [2]: existing public teams = ${public_ids}"

echo "=== [3] Configuration layer: public can be chosen when creating or changing a team ==="
body="{\"team_name\":\"${MARKER}\",\"visibility\":\"public\"}"
code="$(req POST /api/teams tok_staff_ito "$body" "$TMP_DIR/create.json")"
expect_code "create public team" "$code" 201
check_json "$TMP_DIR/create.json" 'd["visibility"] == "public"' "team created as public"
body='{"visibility":"public"}'
TEAM12_TOUCHED=1
code="$(req PATCH /api/teams/12 tok_staff_ito "$body" "$TMP_DIR/patch.json")"
expect_code "owner switches team 12 to public" "$code" 200
check_json "$TMP_DIR/patch.json" 'd["visibility"] == "public"' "team 12 switched to public"
body='{"visibility":"private"}'
code="$(req PATCH /api/teams/12 tok_staff_ito "$body" "$TMP_DIR/restore.json")"
expect_code "restore team 12 to private" "$code" 200
TEAM12_TOUCHED=0
echo "REPRODUCED [3]: a team could be created as public and an existing team could be switched to public."

echo "=== [4] Operations layer: the file reads above left no access record ==="
post_logs="$(psql_db "SELECT count(*) FROM lab_file_access_log;")"
if [[ "$post_logs" != "$pre_logs" ]]; then
  fail "expected no new access log rows on vulnerable main (pre=${pre_logs}, post=${post_logs})"
fi
echo "REPRODUCED [4]: no access log rows were written (count stayed ${post_logs}); outside readers cannot be identified."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
