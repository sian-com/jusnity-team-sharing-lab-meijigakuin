# jusnity-team-sharing-lab-meijigakuin

2026年2月20日に明治学院大学が公表した「[Microsoft Teamsの設定不備による個人情報の不適切な取扱いについて（お詫び）](https://www.meijigakuin.ac.jp/news/05921.html)」で公表された構造（チームのメンバーだけで共有すべきファイルが、チーム外の学内構成員にも閲覧可能だった。再発防止策として、チーム作成時に「パブリック」設定を選べないよう制限する）を、架空の大学の小さなチーム共有ファイルのアプリでローカル環境（`127.0.0.1`）に再現し、修正を練習するための非公式の学習用リポジトリです。

解説記事：[チーム共有ファイルの公開範囲の設定不備とは｜明治学院大学の事例とDocker公開ラボ（Jusnity）](https://jusnity.shian.space/blog/team-sharing-lab-meijigakuin/)

> **重要な注意・利用境界（必ず確認してください）**
>
> - 本教材は株式会社志庵（Jusnity）が作成した**非公式の架空データ教材**です。明治学院大学および Microsoft と提携・認定・公式の関係にはありません。
> - 実在の大学や Microsoft Teams・Microsoft 365 のテナントの再現ではありません。公式発表に書かれていない点（原因となった設定の中身、どのチームか、誰が作ったか、判明のきっかけ、アクセスを確かめた方法、設定変更の中身）は推測せず、教材用に創作した最小構成で置き換えています。公式発表は原因を「設定不備」と書いており、パブリック設定が原因だとは断定していません（パブリック設定を選べなくすることは再発防止策として書かれています）。
> - 第三者が管理するシステムへ検証スクリプトや特殊なリクエストを実行しないでください。実在する個人情報や認証情報を投入しないでください。データはすべて架空です（氏名は「山田 太郎」などの見本、電話は `090-0000-00xx`、メールは `@example.invalid`、住所は「東京都サンプル区」）。
> - 教材用のデモ資格情報（固定の Bearer 値・固定の DB パスワード）を含む、意図的に脆弱性のある環境です。インターネットへ公開したり、本番・社内のシステムへ流用したりしないでください。
> - **Docker Engine 28.0.0 以降**での実行を推奨します（Engine 28.0.0 未満では `127.0.0.1` に限ったはずの公開ポートへ、同じ L2 セグメントの他の端末から届く場合があります。旧版では隔離した演習環境だけで実行してください）。起動中は不審な外部サイトをブラウザで開かないでください。演習を終えたら必ず `docker compose down -v` でコンテナとボリュームを削除してください。

## ブランチ構成（演習用）

| ブランチ | 中身 | 用途 |
|---|---|---|
| `main`（現在） | **脆弱性のある構成だけ** ＋ `scripts/reproduce.sh` | 問題の再現と、人またはAIエージェントによる多層修正の練習（解答なし） |
| `solution` | **多層修正済みの構成** ＋ `scripts/verify_fixed.sh` | 修正後の答え合わせ用（`git checkout solution` で確認） |

## 構成図（`main` ブランチ）

```text
[ブラウザ / curl]
   │  Authorization: Bearer <教材用の固定値>
   ▼
[Nginx 127.0.0.1:21500] ──▶ [FastAPI :8000] ──▶ [PostgreSQL（ホストへは出さない）]
   ・層1（構成）  ：チーム作成・変更の API で visibility に "public" を選べる
   ・層2（権限）  ：ファイルの一覧・読み取りの可否を「チームが public か、またはメンバーか」で判定する
                    → public のチームのファイルは、メンバーでない組織内アカウントでも読める
   ・層3（既存）  ：public で作られた既存のチーム（11・13）がそのまま残っている
   ・層4（運用）  ：ファイルの一覧・読み取りの記録（lab_file_access_log）を何も書かない
                    → チーム外の誰が読んだかを後から特定できない
```

架空のアカウント（Bearer 値は教材用の固定値）:

| Bearer 値 | 氏名（架空） | 区分 | 所属チーム |
|---|---|---|---|
| `tok_staff_yamada` | 山田 太郎 | 教職員 | 11（所有者） |
| `tok_student_sato` | 佐藤 花子 | 学生 | 11 |
| `tok_student_suzuki` | 鈴木 一郎 | 学生 | 12 |
| `tok_staff_ito` | 伊藤 美咲 | 教職員 | 12・13（所有者） |
| `tok_guest_watanabe` | 渡辺 健太 | 組織外のゲスト | なし |

架空のチームとファイル:

| チーム | 公開範囲（main） | ファイル |
|---|---|---|
| 11 サンプルゼミ連絡（2022年度） | public | 101 連絡先一覧（個人情報を含む）、102 日程 |
| 12 サンプル研究室 面談 | private | 103 面談記録メモ（個人情報を含む） |
| 13 サンプル課外活動 連絡（2023年度） | public | 104 参加者名簿（個人情報を含む） |

主な API: `GET /ready`、`GET /api/teams`、`POST /api/teams`、`PATCH /api/teams/{team_id}`、`GET /api/teams/{team_id}/files`、`GET /api/files/{file_id}`。

## 公式発表の事実と教材用に創作した実装の境界

| 公式発表（2026年2月20日）で確認できる事実 | 教材用に創作した実装（実際のシステムの推定・特定ではありません） |
|---|---|
| 学内で使う Teams の設定不備により、本学の学生・教職員で構成された複数のチームで、チームのメンバーだけで共有されるべきファイルが、チーム外の本学構成員（本学からアカウントを付与されている学生・教職員等）にも閲覧可能な状態だった（2025年11月13日に判明） | **層2（権限）**：ファイルの一覧・読み取りの可否を「チームが public か、またはメンバーか」で判定する `can_read_team_files`。public のチーム 11・13 のファイルを、メンバーでない組織内アカウント（`tok_student_suzuki`）が読める。組織外のゲストは main でも拒否する（公式発表は閲覧できた範囲を「本学構成員」と書いている） |
| 再発防止策：チーム作成時に「パブリック」設定を選択できないよう制限する。ただし、原因を述べる文は「設定不備」だけで、パブリック設定が原因の中身だとは直接書かれていない | **層1（構成）**：`POST /api/teams` と `PATCH /api/teams/{team_id}` が `visibility: "public"` を受け付ける。公開範囲の設定がファイルの読み取り権限に結びつく作りは、説明のための創作（Microsoft Learn には、公開チームは組織内の誰でも参加できるという一般的な仕様の記述がある。大学の件の事実ではない） |
| 判明後、速やかにチーム外からの閲覧ができないよう Teams の設定を変更した（変更の中身と完了日は未公表）。閲覧可能だった期間は「2022年3月（最大：確認中）～2025年11月14日」 | **層3（既存チームの是正）**：public で作られた既存のチーム 11・13 が残っている状態を再現する。`solution` では初期化時に1回だけ動く是正の SQL で private へ切り替え、切り替えの記録を残す（教材用に足した関連対策。大学がこの方法を使ったとは書かれていない） |
| 個人情報を含むファイルへのアクセスが確認された本学学生154名に個別に連絡した（アクセスを確かめた方法は未公表）。閲覧可能になっていたファイル数は922件（154名が開いたファイルの数は未公表） | **層4（運用・記録）**：`lab_file_access_log` にファイルの一覧・読み取りの記録が残らない状態を再現する。`solution` では許可・拒否の両方を、ファイルの中身や氏名を含めずに記録し、チーム外の読み取りを抜き出せるようにする（教材用に足した関連対策）。922件・154名という数はラボでは使わない |
| 教職員を対象とした情報リテラシーの向上、情報セキュリティ対策研修の充実、Teams の利用上の管理の強化 | ラボでは実装しない（研修・運用ルールはコードで再現できないため）。記事で扱う |

## 必要環境

- **OS / シェル**：macOS / Linux（Windows の場合は WSL2）
- **Docker / Docker Compose v2**：Docker Engine 28.0.0 以降を推奨（`docker version --format '{{.Server.Version}}'` で確認）
- **コマンド**：`curl`、`bash`、`python3`
- **ポート変更**：環境変数 `LAB_PORT`（既定 `21500`）で変更できます（`.env` ではなく、シェルの環境変数として Compose とスクリプトの両方に渡してください）。

## 演習の手順

### 1. 脆弱性のある構成を起動して問題を再現する

```bash
docker compose up -d --build
./scripts/reproduce.sh
```

`reproduce.sh` は `/ready` でこのラボの識別子（`jusnity-team-share-lab`）を最大30秒待ち、4つの層の問題を1件ずつ確かめます。1件でも期待と違えば終了コード `1` で止まり、すべて再現できたら `ALL VULNERABILITY REPRODUCTION CHECKS PASSED` を出します。

### 2. 4つの層を修正する

1. **層1（構成）**：チームの作成（`POST /api/teams`）と公開範囲の変更（`PATCH /api/teams/{team_id}`）で、public を選べないようにする（表記ゆれ `PUBLIC`・` Public ` なども含めて拒否する。private の作成は今までどおりできる）。
2. **層2（権限）**：ファイルの一覧（`GET /api/teams/{team_id}/files`）と読み取り（`GET /api/files/{file_id}`）を、チームのメンバーだけに許す。公開範囲の設定がファイルの読み取り権限を与えないようにする（拒否を既定にする）。メンバーは今までどおり読める。
3. **層3（既存チームの是正）**：public のまま残っている既存のチーム（11・13）を private に切り替える。チームやファイル、メンバーは消さない。
4. **層4（運用・記録）**：ファイルの一覧・読み取りのたびに、許可・拒否の両方を `lab_file_access_log`（`actor_account_id`、`team_id`、`file_id`、`endpoint_kind`、`decision`、`actor_was_member`）へ記録する。ファイルの中身・氏名・Bearer 値は記録に入れない。

記録ができれば、チーム外の読み取りは次のように抜き出せます（`solution` で確認できます）:

```bash
docker compose exec -T db psql -U postgres -d lab_share -c \
  "SELECT actor_account_id, team_id, file_id, endpoint_kind, decision FROM lab_file_access_log WHERE actor_was_member = FALSE ORDER BY log_id;"
```

### 3. 停止・ブランチ切り替え・答え合わせ

`main` と `solution` は Compose のプロジェクト名を分けています（`jusnity-lab-d105-main` / `jusnity-lab-d105-solution`）。ポートは同じなので、**ブランチを切り替える前に必ず今のブランチで `docker compose down -v` を実行してください**。

```bash
docker compose down -v
git checkout solution
docker compose up -d --build
./scripts/verify_fixed.sh
docker compose down -v
```

## 関連リンク（Jusnity）

- 解説記事：[チーム共有ファイルの公開範囲の設定不備とは｜明治学院大学の事例とDocker公開ラボ（Jusnity）](https://jusnity.shian.space/blog/team-sharing-lab-meijigakuin/)
- 実践演習の例題：[Jusnity の例題一覧](https://jusnity.shian.space/drills/)
- 法人研修・相談：[お問い合わせ（初回相談・見積もり無料）](https://jusnity.shian.space/contact/)
