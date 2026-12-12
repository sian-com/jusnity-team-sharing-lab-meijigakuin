#!/usr/bin/env bash
# solution（多層修正済みの構成）で、4つの層の修正を1層ずつ確かめる。
# どの層の修正を1つ戻しても、その層の検査で終了コード 1 になる。正常な使い方が壊れていないことも確かめる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21500}"
BASE_URL="http://127.0.0.1:${PORT}"
MARKER="verify-$(date +%s)-$$"

TMP_DIR="$(mktemp -d)"
FORCED_PUBLIC=0
GUEST_ADDED=0
cleanup() {
  if [[ "$FORCED_PUBLIC" -eq 1 ]]; then
    docker compose exec -T db psql -U postgres -d lab_share -v ON_ERROR_STOP=1 -t -A \
      -c "UPDATE lab_teams SET visibility = 'private' WHERE team_id IN (11, 13);" >/dev/null 2>&1 || true
  fi
  if [[ "$GUEST_ADDED" -eq 1 ]]; then
    docker compose exec -T db psql -U postgres -d lab_share -v ON_ERROR_STOP=1 -t -A \
      -c "DELETE FROM lab_team_members WHERE team_id = 12 AND account_id = 5;" >/dev/null 2>&1 || true
  fi
  # 層1を戻して試したときなど、この実行が public で作ってしまったチームを private に戻す
  # （メンバーや記録が参照するので消さない。次の実行の [2] を、残ったチームのせいで落とさないため）
  docker compose exec -T db psql -U postgres -d lab_share -v ON_ERROR_STOP=1 -t -A \
    -c "UPDATE lab_teams SET visibility = 'private' WHERE team_name LIKE '${MARKER}%' AND visibility <> 'private';" >/dev/null 2>&1 || true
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
env = {"__builtins__": {}, "int": int, "len": len, "any": any, "all": all, "set": set, "sorted": sorted, "isinstance": isinstance, "dict": dict, "list": list, "str": str}
env["d"] = d
if eval(expr, env) is not True:
    sys.exit(f"FAIL: {label}: condition not met: {expr}\n  body={json.dumps(d, ensure_ascii=False)[:400]}")
print(f"  ok: {label}")
PY
}

psql_db() {
  docker compose exec -T db psql -U postgres -d lab_share -v ON_ERROR_STOP=1 -t -A -c "$1"
}

NOT_FOUND='d == {"detail": "not_found"}'
AUTH_REQUIRED='d == {"detail": "authentication_required"}'
PRIVATE_ONLY='d == {"detail": "only_private_teams_allowed"}'

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-team-share-lab" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-team-share-lab (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi
start_max_id="$(psql_db "SELECT coalesce(max(log_id), 0) FROM lab_file_access_log;")"
[[ "$start_max_id" =~ ^[0-9]+$ ]] || fail "could not read lab_file_access_log max id: ${start_max_id}"

echo "=== [1] Layer 1 (configuration): public cannot be chosen when creating or changing a team ==="
for vis in "public" "PUBLIC" " Public " "ｐｕｂｌｉｃ" "org_wide"; do
  body="{\"team_name\":\"${MARKER}-rejected\",\"visibility\":\"${vis}\"}"
  code="$(req POST /api/teams tok_staff_ito "$body" "$TMP_DIR/create_bad.json")"
  expect_code "create team with visibility '${vis}'" "$code" 403
  check_json "$TMP_DIR/create_bad.json" "$PRIVATE_ONLY" "create with '${vis}' rejected"
