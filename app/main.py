"""教材用の小さなチーム共有ファイルのアプリ（架空データ・ローカル演習専用）。

この main ブランチは、脆弱性のある構成をわざと残している。
"""
import os

import psycopg
from fastapi import FastAPI, Header, HTTPException, Path
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE = "jusnity-team-share-lab"
VARIANT = "vulnerable-main"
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


def normalize_visibility(value):
    return ("private" if value is None else value).strip().lower()


def can_read_team_files(conn, account, team):
    if not account["is_internal"]:
        return False
    # 公開（public）のチームなら、組織内のアカウントは誰でもファイルを読める
    if team["visibility"] == "public":
        return True
    return is_member(conn, team["team_id"], account["account_id"])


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
        rows = conn.execute(
            """
            SELECT t.team_id, t.team_name, t.visibility,
                   EXISTS (SELECT 1 FROM lab_team_members m
                           WHERE m.team_id = t.team_id AND m.account_id = %s) AS is_member
            FROM lab_teams t
            WHERE t.visibility = 'public'
               OR EXISTS (SELECT 1 FROM lab_team_members m WHERE m.team_id = t.team_id AND m.account_id = %s)
            ORDER BY t.team_id
            """,
            (acc["account_id"], acc["account_id"]),
        ).fetchall()
        return {"teams": rows}


@app.post("/api/teams", status_code=201)
def create_team(body: TeamCreate, authorization: str | None = Header(default=None)):
    with db() as conn:
        acc = require_internal(conn, authorization)
        vis = normalize_visibility(body.visibility)
        if vis not in ("public", "private"):
            raise HTTPException(status_code=422, detail="invalid_visibility")
        # 作成時に public をそのまま選べる（作成者に任されている）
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
        if team is None:
            raise HTTPException(status_code=404, detail="not_found")
        if team["owner_account_id"] != acc["account_id"]:
            raise HTTPException(status_code=403, detail="owner_only")
        vis = normalize_visibility(body.visibility)
        if vis not in ("public", "private"):
            raise HTTPException(status_code=422, detail="invalid_visibility")
        return conn.execute(
            "UPDATE lab_teams SET visibility = %s WHERE team_id = %s RETURNING team_id, team_name, visibility",
            (vis, team_id),
        ).fetchone()


@app.get("/api/teams/{team_id}/files")
def list_files(team_id: int = Path(ge=1, le=MAX_ID), authorization: str | None = Header(default=None)):
    with db() as conn:
        acc = current_account(conn, authorization)
        if acc is None:
            raise HTTPException(status_code=401, detail="authentication_required")
        team = get_team(conn, team_id)
        if team is None:
            raise HTTPException(status_code=404, detail="not_found")
        if not can_read_team_files(conn, acc, team):
            raise HTTPException(status_code=403, detail="forbidden")
        files = conn.execute(
            "SELECT file_id, file_name, contains_personal_data FROM lab_files WHERE team_id = %s ORDER BY file_id",
            (team_id,),
        ).fetchall()
        return {"team_id": team_id, "files": files}


@app.get("/api/files/{file_id}")
def read_file(file_id: int = Path(ge=1, le=MAX_ID), authorization: str | None = Header(default=None)):
    with db() as conn:
        acc = current_account(conn, authorization)
        if acc is None:
            raise HTTPException(status_code=401, detail="authentication_required")
        f = conn.execute(
            "SELECT file_id, team_id, file_name, content_text FROM lab_files WHERE file_id = %s",
            (file_id,),
        ).fetchone()
        if f is None:
            raise HTTPException(status_code=404, detail="not_found")
        team = get_team(conn, f["team_id"])
        if not can_read_team_files(conn, acc, team):
            raise HTTPException(status_code=403, detail="forbidden")
        return f
