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
| OS | Talos Linux v1.13.0 |
| Kubernetes | v1.35.2 |
| Container Runtime | containerd 2.1.6 |
| CNI | Cilium 1.19.3 (kube-proxy replacement) |
| Storage (system) | EPHEMERAL on NVMe (VolumeConfig), boot on SD card |
| Storage (PV) | local-path-provisioner (`/opt/local-path-provisioner`) |
| Deployment | `helm install` 直実行 (Flux 未導入、repo は HelmRelease YAML を将来用に保持) |

## Network & Access

| Layer | Component |
|-------|-----------|
| External ingress | **Cloudflare Tunnel** (cloudflared, outbound QUIC、inbound ポート開放不要) |
| In-cluster routing | ingress-nginx (Service: ClusterIP) |
| DNS | Cloudflare DNS (proxied) |
| DDoS / WAF / TLS | Cloudflare edge (Universal SSL、Origin cert 不要) |

## Services

| Service | URL | Namespace |
|---------|-----|-----------|
| Vaultwarden | `https://vault.keleveni.com` | vaultwarden |
| Grafana | Grafana Cloud (外部、self-host なし) | — |

## Traffic Flow

```mermaid
graph LR
  Client[Client<br/>LAN / Internet] --> CF[Cloudflare Edge<br/>DDoS + WAF + TLS]
  CF -->|QUIC tunnel| CFD[cloudflared Pod<br/>2 replicas]
  subgraph K8s[K8s Cluster]
    CFD --> NG[ingress-nginx<br/>ClusterIP]
    NG --> VW[Vaultwarden]
  end
```

Cloudflare Tunnel が outbound 接続で両側をつなぐため、**ルーターの port forward、public IP、DDNS、MetalLB は不要**。LAN 内クライアントも同じ URL でアクセスでき、DNS 解決は Cloudflare edge IP を返すので経路は `Client → CF → Tunnel → cluster`（一度 internet に出て戻る）。

## Deployment

現状はリポジトリから `kubectl apply -k` + `helm install` を手動実行。将来 Flux 導入するなら `clusters/homelab/*/helmrelease.yaml` がそのまま使える構造。

適用順:

```bash
# 1) Cilium (Talos 用に capabilities / cgroup.autoMount=false が必須、values は HelmRelease から切り出し)
helm install cilium cilium/cilium -n kube-system --version 1.19.3 \
  -f clusters/homelab/cilium/values.yaml

# 2) ingress-nginx (ClusterIP)
helm install ingress-nginx ingress-nginx/ingress-nginx \
  -n ingress-nginx --create-namespace --version 4.12.1 \
  --set controller.service.type=ClusterIP

# 3) local-path-provisioner
helm install local-path-provisioner kir4h/local-path-provisioner \
  -n local-path-storage --create-namespace --version 0.0.35 \
  -f clusters/homelab/local-path-storage/values.yaml   # HelmRelease.spec.values を values.yaml に切り出して使う

# 4) Grafana Cloud k8s-monitoring
helm install grafana-k8s-monitoring grafana/k8s-monitoring \
  -n monitoring --create-namespace --version 3.8.6 \
  -f clusters/homelab/monitoring/values.yaml

# 5) apps 群
kubectl apply -k clusters/homelab/apps/cloudflared/
kubectl apply -k clusters/homelab/apps/vaultwarden/
```

## Secrets (Git 管理外)

### 1. cloudflared-token

Cloudflare Zero Trust → Networks → Tunnels で Tunnel 作成 → Token 発行：

```bash
kubectl create ns cloudflared
read -s TOKEN && \
  kubectl -n cloudflared create secret generic cloudflared-token \
    --from-literal=token="$TOKEN" && unset TOKEN
```

Public Hostname 登録 (Cloudflare Dashboard UI):
- `vault.keleveni.com` → `http://ingress-nginx-controller.ingress-nginx.svc.cluster.local:80`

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

### 5. Vaultwarden database URL (Neon Postgres)

Vaultwarden は Neon (外部 Postgres) を DB として使用、local PV に依存しない HA 構成。

```bash
kubectl create ns vaultwarden
read -s DB_URL   # Neon dashboard の connection string (postgresql://user:pw@...)
kubectl -n vaultwarden create secret generic vaultwarden-db-url \
  --from-literal=DATABASE_URL="$DB_URL"
unset DB_URL
```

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

**重要**: Talos の SBC イメージ特性で EPHEMERAL の配置先に注意が必要。詳細は [Issue #33](https://github.com/kodaikumatani/homelab-k8s/issues/33) 参照。

## Talos image (Image Factory)

RPi5 向け Talos イメージは [Image Factory](https://factory.talos.dev) でスキーマ生成後に DL する。

- **Schematic ID**: `a636242df247ad4aad2e36d1026d8d4727b716a3061749bd7b19651e548f65e4`
  - Overlay: `siderolabs/sbc-raspberrypi`
  - Extensions: なし
- **DL**:
  ```bash
  curl -L -o talos-arm64-rpi5-v1.13.0.raw.xz \
    https://factory.talos.dev/image/a636242df247ad4aad2e36d1026d8d4727b716a3061749bd7b19651e548f65e4/v1.13.0/metal-arm64.raw.xz
  ```
  注意: ブラウザの「ページを保存」ではなく必ず**リンク保存** or `curl` で取得する (HTML を保存すると 13KB の壊れたファイルになる)
- **SD 焼き込み** (mac の例):
  ```bash
  diskutil unmountDisk /dev/diskN
  xz -dc talos-arm64-rpi5-v1.13.0.raw.xz | sudo dd of=/dev/rdiskN bs=4m status=progress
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
- `volume-ephemeral-nvme.yaml` — EPHEMERAL を NVMe に配置 (etcd 安定化、[Issue #33](https://github.com/kodaikumatani/homelab-k8s/issues/33))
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

# 3) upgrade で UKI cmdline に extraKernelArgs を焼き込む (apply-config だけでは反映されない)
talosctl upgrade -n 192.168.1.101 \
  --image factory.talos.dev/metal-installer/a636242df247ad4aad2e36d1026d8d4727b716a3061749bd7b19651e548f65e4:v1.13.0 \
  --wait
```

SD 焼き直しだけで etcd データ温存で復旧する手順と挙動は [Issue #33](https://github.com/kodaikumatani/homelab-k8s/issues/33) に記録。

## Incidents / Troubleshooting

過去のインシデントと学びは GitHub Issues に記録 (`[incident]` プレフィックス):

- [#22](https://github.com/kodaikumatani/homelab-k8s/issues/22) PCIe ASPM L1 復帰失敗による CP 瞬死 → `pcie_aspm=off`
- [#33](https://github.com/kodaikumatani/homelab-k8s/issues/33) Talos SBC イメージの EPHEMERAL 配置と SD/NVMe 分割の理由
- [#37](https://github.com/kodaikumatani/homelab-k8s/issues/37) NVMe APST 復帰失敗で worker 瞬死 → `nvme_core.default_ps_max_latency_us=0`
- [#39](https://github.com/kodaikumatani/homelab-k8s/issues/39) クラスタダウン & Grafana PVC 権限エラー
- [#40](https://github.com/kodaikumatani/homelab-k8s/issues/40) kube-prometheus-stack upgrade が 17 日間失敗していた
- [#41](https://github.com/kodaikumatani/homelab-k8s/issues/41) Prometheus subPath + overlay バグでデータ消失
- [#42](https://github.com/kodaikumatani/homelab-k8s/issues/42) 100Mbps ハブ起因の帯域飽和でノード孤立
