# grpc-cqrs-go

gRPC + CQRS + ReBAC の API サーバ ([kodaikumatani/grpc-cqrs-go](https://github.com/kodaikumatani/grpc-cqrs-go))。
前段に **Envoy** を sidecar として置き、JWT を検証して `x-endpoint-api-userinfo`
ヘッダで UID を backend に渡す(ESP 互換・GCP 非依存)。app は loopback bind で
**Envoy 経由でのみ到達可能**。

## 構成

```
Cloudflare ─▶ cloudflared ─▶ ingress-nginx ─(GRPC)─▶ Service :8080
                                                        └▶ Pod[ envoy :8080 ─(h2)▶ app 127.0.0.1:50051 ]
                                                                 │ JWT 検証(JWKS: Google)
                                                                 └ x-endpoint-api-userinfo 付与
DB: postgres.postgres.svc.cluster.local:5432 / db=gcook (in-cluster 共有 PostgreSQL)
```

| ファイル | 役割 |
|---|---|
| `deployment.yaml` | initContainer(migrate) + app(loopback) + envoy(sidecar) |
| `configmap-envoy.yaml` | Envoy 設定(jwt_authn + health リスナ) |
| `service.yaml` | ClusterIP、Envoy の :8080 のみ公開 |
| `ingress.yaml` | ingress-nginx(backend-protocol: GRPC)、host=`gcook.keleveni.com` |
| `secrets/grpc-cqrs-go-db.sops.yaml` | `DATABASE_URL`(SOPS 暗号化、Flux が復号) |
| `secrets/grpc-cqrs-go-db.sops.yaml.example` | 上記の平文テンプレ |

## 現在の状態 (2026-08-10)

deploy の前提は全て充足済。**認証は有効** (Google OAuth の JWT 検証)。

| # | 前提 | 状態 |
|---|---|---|
| 1 | イメージ (app / migrate) | ✅ `0.2.0` にタグ固定 (linux/arm64 確認済) |
| 2 | gcook DB / role / schema 作成 | ✅ 作成済 (2026-08-10)。接続・CREATE TABLE 権限まで検証済 |
| 3 | SOPS secret (`DATABASE_URL`) | ✅ 作成・暗号化済、kustomization に登録済 |
| 4 | Envoy の JWT 検証 | ✅ Google OAuth で有効化済 (`envoy --mode validate` 通過) |
| 5 | Cloudflare 公開ホスト名 | ⬜ 未実施 (in-cluster 疎通を確認してから) |
| 6 | Flux 登録 | ✅ top `kustomization.yaml` で有効化済 |

> ⚠️ **`sub` の不一致により業務 RPC はまだ通らない**。認証 (JWT 検証) は効くが、
> Google の `sub` が ULID でないため app 側で弾かれる。下の
> 「follow-up: `sub` → 内部 ULID マッピング」を実装するまでは、
> health リスナと gRPC health までの疎通確認が到達点。

### 2. DB / role / schema の作成 (実施済 2026-08-10)

共有 postgres に手動で作る (migration は `CREATE SCHEMA` を含まない)。
パスワードは SOPS secret 内の `DATABASE_URL` と一致させること
(確認: `sops -d secrets/grpc-cqrs-go-db.sops.yaml`)。
再構築時のために実行した SQL を残す:

```bash
kubectl -n postgres exec -i statefulset/postgres -- \
  psql -U postgres -v ON_ERROR_STOP=1 <<'SQL'
CREATE ROLE gcook LOGIN PASSWORD '<secret と同じパスワード>';
CREATE DATABASE gcook OWNER gcook;
\connect gcook
CREATE SCHEMA IF NOT EXISTS gcook AUTHORIZATION gcook;
SQL
```

### 4. Envoy の JWT 検証 (有効化済 2026-08-10)

**IdP = Google OAuth。**

| 項目 | 値 |
|---|---|
| issuer | `https://accounts.google.com` と `accounts.google.com` の **両方**(下記) |
| jwks_uri | `https://www.googleapis.com/oauth2/v3/certs` |
| audience | OAuth クライアントの **client_id** (`601919210988-...apps.googleusercontent.com`) |

**client_secret は不要**(検証は JWKS の公開鍵のみで完結する)。client_id は
トークンの `aud` に平文で載る公開値なので、manifest に直書きしてよい。

JWKS 取得は **CA 検証 + SAN 一致を必須**にしている。`validation_context` を省くと
Envoy は上流証明書を検証せず、JWKS を差し替えられるとトークン偽造が通るため。

Google 固有の落とし穴:

- **ID トークンを送ること**。Google の access token は `ya29.` 始まりの不透明
  トークンで JWKS では検証できず、全リクエストが 401 になる。
- **`iss` が 2 形態**(`https://accounts.google.com` / `accounts.google.com`)。
  Envoy の `issuer` は完全一致なので provider を 2 つ定義し `requires_any` で受けている。
- **`sub` が 21 桁の数値文字列で ULID ではない** → 下記 follow-up。
- Firebase は x509 (JWKS 非対応) なので remote_jwks では使えない。

検証コマンド (ConfigMap から `envoy.yaml` を取り出して):
```bash
docker run --rm -v "$PWD/envoy.yaml:/e.yaml:ro" \
  envoyproxy/envoy:distroless-v1.34.1 --mode validate -c /e.yaml
```
⚠️ macOS では `/tmp` が symlink のため docker が空ファイルをマウントすることがある
(検証が無言で通ってしまう)。リポジトリ配下など実パスを使うこと。

### follow-up: `sub` → 内部 ULID マッピング (app リポジトリ側)

app は `sub` を ULID として解釈するが、Google の `sub` は数値文字列なので
**JWT 検証を通しても app 側で弾かれる**。
[grpc-cqrs-go](https://github.com/kodaikumatani/grpc-cqrs-go) 側で
`(issuer, subject)` → 内部 ULID のマッピング(初回ログイン時に ULID を発番)を
実装する方針。IdP を後で変えても内部 ID が変わらず、複数 IdP も並存できる。
**この homelab リポジトリだけでは完結しない。**

### 5. Cloudflare 公開ホスト名 (未実施)

`gcook.keleveni.com` → ingress-nginx。**gRPC / HTTP2 origin を有効化**
(cloudflared は token 型 = ダッシュボード設定)。

## 既知の注意点

- **gRPC over Cloudflare Tunnel** は end-to-end HTTP/2 維持が必要でハマりやすい。
  まずは `kubectl port-forward svc/grpc-cqrs-go 8080` で in-cluster 疎通を確認してから
  Cloudflare を繋ぐ。通らなければ Envoy に gRPC-Web フィルタを足す案に切替。
- **信頼ヘッダの扱い**: クライアント送信の `x-endpoint-api-userinfo` は Envoy が
  `header_mutation` で除去し、JWT 検証で付けた値だけを backend に渡す(なりすまし防止)。
  `reflection` は JWT 必須(外部での service 列挙防止)、無認証は `health` のみ。
- **probe**: readiness=`/healthz`(app cluster の TCP ヘルスチェック連動=app 死亡で Service
  から外す)、liveness=`/livez`(Envoy 自体の生存)。app の crash は自動再起動されるが、
  **hang 検知は app 側の gRPC health service 登録が必要**(app repo の follow-up)。
- **`sub` = ULID 前提**。Google の `sub` は数値文字列なので未対応 → 上の
  「follow-up: `sub` → 内部 ULID マッピング」参照 (app リポジトリ側で対応する方針)。
