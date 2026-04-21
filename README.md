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
| OS | Talos Linux v1.12.6 |
| Kubernetes | v1.35.2 |
| Container Runtime | containerd 2.1.6 |
| CNI | Cilium (kube-proxy replacement + Hubble) |
| Storage | EPHEMERAL on NVMe (VolumeConfig), boot on SD card |
| GitOps | Flux v2 (prune enabled) |

## Network & Access

| Layer | Component |
|-------|-----------|
| Load Balancer | MetalLB (L2 mode, 192.168.1.200-210) |
| Ingress | ingress-nginx (LoadBalancer via MetalLB) |
| TLS | Cloudflare Origin certificate (15-year, cert-manager 不要) |
| WAN DNS | Cloudflare DNS (proxied) + cloudflare-ddns (A record auto-update) |
| DDoS / WAF | Cloudflare proxy (orange cloud) |

## Services

| Service | URL | Namespace |
|---------|-----|-----------|
| Grafana | `https://grafana.keleveni.com` | monitoring |
| Vaultwarden | `https://vault.keleveni.com` | vaultwarden |
| Hubble UI | `https://hubble.keleveni.com` | cilium |
| Prometheus | ClusterIP (internal) | monitoring |

## Traffic Flow

外部・LAN ともに Cloudflare プロキシ経由で同一ドメインでアクセス可能（ヘアピン NAT はポートフォワードで解決済み）。

```mermaid
graph LR
  Client[Client<br>LAN / Internet] --> CF[Cloudflare Edge<br>DDoS + WAF + TLS]
  CF --> WAN[Public IP<br>Dynamic DNS]
  WAN --> RT[Router<br>TCP 443 DNAT]
  RT --> ML[MetalLB<br>192.168.1.200]
  subgraph K8s Cluster
    ML --> NG[ingress-nginx<br>Origin cert TLS]
    NG --> GF[Grafana]
    NG --> VW[Vaultwarden]
    PM[Prometheus] -.-> GF
    NE[node-exporter<br>× 3 nodes] -.-> PM
  end
```

## GitOps (Flux)

```mermaid
graph LR
  GH[GitHub<br>homelab-k8s] -- poll --> FX[Flux]
  subgraph K8s Cluster
    FX -- deploy --> HR[HelmReleases]
    FX -- deploy --> KS[Kustomizations]
  end
```

Flux Kustomization の依存関係:

```
flux-system (main)
├── metallb          ← HelmRelease
├── metallb-config   ← IPAddressPool / L2Advertisement (dependsOn: flux-system)
├── ingress-nginx    ← HelmRelease (dependsOn: metallb)
├── cloudflare-ddns  ← Deployment
├── monitoring       ← HelmRelease (dependsOn: ingress-nginx)
└── vaultwarden      ← Deployment + Ingress
```

## Secrets (Git 管理外)

以下は手動で作成が必要:

### 1. Cloudflare Origin certificate

Cloudflare Dashboard → SSL/TLS → Origin Server → Create Certificate (`*.keleveni.com`)

```bash
kubectl create secret tls cloudflare-origin-tls -n monitoring \
  --cert=origin.pem --key=origin.key
kubectl create secret tls cloudflare-origin-tls -n vaultwarden \
  --cert=origin.pem --key=origin.key
kubectl create secret tls cloudflare-origin-tls -n cilium \
  --cert=origin.pem --key=origin.key
```

Hubble UI Ingress (`hubble.keleveni.com`) を使う場合は、Cloudflare DNS に `hubble` の CNAME（Tunnel 等）を追加。Hubble UI は組み込み認証を持たないため、**basic-auth Secret (下記) は必須**。可能なら Cloudflare Access も前段に置くと二重化できる。

### 2. cloudflare-ddns API token

Cloudflare Dashboard → API Token → Zone DNS Edit

```bash
kubectl create secret generic cloudflare-ddns -n cloudflare-ddns \
  --from-literal=api-key='YOUR_CLOUDFLARE_API_TOKEN'
```

### 3. Grafana admin password

```bash
kubectl create secret generic grafana-admin -n monitoring \
  --from-literal=admin-user=admin \
  --from-literal=admin-password='YOUR_PASSWORD'
```

### 4. Hubble UI basic-auth

Hubble UI は認証機構を持たないため Ingress 側で basic-auth をかける。`htpasswd` で Secret を作成:

