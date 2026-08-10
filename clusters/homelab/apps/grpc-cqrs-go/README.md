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
| 1 | イメージ (app / migrate) | ✅ `0.3.0` にタグ固定 (linux/arm64 確認済) |
| 2 | gcook DB / role / schema 作成 | ✅ 作成済 (2026-08-10)。接続・CREATE TABLE 権限まで検証済 |
| 3 | SOPS secret (`DATABASE_URL`) | ✅ 作成・暗号化済、kustomization に登録済 |
| 4 | Envoy の JWT 検証 | ✅ Google OAuth で有効化済 (`envoy --mode validate` 通過) |
| 5 | Cloudflare 公開ホスト名 | ✅ `gcook.keleveni.com` で外部到達を確認 |
| 6 | Flux 登録 | ✅ top `kustomization.yaml` で有効化済 |

**稼働中** (2026-08-10 に外部公開まで到達)。経路は
`Cloudflare → cloudflared → ingress-nginx (grpc_pass) → Envoy :8080 [JWT 検証] → app 127.0.0.1:50051`。

app v0.3.0 で identity が不透明文字列化され (ULID 前提を撤廃)、Google の `sub` を
そのまま user id として扱えるようになった。0.2.0 まで存在した「認証は通るが app 側で
弾かれる」制約は解消済み。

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
- `sub` は 21 桁の数値文字列。app v0.3.0 で不透明文字列として扱うので問題ない。
- Firebase は x509 (JWKS 非対応) なので remote_jwks では使えない。

検証コマンド (ConfigMap から `envoy.yaml` を取り出して):
```bash
docker run --rm -v "$PWD/envoy.yaml:/e.yaml:ro" \
  envoyproxy/envoy:distroless-v1.34.1 --mode validate -c /e.yaml
```
⚠️ macOS では `/tmp` が symlink のため docker が空ファイルをマウントすることがある
(検証が無言で通ってしまう)。リポジトリ配下など実パスを使うこと。

### 5. Cloudflare 公開ホスト名 (設定済 2026-08-10)

cloudflared は **token 型 = 設定は Cloudflare Zero Trust ダッシュボード側**にあり、
**git には残らない**。再構築時に必要なので設定内容をここに控える。

Zero Trust → Networks → Tunnels → 該当 Tunnel → Public hostname:

| 項目 | 値 |
|---|---|
| Subdomain / Domain | `gcook` / `keleveni.com` |
| Type | **HTTP** |
| URL | `ingress-nginx-controller.ingress-nginx.svc.cluster.local:80` |
| gRPC | **ON** (これが無いと HTTP/1.1 に落ちて gRPC が壊れる) |
| HTTP2 origin | ON |

あわせてゾーンの Network 設定で gRPC が有効なこと、DNS が proxied (オレンジ雲)
であることを確認する。

**なぜ HTTPS ではなく HTTP なのか**: この Ingress に `tls:` を書いていないため、
443 に向けると ingress-nginx のデフォルト自己署名証明書
(`CN=Kubernetes Ingress Controller Fake Certificate`) に当たり `noTLSVerify: true`
が必須になる。クラスタ内通信かつ Tunnel 自体が暗号化済なので、HTTPS にしても
得るものがなく設定が壊れやすくなるだけ。

疎通確認 (トークン無しで叩き、**認証が効いていること**を確認する):
```bash
grpcurl gcook.keleveni.com:443 list
# → Unauthenticated: Jwt is missing  ← これが正常
```
`502` や `Unavailable` が返る場合は Cloudflare 側 (gRPC / HTTP2 トグル、proxied) を疑う。

## 既知の注意点

- **gRPC over Cloudflare Tunnel** は end-to-end HTTP/2 維持が必要。2026-08-10 に
  実測で全ホップ通過を確認済 (下記) だが、壊れたときは**内側から順に切り分ける**のが速い:
  1. `kubectl -n grpc-cqrs-go port-forward svc/grpc-cqrs-go 18080:8080` → Envoy 直
  2. `kubectl -n ingress-nginx port-forward svc/ingress-nginx-controller 18081:80` →
     `grpcurl -plaintext -authority gcook.keleveni.com localhost:18081 list` (h2c ホップ)
  3. `grpcurl gcook.keleveni.com:443 list` (Cloudflare 経由)

  いずれも **`Unauthenticated: Jwt is missing` が返れば正常**。1・2 が通って 3 だけ
  落ちるなら Cloudflare 側の設定。2 で落ちるなら nginx の h2c 問題で、その場合は
  cloudflared を ingress-nginx ではなく `grpc-cqrs-go` Service へ直接向けると一段減らせる。
  ingress-nginx は `grpc_pass` + server ブロックの `http2 on;` で **平文 80 でも h2c を
  受けられる**ことを確認済 (controller v1.15.1 / nginx 1.27.1)。
- **Envoy の外向き cluster には `dns_lookup_family: V4_ONLY` が必須**。既定の AUTO は
  「AAAA が 1 件でも返れば A を引かない」ため、この cluster (IPv6 egress 無し) では
  到達不能な IPv6 だけを掴む。2026-08-10 に `jwks` cluster でこれを踏み、有効な
  トークンを付けても `Unauthenticated: Jwks remote fetch is failed` になった。
  **DNS 解決自体は成功して endpoint は healthy 扱いなので極めて気づきにくい**。
  切り分けは admin(127.0.0.1:9901) の stats を見るのが速い:
  ```bash
  kubectl -n grpc-cqrs-go port-forward <pod> 19901:9901
  curl -s localhost:19901/clusters | grep jwks   # 解決先が [2001:...] なら IPv6 を掴んでいる
  curl -s localhost:19901/stats | grep -E "jwks|jwt_authn"
  ```
  `upstream_cx_connect_fail` が増えて `ssl.handshake` が 0 なら TLS 以前 (= 接続段階)、
  `ssl.fail_verify_san` が立っていれば証明書の SAN 照合の失敗。
  ⚠️ **log_level: info では JWKS 取得失敗がログに一切出ない**。追う場合は一時的に
  `--component-log-level upstream:debug,jwt:debug` を付ける。
- **ConfigMap を変えても Envoy は自動で読み直さない**。envoy は起動時に config を読むため、
  `configmap-envoy.yaml` を変更したら **Pod の再起動が必要**
  (`kubectl -n grpc-cqrs-go rollout restart deploy/grpc-cqrs-go`)。
  Flux は ConfigMap を更新するだけで rollout を起こさないので、
  「apply したのに挙動が変わらない」で嵌まりやすい。
- **信頼ヘッダの扱い**: クライアント送信の `x-endpoint-api-userinfo` は Envoy が
  `header_mutation` で除去し、JWT 検証で付けた値だけを backend に渡す(なりすまし防止)。
  `reflection` は JWT 必須(外部での service 列挙防止)、無認証は `health` のみ。
- **probe**: readiness=`/healthz`(app cluster の TCP ヘルスチェック連動=app 死亡で Service
  から外す)、liveness=`/livez`(Envoy 自体の生存)。app の crash は自動再起動されるが、
  **hang 検知は app 側の gRPC health service 登録が必要**(app repo の follow-up)。
- **identity は不透明文字列**(app v0.3.0 以降)。`sub` をそのまま user id として扱う。
  0.2.0 までの ULID 前提は撤廃済 (`users.id` / `recipes.user_id` は varchar(255))。
