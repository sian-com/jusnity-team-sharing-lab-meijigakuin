-- 層3（既存チームの是正）：public のまま残っている既存のチームを private へ切り替え、切り替えた記録を残す。
-- docker-entrypoint-initdb.d から、DB の初期化時に1回だけ実行される（定期の見直しの仕組みではない）。
-- チーム・ファイル・メンバーは消さない。以後の public の作成・変更は、アプリの層1で拒否する。

CREATE TABLE lab_team_visibility_changes (
    change_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    changed_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    team_id        INTEGER NOT NULL REFERENCES lab_teams(team_id),
    old_visibility TEXT NOT NULL,
    new_visibility TEXT NOT NULL,
    reason         TEXT NOT NULL
);

WITH changed AS (
    UPDATE lab_teams SET visibility = 'private'
    WHERE visibility = 'public'
    RETURNING team_id
)
INSERT INTO lab_team_visibility_changes (team_id, old_visibility, new_visibility, reason)
SELECT team_id, 'public', 'private', 'close_existing_public_teams' FROM changed ORDER BY team_id;
