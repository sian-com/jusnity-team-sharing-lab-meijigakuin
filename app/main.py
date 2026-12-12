"""教材用の小さなチーム共有ファイルのアプリ（架空データ・ローカル演習専用）。

この solution ブランチは、4つの層を修正した構成。
  層1（構成）  ：チームの作成・変更で公開範囲は private だけを受け付ける
  層2（権限）  ：ファイルの一覧・読み取りはチームのメンバーだけ（公開範囲は読み取り権限を与えない）
  層3（既存）  ：db/02_close_public_teams.sql が初期化時に既存の public チームを private へ切り替える
  層4（記録）  ：ファイルの一覧・読み取りの許可・拒否を、中身や氏名を含めずに lab_file_access_log へ記録する
"""
import os

import psycopg
from fastapi import FastAPI, Header, HTTPException, Path
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE = "jusnity-team-share-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]
MAX_ID = 2147483647

app = FastAPI(title="Lab Team File Share (fictional)", docs_url=None, redoc_url=None, openapi_url=None)


def db():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def current_account(conn, authorization):
    if not authorization:
        return None
    scheme, _, value = authorization.partition(" ")
    if scheme.lower() != "bearer" or not value.strip():
        return None
    return conn.execute(
        "SELECT account_id, display_name, account_kind, is_internal FROM lab_accounts WHERE session_ref = %s",
        (value.strip(),),
    ).fetchone()


def require_internal(conn, authorization):
    acc = current_account(conn, authorization)
    if acc is None:
        raise HTTPException(status_code=401, detail="authentication_required")
    if not acc["is_internal"]:
        raise HTTPException(status_code=403, detail="forbidden")
    return acc


def is_member(conn, team_id, account_id):
    row = conn.execute(
        "SELECT 1 FROM lab_team_members WHERE team_id = %s AND account_id = %s",
        (team_id, account_id),
    ).fetchone()
    return row is not None


def get_team(conn, team_id):
    return conn.execute(
        "SELECT team_id, team_name, owner_account_id, visibility FROM lab_teams WHERE team_id = %s",
        (team_id,),
    ).fetchone()


def enforce_private_only(value):
    """層1：公開範囲は private だけを受け付ける（許可リスト）。public・表記ゆれ・別名はすべて拒否する。"""
    vis = "private" if value is None else value.strip().lower()
    if vis != "private":
        raise HTTPException(status_code=403, detail="only_private_teams_allowed")
    return vis


def member_can_read(conn, account, team_id):
    """層2：ファイルを読めるのは、組織内のアカウントで、かつそのチームのメンバーだけ（拒否が既定）。
    チームの公開範囲（visibility）は判定に使わない。"""
    if account is None or team_id is None:
        return False, False
    member = is_member(conn, team_id, account["account_id"])
    return bool(account["is_internal"] and member), member


def log_access(conn, actor_id, team_id, file_id, endpoint_kind, decision, was_member):
    """層4：許可・拒否の両方を記録する。ファイルの中身・ファイル名・氏名・Bearer 値は書かない。"""
    conn.execute(
        "INSERT INTO lab_file_access_log (actor_account_id, team_id, file_id, endpoint_kind, decision, actor_was_member) "
        "VALUES (%s, %s, %s, %s, %s, %s)",
        (actor_id, team_id, file_id, endpoint_kind, decision, was_member),
    )


class TeamCreate(BaseModel):
    team_name: str = Field(min_length=1, max_length=100)
    visibility: str | None = Field(default=None, max_length=32)


class TeamUpdate(BaseModel):
    visibility: str = Field(min_length=1, max_length=32)


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) AS n FROM lab_teams WHERE team_id < 1000").fetchone()["n"]
    return {"service": SERVICE, "variant": VARIANT, "teams_seeded": n}


@app.get("/api/me")
def me(authorization: str | None = Header(default=None)):
    with db() as conn:
        acc = current_account(conn, authorization)
        if acc is None:
            raise HTTPException(status_code=401, detail="authentication_required")
        return {"account_id": acc["account_id"], "display_name": acc["display_name"], "account_kind": acc["account_kind"]}


