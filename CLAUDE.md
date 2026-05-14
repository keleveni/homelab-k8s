# CLAUDE.md

このファイルは agent / subagent 向けの project context。新規 agent はまずこれを読んでから作業すること。

## What this is

Raspberry Pi 5 × 3 台で構築した Talos Linux K8s homelab cluster の repository。
manifests / Talos patches / NixOS host config / 調査メモが入っている。Flux 未導入で deploy は手動 `helm install` + `kubectl apply -k`。

## Cluster topology

| node | role | IP | OS |
|---|---|---|---|
| `pi5-cp` | control plane | 192.168.1.100 | Talos v1.13.0 |
| `pi5-w1` | worker | 192.168.1.101 | Talos v1.13.0 |
| `pi5-w2` | worker | 192.168.1.102 | Talos v1.13.0 |

- K8s v1.35.2、Cilium 1.19.3 (kube-proxy replacement)、containerd 2.x
- SD ブート + NVMe データ (EPHEMERAL は NVMe)
- talosctl は **hostname だと resolve できないことがある**、IP 直指定が無難

## Repository structure

```
.
├── README.md                     # ユーザ向け overview / deploy 手順
├── CLAUDE.md                     # このファイル
├── controlplane.yaml             # Talos cp machine config (生成済)
├── worker.yaml                   # Talos worker machine config (生成済)
├── talosconfig                   # talosctl 設定
├── secrets.yaml                  # Talos secrets (絶対に再生成しない)
├── flake.nix / flake.lock        # NixOS flake (nas + 将来用 worker module)
├── talos/patches/                # Talos machine config patches
│   ├── cilium.yaml               # default CNI / kube-proxy 無効化
│   ├── kernel-args.yaml          # pcie_aspm=off + nvme_core.default_ps_max_latency_us=0
│   ├── talos-logging.yaml        # syslog forwarding to fluent-bit
│   └── volume-ephemeral-nvme.yaml
├── clusters/homelab/
│   ├── kustomization.yaml        # top-level kustomize (apps を列挙)
│   ├── cilium/                   # Helm values (HelmRelease 用、現状 manual helm install)
│   ├── ingress-nginx/
│   ├── local-path-storage/
│   ├── monitoring/               # Grafana k8s-monitoring (helm-based、kustomize 対象外)
│   │   ├── values.yaml
│   │   └── secrets/grafana-cloud-credentials.sops.yaml
│   └── apps/
│       ├── cloudflared/          # Cloudflare Tunnel
│       ├── fan-control/
│       ├── fluent-bit/           # Talos syslog → Grafana Cloud Loki (kustomize 経由)
│       ├── immich/
│       ├── nfs-provisioner/
│       └── vaultwarden/
├── nixos/                        # NixOS flake host configs (nas、過去 w1 用)
└── docs/investigations/          # 調査メモ (incident は GitHub Issue に移行済)
```

## Operational conventions (重要)

### Deploy
- **Flux 未導入**、`helm install` 直実行 + `kubectl apply -k`
- Helm chart version は手動 pin (例: monitoring は `grafana/k8s-monitoring 3.8.8`、chart 4.x で schema 変更があり既存 values.yaml が通らない)

### Secrets
- **SOPS + age** で暗号化、private key は `~/Library/Application Support/sops/age/`
- 適用は `sops -d <file> | kubectl apply -f -` (kustomize は SOPS 復号できない)
- 既存 SOPS secret: `clusters/homelab/monitoring/secrets/grafana-cloud-credentials.sops.yaml`、各 apps 配下

### PSA (Pod Security Admission)
- Talos default は `baseline`、hostPath/NET_RAW/privileged を使う ns は **明示的に privileged ラベル必須**
- 必要 ns 例: `logging`、`monitoring` (alloy-logs 用)、`local-path-storage`
- 付与:
  ```
  kubectl label namespace <ns> \
    pod-security.kubernetes.io/{enforce,audit,warn}=privileged --overwrite
  ```

### Talos machine config
- patch 構造: 4 共通 (cilium, kernel-args, talos-logging, volume-ephemeral-nvme) + 1 個別 (`HostnameConfig` を inline 上書き、commit 8156bf9)
- **kernel arg 変更は `talosctl apply-config` だけでは反映されない** — `talosctl upgrade` で A/B partition swap が必要 (UKI に焼き込まれる)
- list 系 (kernelParams 等) は strategic merge で **既存 entry を replace せず append**、JSON 6902 patch は multi-doc で reject される