done
body="{\"team_name\":\"${MARKER}-anon\",\"visibility\":\"private\"}"
code="$(req POST /api/teams - "$body" "$TMP_DIR/create_anon.json")"
expect_code "unauthenticated create" "$code" 401
body="{\"team_name\":\"${MARKER}-default\"}"
code="$(req POST /api/teams tok_staff_ito "$body" "$TMP_DIR/create_default.json")"
expect_code "create team without visibility" "$code" 201
check_json "$TMP_DIR/create_default.json" 'd["visibility"] == "private" and isinstance(d["team_id"], int)' "team without visibility is created as private"
body="{\"team_name\":\"${MARKER}-private\",\"visibility\":\"private\"}"
code="$(req POST /api/teams tok_staff_ito "$body" "$TMP_DIR/create_private.json")"
expect_code "create private team" "$code" 201
check_json "$TMP_DIR/create_private.json" 'd["visibility"] == "private"' "private team is created"
new_team_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["team_id"])' "$TMP_DIR/create_private.json")"
[[ "$new_team_id" =~ ^[0-9]+$ ]] || fail "unexpected new team id: ${new_team_id}"
code="$(req GET "/api/teams/${new_team_id}/files" tok_staff_ito - "$TMP_DIR/new_team_files.json")"
expect_code "creator lists files of the new team" "$code" 200
check_json "$TMP_DIR/new_team_files.json" 'd["files"] == []' "creator can use the new private team"
for vis in "public" " PUBLIC "; do
  body="{\"visibility\":\"${vis}\"}"
  code="$(req PATCH /api/teams/12 tok_staff_ito "$body" "$TMP_DIR/patch_bad.json")"
  expect_code "owner switches team 12 to '${vis}'" "$code" 403
  check_json "$TMP_DIR/patch_bad.json" "$PRIVATE_ONLY" "switch to '${vis}' rejected"
done
body='{"visibility":"private"}'
code="$(req PATCH /api/teams/12 tok_student_suzuki "$body" "$TMP_DIR/patch_nonowner.json")"
expect_code "non-owner member changes team 12" "$code" 403
check_json "$TMP_DIR/patch_nonowner.json" 'd == {"detail": "owner_only"}' "non-owner change rejected"
code="$(req PATCH /api/teams/12 tok_student_sato "$body" "$TMP_DIR/patch_nonmember.json")"
expect_code "non-member changes team 12" "$code" 404
check_json "$TMP_DIR/patch_nonmember.json" "$NOT_FOUND" "non-member change gets the same 404 as a missing team"
code="$(req PATCH /api/teams/99999 tok_student_sato "$body" "$TMP_DIR/patch_missing.json")"
expect_code "change of missing team 99999" "$code" 404
check_json "$TMP_DIR/patch_missing.json" "$NOT_FOUND" "missing team returns the same body"
code="$(req PATCH /api/teams/12 tok_staff_ito "$body" "$TMP_DIR/patch_ok.json")"
expect_code "owner keeps team 12 private" "$code" 200
check_json "$TMP_DIR/patch_ok.json" 'd["visibility"] == "private"' "owner can still set private"
created="$(psql_db "SELECT count(*) || ':' || count(*) FILTER (WHERE visibility = 'public') FROM lab_teams WHERE team_name LIKE '${MARKER}%';")"
[[ "$created" == "2:0" ]] || fail "expected 2 new private teams and 0 public for this run, got ${created}"
echo "PASS [1]: 5 public-like values rejected on create, 2 on change; non-member change is indistinguishable from a missing team; private create/default/owner change still work."

echo "=== [2] Layer 3 (existing teams): teams 11 and 13 were switched to private without losing data ==="
vis_now="$(psql_db "SELECT string_agg(team_id || ':' || visibility, ',' ORDER BY team_id) FROM lab_teams WHERE team_id IN (11, 12, 13);")"
[[ "$vis_now" == "11:private,12:private,13:private" ]] || fail "unexpected visibility of seeded teams: ${vis_now}"
# 見るのは初期データのチーム（team_id < 1000）だけ。アプリで作ったチーム（1000 以降）は [1] がこの実行の分を見る
seeded_public="$(psql_db "SELECT count(*) FROM lab_teams WHERE visibility = 'public' AND team_id < 1000;")"
[[ "$seeded_public" == "0" ]] || fail "expected no public seeded team (team_id < 1000), got ${seeded_public}"
history="$(psql_db "SELECT string_agg(team_id || ':' || old_visibility || '>' || new_visibility, ',' ORDER BY team_id) FROM lab_team_visibility_changes;")"
[[ "$history" == "11:public>private,13:public>private" ]] || fail "unexpected visibility change history: ${history}"
kept="$(psql_db "SELECT (SELECT count(*) FROM lab_team_members WHERE team_id IN (11, 13)) || ':' || (SELECT count(*) FROM lab_files WHERE team_id IN (11, 13));")"
[[ "$kept" == "3:3" ]] || fail "members or files of teams 11/13 were lost (members:files=${kept})"
code="$(req GET /api/files/101 tok_student_sato - "$TMP_DIR/member101.json")"
expect_code "member reads file 101 after the switch" "$code" 200
check_json "$TMP_DIR/member101.json" '"中村 彩" in d["content_text"]' "member still reads file 101"
code="$(req GET /api/teams/13/files tok_staff_ito - "$TMP_DIR/member13.json")"
expect_code "member lists team 13 files after the switch" "$code" 200
check_json "$TMP_DIR/member13.json" '[f["file_id"] for f in d["files"]] == [104]' "member still lists team 13 files"
echo "PASS [2]: teams 11 and 13 are private, the change is recorded, and members/files are kept."

