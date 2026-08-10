# grpc-cqrs-go

gRPC + CQRS + ReBAC の API サーバ ([kodaikumatani/grpc-cqrs-go](https://github.com/kodaikumatani/grpc-cqrs-go))。
前段に **Envoy** を sidecar として置き、JWT を検証して `x-endpoint-api-userinfo`
ヘッダで UID を backend に渡す(ESP 互換・GCP 非依存)。app は loopback bind で
**Envoy 経由でのみ到達可能**。

## 構成

```
Cloudflare ─▶ cloudflared ─▶ ingress-nginx ─(GRPC)─▶ Service :8080
                                                        └▶ Pod[ envoy :8080 ─(h2)▶ app 127.0.0.1:50051 ]
                                                                 │ JWT 検証(JWKS)
                                                                 └ x-endpoint-api-userinfo 付与
DB: postgres.postgres.svc.cluster.local:5432 / db=gcook (in-cluster 共有 PostgreSQL)
```

| ファイル | 役割 |
|---|---|
| `deployment.yaml` | initContainer(migrate) + app(loopback) + envoy(sidecar) |
| `configmap-envoy.yaml` | Envoy 設定(jwt_authn + health リスナ) |
| `service.yaml` | ClusterIP、Envoy の :8080 のみ公開 |
| `ingress.yaml` | ingress-nginx(backend-protocol: GRPC) |
| `secrets/grpc-cqrs-go-db.sops.yaml.example` | `DATABASE_URL` の SOPS テンプレ |

## 有効化チェックリスト

deploy には以下の前提が揃っている必要がある(揃うまで top `kustomization.yaml` には登録しない)。

1. **イメージを用意**(app repo の CI が GHCR に push)
   - `ghcr.io/kodaikumatani/grpc-cqrs-go`(app)
   - `ghcr.io/kodaikumatani/grpc-cqrs-go-migrate`(migrations 同梱・**未整備なら要追加**)
2. **DB / role / schema を作成**(共有 postgres。migration は schema を作らない)
   ```bash
   kubectl -n postgres exec -it statefulset/postgres -- \
     psql -U postgres -v ON_ERROR_STOP=1 <<'SQL'
   CREATE ROLE gcook LOGIN PASSWORD 'REPLACE_ME_password';
   CREATE DATABASE gcook OWNER gcook;
   \connect gcook
   CREATE SCHEMA IF NOT EXISTS gcook AUTHORIZATION gcook;
   SQL
   ```
3. **SOPS secret を作成**(手順は `secrets/*.example` 内。パスワードは 2. と一致させる)
   ```bash
   cd secrets
   cp grpc-cqrs-go-db.sops.yaml.example grpc-cqrs-go-db.sops.yaml
   sops -e -i grpc-cqrs-go-db.sops.yaml   # DATABASE_URL を実値に編集してから
   ```
   → `kustomization.yaml` の `- secrets/grpc-cqrs-go-db.sops.yaml` のコメントを外す
4. **Envoy の IdP を設定**: `configmap-envoy.yaml` の
   `<ISSUER>/<AUDIENCE>/<JWKS_URI>/<JWKS_HOST>` を実 IdP の値に置換
   (**Firebase は JWKS 非対応で不可** → Auth0/Keycloak/Cloudflare Access/Google Sign-In 等)
5. **Cloudflare 公開ホスト名**: `grpc.keleveni.com`(要調整) → ingress-nginx を追加し、
   **gRPC / HTTP2 origin を有効化**(cloudflared は token 型 = ダッシュボード設定)
6. **Flux に登録**: `clusters/homelab/kustomization.yaml` の
   `- apps/grpc-cqrs-go` のコメントを外して push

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
- **`sub` = ULID 前提**。IdP の `sub` が UUID 等なら sub→内部 ULID マッピングが要る(未対応)。
