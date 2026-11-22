# homelab-k8s

Talos Linux K8s cluster on Raspberry Pi 5 × 3.

## Nodes

| Node | Role | IP |
|------|------|----|
| cp-1 | Control Plane | 192.168.1.100 |
| worker-1 | Worker | 192.168.1.101 |
| worker-2 | Worker | 192.168.1.102 |

## Cluster Architecture

| Layer | Component |
|-------|-----------|
| OS | Talos Linux (rollout 目標 version: [`talos/version`](talos/version)。各ノードの実 version は `kubectl get nodes -o wide`) |
| Kernel / Kubernetes / containerd | Talos bundled (実機の値は `kubectl get nodes -o wide`) |
| CNI | Cilium, kube-proxy replacement (version: [`clusters/homelab/cilium/helmrelease.yaml`](clusters/homelab/cilium/helmrelease.yaml)) |
| Storage (system) | EPHEMERAL on NVMe (VolumeConfig), boot on SD card |
| Storage (persistent) | local-path SC (NVMe) + in-cluster PostgreSQL (immich/vaultwarden DB) |
| Deployment | **Flux v2 (GitOps)**。main へ push すると `clusters/homelab` が自動 reconcile |

## Network & Access

| Layer | Component |
|-------|-----------|
| External ingress | **Cloudflare Tunnel** (cloudflared, outbound QUIC、inbound ポート開放不要) |
| In-cluster routing | なし (cloudflared → 各 app の Service に直接。ingress-nginx は上流 archive のため 2026-11 撤去) |
| DNS | Cloudflare DNS (proxied) |
| DDoS / WAF / TLS | Cloudflare edge (Universal SSL、Origin cert 不要) |

## Services

| Service | URL | Namespace |
|---------|-----|-----------|
| Immich | `https://immich.keleveni.com` | immich |
| Vaultwarden | `https://vault.keleveni.com` | vaultwarden |
| Grafana | Grafana Cloud (外部、self-host なし) | — |

## Traffic Flow

```mermaid
graph LR
  Client[Client<br/>LAN / Internet] --> CF[Cloudflare Edge<br/>DDoS + WAF + TLS]
  CF -->|QUIC tunnel| CFD[cloudflared Pod<br/>2 replicas]
  subgraph K8s[K8s Cluster]
    CFD --> VW[Vaultwarden]
    CFD --> IM[Immich]
    VW --> PG[(in-cluster<br/>PostgreSQL)]
    IM --> PG
    IM --> LP[(local-path PV<br/>写真)]
  end
```

Cloudflare Tunnel が outbound 接続で両側をつなぐため、**ルーターの port forward、public IP、DDNS、MetalLB は不要**。LAN 内クライアントも同じ URL でアクセスでき、DNS 解決は Cloudflare edge IP を返すので経路は `Client → CF → Tunnel → cluster`（一度 internet に出て戻る）。

## Storage & Persistence

| 用途 | 実装 |
|------|------|
| system (etcd/containerd) | EPHEMERAL on NVMe (Talos VolumeConfig) |
| 永続ボリューム | **local-path** SC (`WaitForFirstConsumer`、NVMe `/opt` 上、node 固定) |
| DB | **in-cluster PostgreSQL** StatefulSet (`apps/postgres`、pgvector)。immich / vaultwarden の 2 DB を同居 |
| DB バックアップ | 日次 `pg_dump` → **Cloudflare R2** (restic CronJob)。immich/vaultwarden 両 DB |
| immich 写真 | local-path PVC (`immich-library`、pi5-w2 固定) |

> 2026-07-22 に外部 NAS (NFS + 外部 postgres) を廃止し、すべて in-cluster + RPi5 の NVMe で自己完結化した。immich (server + 写真 PVC) と postgres は `nodeSelector: pi5-w2` で同居し cross-node 依存を削減。

## Deployment

**Flux v2 (GitOps)**。main へ merge すると `clusters/homelab/kustomization.yaml` が列挙する resources を Flux が自動 reconcile する。

- 作業フロー: main から branch → PR → merge → Flux が適用
- 手動確認/急ぎ: `flux reconcile source git flux-system && flux reconcile kustomization flux-system`
- secret は SOPS+age 暗号化で repo にコミット、Flux が in-cluster 復号 (下記)

bootstrap (初回のみ):

```bash
flux bootstrap github --owner=keleveni --repository=homelab-k8s \
  --branch=main --path=clusters/homelab --personal
```

**Flux 管理外 (手動 helm / out-of-band)**:

```bash
# Cilium (Talos 用 values、kube-system、手動維持)
# version は helmrelease.yaml を正とする (Renovate が更新 PR を作る)
CILIUM_VERSION=$(awk '/version:/{print $2; exit}' clusters/homelab/cilium/helmrelease.yaml)
helm install cilium cilium/cilium -n kube-system --version "$CILIUM_VERSION" \
  -f clusters/homelab/cilium/values.yaml

# Grafana Cloud k8s-monitoring (helm out-of-band、chart 3.8.8 pin)
helm install grafana-k8s-monitoring grafana/k8s-monitoring \
  -n monitoring --create-namespace --version 3.8.8 \
  -f clusters/homelab/monitoring/values.yaml
```

その他 (cloudflared / immich / vaultwarden / postgres / fan-control / fluent-bit) は Flux 管理下 (`clusters/homelab/kustomization.yaml` 参照)。

## Secrets

現在 secret は **SOPS + age で暗号化して repo にコミット**し、**Flux が in-cluster 復号**する (`clusters/**/secrets/*.sops.yaml`)。編集は `sops <file>.sops.yaml`（復号→エディタ→自動再暗号化）。プレースホルダ残存の確認は暗号化ファイルの grep では不可能で、**必ず `sops -d` して中身を見る**こと。

**in-cluster PostgreSQL の secret** (`apps/postgres/secrets/`、Flux 管理):
- `postgres-superuser` — superuser パスワード
- `restic-r2` — R2 backup 認証 (`RESTIC_REPOSITORY` は `<bucket>/postgres` prefix で NAS 旧 repo と分離、`RESTIC_PASSWORD`、`AWS_ACCESS_KEY_ID/SECRET`)

**immich-db** (`apps/immich/secrets/`、手動維持): immich の DB 接続。現在 in-cluster postgres (`postgres.postgres.svc.cluster.local`) を指す。

以下は Flux 管理外で手動維持するもの / 初期 bootstrap の作成例。

### 1. cloudflared-token

Cloudflare Zero Trust → Networks → Tunnels で Tunnel 作成 → Token 発行：

```bash
kubectl create ns cloudflared
read -s TOKEN && \
  kubectl -n cloudflared create secret generic cloudflared-token \
    --from-literal=token="$TOKEN" && unset TOKEN
```

Public Hostname 登録 (Cloudflare Dashboard UI):
- `vault.keleveni.com` → `http://vaultwarden.vaultwarden.svc.cluster.local:80`
- `immich.keleveni.com` → `http://immich-server.immich.svc.cluster.local:2283`

### 2. Vaultwarden admin token

argon2 ハッシュ化推奨 (`brew install argon2`)。

```bash
kubectl create ns vaultwarden
PLAIN=$(openssl rand -base64 48)
SALT=$(openssl rand -base64 32)
HASH=$(printf '%s' "$PLAIN" | argon2 "$SALT" -e -id -k 65540 -t 3 -p 4)
kubectl -n vaultwarden create secret generic vaultwarden-admin \
  --from-literal=admin-token="$HASH"
echo "/admin 用 PLAIN token (1Password 等へ保管): $PLAIN"
```

### 3. Grafana Cloud credentials

Grafana Cloud → Connections → Kubernetes Integration のウィザードで生成した 4 値を 1 Secret に：

```bash
kubectl create ns monitoring
kubectl -n monitoring create secret generic grafana-cloud-credentials \
  --from-literal=metrics-username='YOUR_METRICS_INSTANCE_ID' \
  --from-literal=metrics-password='YOUR_METRICS_TOKEN' \
  --from-literal=logs-username='YOUR_LOGS_INSTANCE_ID' \
  --from-literal=logs-password='YOUR_LOGS_TOKEN'
```

### 4. fluent-bit (logging) Loki credentials

Talos syslog を Grafana Cloud Loki に push する fluent-bit 用。`logs-username` /
`logs-password` と同値でも良い（同 Loki instance）。

```bash
kubectl create ns logging
kubectl -n logging create secret generic fluent-bit-loki-credentials \
  --from-literal=username='YOUR_LOGS_INSTANCE_ID' \
  --from-literal=password='YOUR_LOGS_TOKEN'
```

### 5. Vaultwarden database URL (in-cluster PostgreSQL)

Vaultwarden は in-cluster PostgreSQL (`apps/postgres`) の `vaultwarden` DB を使用。
secret は SOPS 暗号化で repo 管理 (`apps/vaultwarden/secrets/vaultwarden-db-url.sops.yaml`、Flux 復号)。

```
DATABASE_URL=postgresql://vaultwarden:<pw>@postgres.postgres.svc.cluster.local:5432/vaultwarden?sslmode=disable
```

> 旧構成では Neon (外部 Postgres) → NAS postgres と変遷したが、2026-07-22 に in-cluster PostgreSQL へ移行。

### 6. Vaultwarden rsa_key