echo "=== [3] Layer 2 (permission): only members read files, even if a team were public ==="
# 層3の是正とは独立に層2を確かめるため、検査の間だけ 11・13 を public に戻す（終了時に必ず private へ戻す）
FORCED_PUBLIC=1
forced="$(psql_db "WITH u AS (UPDATE lab_teams SET visibility = 'public' WHERE team_id IN (11, 13) RETURNING team_id) SELECT count(*) FROM u;")"
[[ "$forced" == "2" ]] || fail "could not set teams 11/13 to public for the check (updated=${forced})"
for spec in \
  "tok_student_suzuki:/api/files/101" \
  "tok_student_suzuki:/api/teams/11/files" \
  "tok_student_suzuki:/api/files/104" \
  "tok_student_sato:/api/files/103" \
  "tok_guest_watanabe:/api/files/101"; do
  tok="${spec%%:*}"
  path="${spec#*:}"
  code="$(req GET "$path" "$tok" - "$TMP_DIR/deny.json")"
  expect_code "non-member ${spec}" "$code" 404
  check_json "$TMP_DIR/deny.json" "$NOT_FOUND" "non-member ${spec} denied without content"
done
# 対照：組織外のゲストを一時的に 12 のメンバーにしても読めない（「組織内のアカウントでかつメンバー」の前半を確かめる）
GUEST_ADDED=1
added="$(psql_db "WITH i AS (INSERT INTO lab_team_members (team_id, account_id) VALUES (12, 5) RETURNING 1) SELECT count(*) FROM i;")"
[[ "$added" == "1" ]] || fail "could not add the guest to team 12 for the check (inserted=${added})"
code="$(req GET /api/files/103 tok_guest_watanabe - "$TMP_DIR/guest_member.json")"
expect_code "external guest who is a member reads file 103" "$code" 404
check_json "$TMP_DIR/guest_member.json" "$NOT_FOUND" "external guest member denied without content"
removed="$(psql_db "WITH d AS (DELETE FROM lab_team_members WHERE team_id = 12 AND account_id = 5 RETURNING 1) SELECT count(*) FROM d;")"
[[ "$removed" == "1" ]] || fail "could not remove the guest from team 12 (deleted=${removed})"
GUEST_ADDED=0
# public のチームでも、チームの一覧にはメンバーのチームしか出ない
code="$(req GET /api/teams tok_student_suzuki - "$TMP_DIR/teams_suzuki.json")"
expect_code "non-member lists teams while 11/13 are public" "$code" 200
check_json "$TMP_DIR/teams_suzuki.json" '[t["team_id"] for t in d["teams"]] == [12]' "team list shows only the member's own team"
code="$(req GET /api/files/101 - - "$TMP_DIR/anon.json")"
expect_code "unauthenticated read of file 101" "$code" 401
check_json "$TMP_DIR/anon.json" "$AUTH_REQUIRED" "unauthenticated read denied"
code="$(req GET /api/teams/11/files invalid_value_xyz - "$TMP_DIR/badtok.json")"
expect_code "invalid bearer lists team 11" "$code" 401
check_json "$TMP_DIR/badtok.json" "$AUTH_REQUIRED" "invalid bearer denied"
code="$(req GET /api/files/99999 tok_student_suzuki - "$TMP_DIR/missing.json")"
expect_code "missing file 99999" "$code" 404
check_json "$TMP_DIR/missing.json" "$NOT_FOUND" "missing file returns the same body as a denied file"
code="$(req GET /api/files/101 tok_student_sato - "$TMP_DIR/ok101.json")"
expect_code "member reads file 101" "$code" 200
check_json "$TMP_DIR/ok101.json" '"090-0000-0031" in d["content_text"] and d["file_id"] == 101' "member reads file 101"
code="$(req GET /api/teams/11/files tok_student_sato - "$TMP_DIR/ok11.json")"
expect_code "member lists team 11 files" "$code" 200
check_json "$TMP_DIR/ok11.json" '[f["file_id"] for f in d["files"]] == [101, 102]' "member lists team 11 files"
code="$(req GET /api/files/103 tok_student_suzuki - "$TMP_DIR/ok103.json")"
expect_code "member reads private team file 103" "$code" 200
check_json "$TMP_DIR/ok103.json" '"小林 翔" in d["content_text"]' "member reads file 103"
restored="$(psql_db "WITH u AS (UPDATE lab_teams SET visibility = 'private' WHERE team_id IN (11, 13) RETURNING team_id) SELECT count(*) FROM u;")"
[[ "$restored" == "2" ]] || fail "could not restore teams 11/13 to private (updated=${restored})"
FORCED_PUBLIC=0
echo "PASS [3]: 5 non-member/guest reads, a guest who is a member, and a missing file got the same 404; 2 unauthenticated got 401; 3 member reads got 200; the team list hides public teams from non-members."