```bash
htpasswd -c /tmp/hubble-ui.htpasswd USERNAME        # パスワード対話入力
kubectl create secret generic hubble-ui-basic-auth -n cilium \
  --from-file=auth=/tmp/hubble-ui.htpasswd
rm /tmp/hubble-ui.htpasswd
```

### 5. Vaultwarden admin token

```bash
kubectl create secret generic vaultwarden-admin -n vaultwarden \
  --from-literal=admin-token='YOUR_ADMIN_TOKEN'
```

### 6. Grafana Cloud credentials (k8s-monitoring)

Grafana Cloud の Kubernetes Integration ウィザードで生成した metrics / logs 用トークンと
instance ID を 1 つの Secret にまとめて保管。`clusters/homelab/monitoring/values.yaml` の
`destinations[].secret` から参照される。

```bash
kubectl create namespace monitoring
kubectl create secret generic grafana-cloud-credentials -n monitoring \
  --from-literal=metrics-username='YOUR_METRICS_INSTANCE_ID' \
  --from-literal=metrics-password='YOUR_METRICS_TOKEN' \
  --from-literal=logs-username='YOUR_LOGS_INSTANCE_ID' \
  --from-literal=logs-password='YOUR_LOGS_TOKEN'
```

同じトークンで metrics/logs 両方書けるなら `metrics-password` と `logs-password` に同値を入れる。

## Router Settings

| Setting | Value |
|---------|-------|
| Port Forward | WAN TCP 443 → 192.168.1.200 |

## Prerequisites