### local-path PV
- subPath 使わないアプリは `/opt/local-path-provisioner` で OK (vaultwarden 等)
- Prometheus 等 subPath を使うアプリは `/var/mnt/local-path-provisioner` + `var-mnt-writable` Talos patch が必要

## Critical gotchas (やらかし防止)

| やらないこと | 理由 |
|---|---|
| `secrets.yaml` の再生成 | Talos cluster の認証鍵、再生成すると既存 node が全部 Unauthorized になる |
| `talosctl reset` を裸で実行 | SD カードブート破損、`--system-labels-to-wipe STATE,EPHEMERAL` を使う |
| PV の nodeAffinity 編集 | immutable、変更したい場合は PV 手動再作成 (memory `feedback_pv_recovery.md` 参照) |
| `talosctl --nodes <hostname>` | talosconfig に登録されてない node 名は resolver error、IP 直指定が安全 |
| Flux HelmRelease で `spec.upgrade.force: true` | SSA と衝突して使えない (memory `feedback_flux_upgrade_force.md`) |
| 勝手にコマンド実行 | user は事前説明を求める、実行前に必ず合図待ち |

## Active investigation (2026-05-14 時点)

**NVMe / PCIe 沈黙ハング切り分け** が現在進行中。n=9 件発生済、全成分撤去 → 容疑成分を段階復活させて trigger 特定する experiment phase。

- 詳細: `docs/investigations/2026-05-13-nvme-pcie-silent-hang.md`
- 現在 step: **Stage 5 step 1 = alloy-logs 単独復活** (2026-05-13 21:20 JST 開始、2-3 日観察)
- override values: `docs/investigations/stage5-step1-values.yaml`
- 次 step 計画: alloy-logs OK なら **node-exporter 単独**、その次は残り束ね

外部観測:
- Mac 側 tmux session `ping-watch` で 5 秒間隔の ICMP 死活ログ取得中 (`~/homelab-logs/ping-watch-*.log`)
- 次の死亡時刻を秒精度で捕捉する仕込み

## 重要な対策設定 (sysfs 確認可能)

`pcie_aspm=off` + `nvme_core.default_ps_max_latency_us=0` が **全 3 ノード boot 時に焼き込み済**:

```bash
talosctl read /proc/cmdline -n 192.168.1.100  # cmdline 確認
talosctl list /sys/bus/pci/devices/0001:01:00.0/link/ -n 192.168.1.100
# → 空 (l1_aspm 等が無い) = ASPM 完全 disable
```

これらは idle 由来 wedge を防ぐが、active trigger には効かない (詳細は investigation doc)。

## 参考コマンド

### Talos node access
```bash
talosctl read /proc/uptime -n 192.168.1.100
talosctl read /proc/cmdline -n <ip>
talosctl dmesg -n <ip>
talosctl list /sys/class/<dir>/ -n <ip>
talosctl read /sys/class/nvme/nvme0/firmware_rev -n <ip>
```

### Cluster query
```bash
kubectl get ns
kubectl -n <ns> get pods,daemonsets,deployments
kubectl -n monitoring describe daemonset <name>  # events で PSA reject 等確認
```

### SOPS
```bash
sops -d <file>.sops.yaml | kubectl apply -f -
```

### Helm (manual)
```bash
helm install <release> <repo>/<chart> --version <pin> \
  -n <ns> --create-namespace \
  -f <values>.yaml [-f <override>.yaml]
```

## Related memos / external context

- 詳細メモ: `~/.claude/projects/-Users-kodai-kumatani-ghq-github-com-kodaikumatani-homelab-k8s/memory/` 配下 (auto-memory、ユーザ profile / feedback / project state / reference)
- 過去 incident: GitHub Issues に移行済 (docs/incidents/ は撤去、commit 2d0fd11)
- 沈黙ハング詳細: `docs/investigations/2026-05-13-nvme-pcie-silent-hang.md`
- NAS / NixOS GitOps: `nixos/` + memory `project_nas_gitops.md`

## 質問 / 不確実な点があれば user に確認

user は homelab を運用してる本人なので、判らない・確証取れない事項は質問するのが速い。とくに「過去にどんな手動操作したか」は git に残らないので user の記憶が真実のソース。