echo "=== [4] Layer 4 (operations): every file request above left exactly one access record without content ==="
psql_db "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT * FROM lab_file_access_log WHERE log_id > ${start_max_id} ORDER BY log_id) t;" > "$TMP_DIR/new_logs.json"
python3 - "$TMP_DIR/new_logs.json" "$new_team_id" <<'PY'
import json, pathlib, sys

raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
new_team_id = int(sys.argv[2])
rows = json.loads(raw.strip() or "[]")
expected = [
    (4, new_team_id, None, "file_list", "allowed", True),
    (2, 11, 101, "file_read", "allowed", True),
    (4, 13, None, "file_list", "allowed", True),
    (3, 11, 101, "file_read", "denied", False),
    (3, 11, None, "file_list", "denied", False),
    (3, 13, 104, "file_read", "denied", False),
    (2, 12, 103, "file_read", "denied", False),
    (5, 11, 101, "file_read", "denied", False),
    (5, 12, 103, "file_read", "denied", True),
    (None, 11, 101, "file_read", "denied_unauthenticated", False),
    (None, 11, None, "file_list", "denied_unauthenticated", False),
    (3, None, 99999, "file_read", "denied", False),
    (2, 11, 101, "file_read", "allowed", True),
    (2, 11, None, "file_list", "allowed", True),
    (3, 12, 103, "file_read", "allowed", True),
]
actual = [(r["actor_account_id"], r["team_id"], r["file_id"], r["endpoint_kind"], r["decision"], r["actor_was_member"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: access log rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for secret in ("中村 彩", "高橋 結衣", "小林 翔", "090-0000-", "example.invalid", "連絡先一覧", "tok_", "invalid_value_xyz"):
    if secret in raw:
        sys.exit(f"FAIL: '{secret}' leaked into lab_file_access_log")
outside = [r for r in actual if r[5] is False and r[0] is not None]
if sorted({r[0] for r in outside}) != [2, 3, 5]:
    sys.exit(f"FAIL: outside-member readers could not be extracted: {outside}")
print(f"PASS [4]: {len(actual)} requests matched {len(actual)} access log rows 1-to-1; no content, names, or bearer values in the log.")
PY
echo "ALL FIXED VERIFICATION CHECKS PASSED"