- Raspberry Pi 5 × 3
- SD card × 3
- NVMe SSD × 3
- [talosctl](https://www.talos.dev/latest/introduction/getting-started/#talosctl)
- kubectl
- Cloudflare account (domain managed)

## Talos image (Image Factory)

RPi5 向け Talos イメージは [Image Factory](https://factory.talos.dev) でスキーマ生成後に DL する。

- **Schematic ID**: `a636242df247ad4aad2e36d1026d8d4727b716a3061749bd7b19651e548f65e4`
  - Overlay: `siderolabs/sbc-raspberrypi`
  - Extensions: なし
- **DL**:
  ```bash
  curl -L -o talos-arm64-rpi5-v1.12.6.raw.xz \
    https://factory.talos.dev/image/a636242df247ad4aad2e36d1026d8d4727b716a3061749bd7b19651e548f65e4/v1.12.6/metal-arm64.raw.xz
  ```
  注意: ブラウザの「ページを保存」ではなく必ず**リンク保存** or `curl` で取得する (HTML を保存すると 13KB の壊れたファイルになる)
- **SD 焼き込み**:
  ```bash
  diskutil unmountDisk /dev/diskN
  xz -dc talos-arm64-rpi5-v1.12.6.raw.xz | sudo dd of=/dev/rdiskN bs=4m status=progress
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

### 4. config apply (各ノードがメンテナンスモードで起動している状態で)

`patches/` 以下を全部 apply する必要がある:

- `volume-ephemeral-nvme.yaml` — EPHEMERAL を NVMe に配置 (etcd 安定化)
- `cilium.yaml` — デフォルト CNI 無効化 + kube-proxy 無効化 (Cilium が肩代わり)
- `kernel-args.yaml` — **`pcie_aspm=off` を追加** (ASPM L1 復帰失敗で CP が瞬死する問題の回避、Issue #22)。`grubUseUKICmdline: false` も同時指定しないと UKI 側 cmdline が優先され args が効かない

```bash
# Control Plane
talosctl apply-config -n 192.168.1.100 -f controlplane.yaml \
  --config-patch @patches/volume-ephemeral-nvme.yaml \
  --config-patch @patches/cilium.yaml \
  --config-patch @patches/kernel-args.yaml \
  --insecure

# Worker 1
talosctl apply-config -n 192.168.1.101 -f worker.yaml \
  --config-patch @patches/volume-ephemeral-nvme.yaml \
  --config-patch @patches/cilium.yaml \
  --config-patch @patches/kernel-args.yaml \
  --insecure

# Worker 2
talosctl apply-config -n 192.168.1.102 -f worker.yaml \
  --config-patch @patches/volume-ephemeral-nvme.yaml \
  --config-patch @patches/cilium.yaml \
  --config-patch @patches/kernel-args.yaml \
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
# hostname は talosctl gen で自動生成された UID ベース (e.g. talos-xxx-xxx)
kubectl get nodes
kubectl label node <worker-1-hostname> node-role.kubernetes.io/worker=
kubectl label node <worker-2-hostname> node-role.kubernetes.io/worker=
```

### 8. 動作確認

```bash
kubectl get nodes
talosctl -n 192.168.1.100 get discoveredvolumes | grep EPHEMERAL
talosctl -n 192.168.1.100 service etcd
```

### ノードの再セットアップ

SD カード入れ替えなどで再セットアップする場合:

```bash
talosctl -n <node-ip> reset --system-labels-to-wipe STATE,EPHEMERAL \
  --reboot --graceful=false

talosctl apply-config -n <node-ip> -f <controlplane|worker>.yaml \
  --config-patch @patches/volume-ephemeral-nvme.yaml \
  --config-patch @patches/cilium.yaml \
  --config-patch @patches/kernel-args.yaml \
  --insecure
```

### SD 焼き直しだけで復旧する場合の挙動 (2026-04-18 の経験)

3台全部 SD を焼き直して config apply しても、**NVMe 上の EPHEMERAL は残ったまま**なので etcd データ (cluster state、node secrets、Flux 状態、PV ディレクトリ) は全部保持される。

- `talosctl bootstrap` は "etcd data directory is not empty" (AlreadyExists) エラーを返すが**これは正常**。既存 data でそのまま etcd が起動する
- secrets.yaml が同じ = CA が同じ なので、新しく焼いた SD + 既存 etcd で矛盾なく接続できる
- machine UID は SD 焼き直しで再生成されるため、新しい hostname (`talos-xxx-xxx`) で登録される。**古い node エントリが NotReady のゴーストとして残る**ので手動削除が必要:
  ```bash
  kubectl get nodes   # 古い hostname を確認
  kubectl delete node <old-hostname> ...
  ```
- 完全クリーンに戻したい場合は、SD に加えて NVMe も `reset --system-labels-to-wipe STATE,EPHEMERAL` で消すか、`wipefs` 等で物理 wipe する

---

## Troubleshooting: RPi5 + Talos で etcd が不安定になる問題

### 症状

- etcd のヘルスチェックが 1〜2 分おきに OK/Fail を繰り返す (flapping)
- kube-controller-manager / kube-scheduler が CrashLoopBackOff
- ManifestApplyController が etcd タイムアウトで RBAC マニフェストを適用できない
- kubelet が Authorization error でノード登録できない
- 最悪の場合、kube-apiserver のプロセスが D (disk sleep) でハング

### 根本原因

**RPi5 の SBC イメージ (dd) では `machine.install.disk` の設定が無視される。**

Talos は SD カードに `dd` で焼いた時点で「インストール済み」と判断し、SD カードをシステムディスクとして使い続ける。`install-disk: /dev/nvme0n1` を指定しても、EPHEMERAL パーティション（etcd データ、コンテナイメージ）は SD カード上に作成される。

SD カードの I/O 性能が低いため etcd の fsync がタイムアウトし、ヘルスチェックが flapping → RBAC が適用できない → API サーバーが認証を通さない、という連鎖的な障害が発生する。

### 解決策: VolumeConfig で EPHEMERAL を NVMe に配置

`patches/volume-ephemeral-nvme.yaml`:

```yaml
apiVersion: v1alpha1
kind: VolumeConfig
name: EPHEMERAL
provisioning:
  diskSelector:
    match: disk.transport == 'nvme' && !system_disk
  grow: true
  minSize: 2GiB
```

適用後の確認:

```bash
talosctl -n <node> get discoveredvolumes | grep EPHEMERAL
# → nvme0n1pX  EPHEMERAL

talosctl -n <node> mounts | grep /var
# → /dev/nvme0n1pX  /var
```

### 結果

| 項目 | 変更前 (SD カード) | 変更後 (NVMe) |
|------|-------------------|--------------|
| EPHEMERAL の場所 | mmcblk0 (SD) | nvme0n1 (NVMe) |
| etcd flapping | 1〜2分おきに OK/Fail | なし |
| SD カードの速度要件 | 高性能必須 | 低速でも OK |
| EPHEMERAL 容量 | 62 GB | 254 GB |

### 注意事項

- `talosctl reset` (通常) は SD カードのブートイメージを破損する。**必ず `--system-labels-to-wipe STATE,EPHEMERAL`** を使うこと
- SBC イメージ (dd) では `machine.install.disk` は効果がない。NVMe を使うには VolumeConfig が必須
- VolumeConfig は EPHEMERAL が未作成の状態でのみ適用される。既存の EPHEMERAL がある場合は reset が必要
- `secrets.yaml` は一度生成したら再生成しない