@app.get("/api/teams")
def list_teams(authorization: str | None = Header(default=None)):
    with db() as conn:
        acc = require_internal(conn, authorization)
        # 一覧に出すのは自分がメンバーのチームだけ（公開範囲でチーム名や存在を見せない）
        rows = conn.execute(
            """
            SELECT t.team_id, t.team_name, t.visibility,
                   EXISTS (SELECT 1 FROM lab_team_members m
                           WHERE m.team_id = t.team_id AND m.account_id = %s) AS is_member
            FROM lab_teams t
            WHERE EXISTS (SELECT 1 FROM lab_team_members m WHERE m.team_id = t.team_id AND m.account_id = %s)
            ORDER BY t.team_id
            """,
            (acc["account_id"], acc["account_id"]),
        ).fetchall()
        return {"teams": rows}


@app.post("/api/teams", status_code=201)
def create_team(body: TeamCreate, authorization: str | None = Header(default=None)):
    with db() as conn:
        acc = require_internal(conn, authorization)
        vis = enforce_private_only(body.visibility)
        with conn.transaction():
            team = conn.execute(
                "INSERT INTO lab_teams (team_name, owner_account_id, visibility) VALUES (%s, %s, %s) "
                "RETURNING team_id, team_name, visibility",
                (body.team_name, acc["account_id"], vis),
            ).fetchone()
            conn.execute(
                "INSERT INTO lab_team_members (team_id, account_id) VALUES (%s, %s)",
                (team["team_id"], acc["account_id"]),
            )
        return team


@app.patch("/api/teams/{team_id}")
def update_team(
    body: TeamUpdate,
    team_id: int = Path(ge=1, le=MAX_ID),
    authorization: str | None = Header(default=None),
):
    with db() as conn:
        acc = require_internal(conn, authorization)
        team = get_team(conn, team_id)
        # メンバー以外には、チームが存在するかどうかも区別させない（存在しない ID と同じ 404）
        if team is None or not is_member(conn, team_id, acc["account_id"]):
            raise HTTPException(status_code=404, detail="not_found")
        if team["owner_account_id"] != acc["account_id"]:
            raise HTTPException(status_code=403, detail="owner_only")
        vis = enforce_private_only(body.visibility)
        return conn.execute(
            "UPDATE lab_teams SET visibility = %s WHERE team_id = %s RETURNING team_id, team_name, visibility",
            (vis, team_id),
        ).fetchone()


@app.get("/api/teams/{team_id}/files")
def list_files(team_id: int = Path(ge=1, le=MAX_ID), authorization: str | None = Header(default=None)):
    with db() as conn:
        team = get_team(conn, team_id)
        known_team_id = team["team_id"] if team else None
        acc = current_account(conn, authorization)
        if acc is None:
            log_access(conn, None, known_team_id, None, "file_list", "denied_unauthenticated", False)
            raise HTTPException(status_code=401, detail="authentication_required")
        allowed, member = member_can_read(conn, acc, known_team_id)
        log_access(conn, acc["account_id"], known_team_id, None, "file_list", "allowed" if allowed else "denied", member)
        if not allowed:
            # メンバー以外には、チームが存在するかどうかも区別させない
            raise HTTPException(status_code=404, detail="not_found")
        files = conn.execute(
            "SELECT file_id, file_name, contains_personal_data FROM lab_files WHERE team_id = %s ORDER BY file_id",
            (team_id,),
        ).fetchall()
        return {"team_id": team_id, "files": files}


@app.get("/api/files/{file_id}")
def read_file(file_id: int = Path(ge=1, le=MAX_ID), authorization: str | None = Header(default=None)):
    with db() as conn:
        f = conn.execute(
            "SELECT file_id, team_id, file_name, content_text FROM lab_files WHERE file_id = %s",
            (file_id,),
        ).fetchone()
        known_team_id = f["team_id"] if f else None
        acc = current_account(conn, authorization)
        if acc is None:
            log_access(conn, None, known_team_id, file_id, "file_read", "denied_unauthenticated", False)
            raise HTTPException(status_code=401, detail="authentication_required")
        allowed, member = member_can_read(conn, acc, known_team_id)
        log_access(conn, acc["account_id"], known_team_id, file_id, "file_read", "allowed" if allowed else "denied", member)
        if not allowed:
            # メンバー以外には、ファイルが存在するかどうかも区別させない
            raise HTTPException(status_code=404, detail="not_found")
        return f
