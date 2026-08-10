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
| 5 | Cloudflare 公開ホスト名 | ⚠️ 設定済だが **body を伴う応答が届かない** (下記) |
| 6 | Flux 登録 | ✅ top `kustomization.yaml` で有効化済 |

**in-cluster では完全に稼働中**。経路は
`ingress-nginx (grpc_pass) → Envoy :8080 [JWT 検証] → app 127.0.0.1:50051`。

⚠️ **外部 (Cloudflare 経由) は実用になっていない**。エラー応答は通るが成功応答が
届かないため、現時点の**サポート経路は port-forward**。詳細は「5. Cloudflare 公開ホスト名」。

```bash
kubectl -n grpc-cqrs-go port-forward svc/grpc-cqrs-go 18080:8080
grpcurl -plaintext -H "authorization: Bearer $ID_TOKEN" \
  -d '{"id":"<recipe id>"}' localhost:18080 recipe.RecipeService/GetRecipe
```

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

### 5. Cloudflare 公開ホスト名 — ⚠️ 未解決 (2026-08-10 時点)

**結論から: Cloudflare 経由の gRPC は body を伴う応答が届かない。** 設定は下記まで
詰めたが解決せず、クライアントが未定のため深追いを打ち切った。
**外部公開は保留、in-cluster / port-forward を正とする。**

#### ライブ設定 (cloudflared config version=9、実測値)

cloudflared は **token 型 = 設定は Cloudflare Zero Trust ダッシュボード側**にあり
**git に残らない**。以下は cloudflared のログから取得した実際の config。

```json
{"hostname":"gcook.keleveni.com",
 "originRequest":{"http2Origin":true,"noTLSVerify":true},
 "service":"https://ingress-nginx-controller.ingress-nginx.svc.cluster.local:443"}
```

| 項目 | 値 | 備考 |
|---|---|---|
| Type | **HTTPS** | HTTP では TLS グループが隠れ **HTTP2 トグルに到達できない** |
| URL | `ingress-nginx-controller.ingress-nginx.svc.cluster.local:443` | IP 直書きは Service 再作成で壊れるので FQDN |
| No TLS Verify | **ON** | Ingress に `tls:` が無く自己署名証明書に当たるため必須 |
| HTTP2 connection | **ON** | これが `originRequest.http2Origin: true` の実体 |
| ゾーンの Network → gRPC | ON | Zero Trust 側とは別設定。**ON でも解決しなかった** |

#### 残っている症状

有効なトークン付きで body を伴う応答を要求すると:
```
Response headers received:
  content-type: application/grpc
  x-envoy-upstream-service-time: 1   ← Envoy のヘッダは通過している
  cf-ray: ...
Sent 1 request and received 0 responses
ERROR: Code: Internal  Message: server closed the stream without sending trailers
```
**レスポンスヘッダは届くのに DATA フレームが届かない。** trailer だけの問題ではない。
一方、body 0 バイトの応答 (`Jwt is missing` / `NotFound` / `Unimplemented` 等) は通る。

#### 切り分け結果 (ホップ単位で実測)

| 経路 | body を伴う応答 |
|---|---|
| app 直 `:50051` (手製ヘッダ) | ✅ |
| Envoy `:8080` | ✅ |
| ingress-nginx `:443` | ✅ |
| **Cloudflare 経由** | ❌ |

**オリジン側は全ホップ正常。Cloudflare エッジで確定。**

#### 次に試すなら

- **gRPC-Web** (Envoy の `envoy.filters.http.grpc_web`)。gRPC-Web は trailer を
  **body 内に埋め込む**ので、trailer/framing を壊すプロキシの影響を受けない。
  **ブラウザは生の gRPC を喋れないので、Web クライアントを作るならどのみち必要**になる。
  回避策ではなく本来の正解になる可能性が高い。
- Connect プロトコル (unary が普通の HTTP POST になるので同様に頑健)
- 外部公開自体をやめ、VPN (Tailscale 等) や LAN 内利用に切り替える

#### 到達済みの疎通確認 (認証が効いていることの確認には使える)

```bash
grpcurl gcook.keleveni.com:443 list
# → Unauthenticated: Jwt is missing  ← ここまでは正常に通る
```

## 既知の注意点

- **gRPC over Cloudflare Tunnel は未解決**(「5. Cloudflare 公開ホスト名」参照)。
  切り分けは**内側から順に、必ず body を伴う応答で**行うこと:
  1. app 直: `port-forward <pod> 50051:50051` + 手製の `x-endpoint-api-userinfo` ヘッダ
  2. Envoy: `port-forward svc/grpc-cqrs-go 18080:8080`
  3. ingress-nginx: `port-forward -n ingress-nginx svc/ingress-nginx-controller 18443:443`
     → `grpcurl -insecure -authority gcook.keleveni.com ...`
  4. Cloudflare: `grpcurl gcook.keleveni.com:443 ...`

  ⚠️ **body 0 バイトの応答で切り分けてはいけない**。`Jwt is missing` / `NotFound` /
  `Unimplemented` は **trailers-only 応答**で、`grpc-status` が通常ヘッダに畳まれるため
  **trailer を壊す経路でも素通りしてしまう**。この罠で「全ホップ OK」と誤判定した。
  必ず**成功応答 (実データが返る RPC)** で試すこと。`grpcurl -v` を付けると
  `Response trailers received:` と受信メッセージ数が見えて判別しやすい。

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
