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
└── nixos/                        # NixOS flake (flake.nix/flake.lock + nas host config)
    ├── flake.nix / flake.lock    # NixOS flake (flake URL は ?dir=nixos で参照)
    ├── hosts/nas/                # nas host config
    └── modules/                  # cd (auto-rebuild) / database / nas / apps ...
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

## Active investigation (2026-06-11 時点)

**「沈黙ハング」の正体が node 内部の silent network-path wedge と判明** (重大な仮説転換)。従来の NVMe/PCIe compute hang 説は後退。

- 6/5 イベントを NAS 常駐 UART/ping-watch が完全捕捉 → **ノードは生存・network データパスだけ wedge** を初めて可視化 (Issue #43 の 2026-06-10/06-11 コメント、memory `project_nvme_pcie_hang.md`)
- 物理切り分け確定: **cable 抜き差し=復活せず / reboot=即復活** → node 内部 wedge、switch/cable 棄却
- 容疑: RPi5 の onboard NIC (`macb`/`end0`) がぶら下がる **RP1 southbridge 経由の内部 PCIe link**。NVMe は別 PCIe ドメインなので無傷
- **調査の穴**: 過去の AER baseline は NVMe 側 (`0001:xx`) のみ、**RP1 側 (`0000:xx`) の AER は未確認**
- 外部観測は NAS 常駐化済 (ping-watch + UART capture、Issue #43、commit 1cc2337)。UART serial 対応確定: `029QEVEH`=w1 / `02U9PU7B`=w2 (cp は UART 無し)
- 旧 NVMe/PCIe 段階切り分けメモ: Issue #43 に全文 archive (docs/investigations は撤去)

## 重要な対策設定 (sysfs 確認可能)

`pcie_aspm=off` + `nvme_core.default_ps_max_latency_us=0` が **全 3 ノード boot 時に焼き込み済**:

```bash
talosctl read /proc/cmdline -n 192.168.1.100  # cmdline 確認
talosctl list /sys/bus/pci/devices/0001:01:00.0/link/ -n 192.168.1.100
# → 空 (l1_aspm 等が無い) = ASPM 完全 disable
```

これらは idle 由来 wedge を防ぐが、active trigger には効かない (詳細は Issue #43)。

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
- 過去 incident / 調査メモ: GitHub Issues に集約 (docs/incidents・docs/investigations とも撤去済、沈黙ハング調査メモは Issue #43 に全文 archive)
- NAS / NixOS GitOps: `nixos/` + memory `project_nas_gitops.md`

## 質問 / 不確実な点があれば user に確認

user は homelab を運用してる本人なので、判らない・確証取れない事項は質問するのが速い。とくに「過去にどんな手動操作したか」は git に残らないので user の記憶が真実のソース。