Vaultwarden のアカウント秘密鍵。**失うと vault 復号不可**なので暗号化バックアップ推奨。

```bash
# rsa_key.pem は初回起動時に /data に自動生成される。
# 永続化のため Secret 化して initContainer で復元する設計。
kubectl -n vaultwarden create secret generic vaultwarden-rsa-key \
  --from-file=rsa_key.pem=/path/to/rsa_key.pem
```

## Prerequisites

- Raspberry Pi 5 × 3
- SD card × 3 (boot 用)
- NVMe SSD × 3 (データ用、EPHEMERAL + PV)
- [talosctl](https://www.talos.dev/latest/introduction/getting-started/#talosctl)
- kubectl / helm
- Cloudflare account (domain managed + Zero Trust Tunnel)

**重要**: Talos の SBC イメージ特性で EPHEMERAL の配置先に注意が必要。詳細は [Issue #33](https://github.com/keleveni/homelab-k8s/issues/33) 参照。

## Talos image (Image Factory)

RPi5 向け Talos イメージは [Image Factory](https://factory.talos.dev) でスキーマ生成後に DL する。

- **Schematic ID**: `9f6f8580f1c311c35bf28174fab6b451061a9458a7d642a4e9fd439f1f8d809c`
  - Overlay: `siderolabs/sbc-raspberrypi`
  - Extensions: なし
  - Kernel args (`customization.extraKernelArgs`): `pcie_aspm=off`, `nvme_core.default_ps_max_latency_us=0`
  - 旧 ID `a636242d…` (kernel args 無し) は使わないこと。schematic を作り直す場合は以下を factory に POST:
    ```yaml
    overlay:
      image: siderolabs/sbc-raspberrypi
      name: rpi_5
    customization:
      extraKernelArgs:
        - pcie_aspm=off
        - nvme_core.default_ps_max_latency_us=0
    ```
- **DL**:
  ```bash
  TALOS_VERSION=$(cat talos/version)
  curl -L -o talos-arm64-rpi5-$TALOS_VERSION.raw.xz \
    https://factory.talos.dev/image/9f6f8580f1c311c35bf28174fab6b451061a9458a7d642a4e9fd439f1f8d809c/$TALOS_VERSION/metal-arm64.raw.xz
  ```
  注意: ブラウザの「ページを保存」ではなく必ず**リンク保存** or `curl` で取得する (HTML を保存すると 13KB の壊れたファイルになる)
- **SD 焼き込み** (mac の例):
  ```bash
  diskutil unmountDisk /dev/diskN
  xz -dc talos-arm64-rpi5-$TALOS_VERSION.raw.xz | sudo dd of=/dev/rdiskN bs=4m status=progress
  diskutil eject /dev/diskN
  ```

## Setup

### 1. secrets 生成 (初回のみ)

```bash
talosctl gen secrets -o secrets.yaml
```

### 2. config 生成

```bash
talosctl gen config homelab-k8s https://192.168.1.100:6443 \
  --with-secrets secrets.yaml \
  --install-disk /dev/nvme0n1 \
  -o . -f
```

生成されるファイル: `controlplane.yaml`, `worker.yaml`, `talosconfig`

### 3. talosconfig の設定

```bash
talosctl config merge talosconfig
talosctl config context <context-name>
talosctl config endpoint 192.168.1.100
talosctl config node 192.168.1.100
```

### 4. config apply (メンテナンスモード起動中に)

`talos/patches/` のパッチ:

**全ノード共通 (必須)**
- `volume-ephemeral-nvme.yaml` — EPHEMERAL を NVMe に配置 (etcd 安定化、[Issue #33](https://github.com/keleveni/homelab-k8s/issues/33))
- `cilium.yaml` — デフォルト CNI / kube-proxy 無効化
- `kernel-args.yaml` — `pcie_aspm=off` + `nvme_core.default_ps_max_latency_us=0` + `grubUseUKICmdline: false` (CP / worker 瞬死回避、Issue #22 / #37)
- `talos-logging.yaml` — Talos syslog を同一 node の fluent-bit (hostPort 6514) へ転送、Grafana Cloud Loki で保全

**ノード個別 (apply-config に inline で渡す)**
- `HostnameConfig` kind を `--config-patch` の引数として直接渡す (DHCP option 12 で router の leases にホスト名が出るようにするため静的固定)

> `HostnameConfig` kind は `talosctl gen config` で生成した
> `worker.yaml` / `controlplane.yaml` の `auto: stable` 行と衝突する。事前に削除する:
> ```bash
> sed -i.bak '/^auto: stable.*$/d' worker.yaml controlplane.yaml
> ```

```bash
# === Control Plane (.100) ===
talosctl apply-config -n 192.168.1.100 -f controlplane.yaml \
  --config-patch @talos/patches/volume-ephemeral-nvme.yaml \
  --config-patch @talos/patches/cilium.yaml \
  --config-patch @talos/patches/kernel-args.yaml \
  --config-patch @talos/patches/talos-logging.yaml \
  --config-patch $'apiVersion: v1alpha1\nkind: HostnameConfig\nhostname: pi5-cp' \
  --insecure

# === Worker-1 (.101) ===
talosctl apply-config -n 192.168.1.101 -f worker.yaml \
  --config-patch @talos/patches/volume-ephemeral-nvme.yaml \
  --config-patch @talos/patches/cilium.yaml \
  --config-patch @talos/patches/kernel-args.yaml \
  --config-patch @talos/patches/talos-logging.yaml \
  --config-patch $'apiVersion: v1alpha1\nkind: HostnameConfig\nhostname: pi5-w1' \
  --insecure

# === Worker-2 (.102) ===
talosctl apply-config -n 192.168.1.102 -f worker.yaml \
  --config-patch @talos/patches/volume-ephemeral-nvme.yaml \
  --config-patch @talos/patches/cilium.yaml \
  --config-patch @talos/patches/kernel-args.yaml \
  --config-patch @talos/patches/talos-logging.yaml \
  --config-patch $'apiVersion: v1alpha1\nkind: HostnameConfig\nhostname: pi5-w2' \
  --insecure
```

### 5. bootstrap (初回のみ、CP で実行)

```bash
talosctl bootstrap -n 192.168.1.100
```

### 6. kubeconfig 取得

```bash
talosctl -n 192.168.1.100 kubeconfig --force
```

### 7. Worker ノードにロールラベルを付与

```bash
kubectl label node pi5-w1 node-role.kubernetes.io/worker=worker
kubectl label node pi5-w2 node-role.kubernetes.io/worker=worker
```

### 8. 動作確認

```bash
kubectl get nodes
talosctl -n 192.168.1.100 get discoveredvolumes | grep EPHEMERAL
talosctl -n 192.168.1.100 service etcd
```

### ノードの再セットアップ

SD カード入れ替え or 完全クリーン化：

```bash
# 1) reset (既存 Talos なら) または NVMe wipe (maintenance mode なら)
talosctl -n <node-ip> reset --system-labels-to-wipe STATE,EPHEMERAL \
  --reboot --graceful=false
# (maintenance mode で旧 partition が残ってる場合)
talosctl -n <node-ip> wipe disk nvme0n1 --drop-partition --insecure

# 2) apply-config (例: w1 を再 install。hostname は inline で埋める)
talosctl apply-config -n 192.168.1.101 -f worker.yaml \
  --config-patch @talos/patches/volume-ephemeral-nvme.yaml \
  --config-patch @talos/patches/cilium.yaml \
  --config-patch @talos/patches/kernel-args.yaml \
  --config-patch @talos/patches/talos-logging.yaml \
  --config-patch $'apiVersion: v1alpha1\nkind: HostnameConfig\nhostname: pi5-w1' \
  --insecure

# 3) upgrade で kernel arg 入り UKI (schematic) を install (apply-config だけでは反映されない)
talosctl upgrade -n 192.168.1.101 \
  --image factory.talos.dev/metal-installer/9f6f8580f1c311c35bf28174fab6b451061a9458a7d642a4e9fd439f1f8d809c:$(cat talos/version) \
  --wait
```

SD 焼き直しだけで etcd データ温存で復旧する手順と挙動は [Issue #33](https://github.com/keleveni/homelab-k8s/issues/33) に記録。

## Incidents / Troubleshooting

過去のインシデントと学びは GitHub Issues に記録 (`[incident]` プレフィックス):

- [#22](https://github.com/keleveni/homelab-k8s/issues/22) PCIe ASPM L1 復帰失敗による CP 瞬死 → `pcie_aspm=off`
- [#33](https://github.com/keleveni/homelab-k8s/issues/33) Talos SBC イメージの EPHEMERAL 配置と SD/NVMe 分割の理由
- [#37](https://github.com/keleveni/homelab-k8s/issues/37) NVMe APST 復帰失敗で worker 瞬死 → `nvme_core.default_ps_max_latency_us=0`
- [#39](https://github.com/keleveni/homelab-k8s/issues/39) クラスタダウン & Grafana PVC 権限エラー
- [#40](https://github.com/keleveni/homelab-k8s/issues/40) kube-prometheus-stack upgrade が 17 日間失敗していた
- [#41](https://github.com/keleveni/homelab-k8s/issues/41) Prometheus subPath + overlay バグでデータ消失
- [#42](https://github.com/keleveni/homelab-k8s/issues/42) 100Mbps ハブ起因の帯域飽和でノード孤立
