# CLAUDE.md

このファイルは agent / subagent 向けの project context。新規 agent はまずこれを読んでから作業すること。

## What this is

Raspberry Pi 5 × 3 台で構築した Talos Linux K8s homelab cluster の repository。
manifests / Talos patches / 調査メモが入っている。**Flux v2 (GitOps) 導入済** (2026-07-02 再導入、bootstrap 方式)。main に push すると `clusters/homelab` 配下が自動 reconcile される。例外: **cilium は手動 helm** (kube-system、Flux 管理外)、**monitoring は helm out-of-band** (kustomize 対象外)。

**永続化はすべて in-cluster** (2026-07-22 に NAS を廃止し RPi5 自己完結化)。DB は in-cluster PostgreSQL StatefulSet (`apps/postgres`)、immich 写真/DB は local-path。外部 NAS の NFS / 外部 postgres 依存は撤去済 (経緯は memory `incident_...` / `project_nas_gitops.md`)。

## Cluster topology

| node | role | IP | OS |
|---|---|---|---|
| `pi5-cp` | control plane | 192.168.1.100 | Talos v1.13.4 |
| `pi5-w1` | worker | 192.168.1.101 | Talos v1.13.4 |
| `pi5-w2` | worker | 192.168.1.102 | Talos v1.13.4 |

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
└── clusters/homelab/
    ├── kustomization.yaml        # top-level kustomize。Flux が reconcile する resources を列挙
    ├── flux-system/              # Flux bootstrap 生成物 (gotk-components/gotk-sync)
    │                             #   + decryption patch (sops)。self-manage 化済
    ├── cilium/                   # Helm values (HelmRelease 用、Flux 管理外・手動 helm 維持)
    ├── ingress-nginx/            # Flux HelmRelease (adopt 済)
    ├── local-path-storage/       # local-path SC (Flux 管理、immich/postgres の永続先)
    ├── monitoring/               # Grafana k8s-monitoring (helm-based、kustomize 対象外)
    │   ├── values.yaml
    │   └── secrets/grafana-cloud-credentials.sops.yaml
    └── apps/                     # 各 app kustomize。secret は SOPS→Flux 復号 (下記)
        ├── cloudflared/          # Cloudflare Tunnel (Flux 管理)
        ├── fan-control/          # (Flux 管理)
        ├── fluent-bit/           # Talos syslog → Grafana Cloud Loki (Flux 管理、稼働中)
        ├── immich/               # (Flux 管理。DB=in-cluster postgres、写真=local-path PVC。immich-db secret は手動維持)
        ├── postgres/             # in-cluster PostgreSQL (immich/vaultwarden DB) + R2 backup CronJob (Flux 管理)
        ├── nic-watchdog/         # Flux 未登録 (w2 ASPM 実験 #75 と衝突のため defer)
        └── vaultwarden/          # (Flux 管理、DB=in-cluster postgres)
```

## Operational conventions (重要)

### Deploy
- **Flux v2 (GitOps) 導入済** (2026-07-02 bootstrap 再導入)。`flux bootstrap github --owner=kodaikumatani --repository=homelab-k8s --branch=main --path=clusters/homelab --personal`
- main に merge → `clusters/homelab/kustomization.yaml` の resources が自動 reconcile。手動確認/急ぎは `flux reconcile source git flux-system && flux reconcile kustomization flux-system`
- 作業は main から branch → PR → merge。adoption は SSA、既存 live からドリフトしてると初回 apply で 1 回 rolling restart する (git が source of truth になる)
- **Flux 管理外 (手動維持)**: cilium (手動 helm、kube-system)、monitoring (helm out-of-band、chart `grafana/k8s-monitoring 3.8.8` 手動 pin。4.x は schema 変更で既存 values.yaml が通らない)、nic-watchdog (defer)
- Flux 状態/経緯の詳細は memory `project_flux_revival.md`

### Secrets
- **SOPS + age** で暗号化、private key は `~/Library/Application Support/sops/age/`。recipient (公開鍵) は `.sops.yaml` 参照
- **Flux が in-cluster 復号する** (flux-system Kustomization の `decryption: sops`、鍵は `flux-system` ns の Secret `sops-age` = `age.agekey`)。app の kustomization に `secrets/*.sops.yaml` を resources 登録すれば Flux が復号適用 → **手動 `sops -d | kubectl apply` は不要**
- **例外 (手動維持)**: `immich-db` (immich の DB 接続 secret、repo/live ズレの恐れがあり手動維持。現在は in-cluster postgres `postgres.postgres.svc.cluster.local` を指す) と fluent-bit の loki 認証 secret (repo 外) と monitoring の grafana-cloud-credentials (helm out-of-band) は Flux 管理外、従来どおり `sops -d | kubectl apply -f -`
- **in-cluster postgres の secret** (`apps/postgres/secrets/`): `postgres-superuser` (superuser pw) と `restic-r2` (R2 backup 認証) は Flux 管理。編集は `sops <file>.sops.yaml` で直接 (復号→編集→自動再暗号化)。プレースホルダ残存の確認は **必ず `sops -d` して中身を見る** (暗号化ファイルを grep しても無意味)
- 既存 SOPS secret: `clusters/homelab/monitoring/secrets/`、各 apps 配下 `secrets/`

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

### local-path PV (稼働中: immich 写真 / in-cluster postgres の永続先)
- SC `local-path` は Flux 管理 (`clusters/homelab/local-path-storage/`)、`WaitForFirstConsumer`。PV は最初に使う pod のノードに固定 (nodeAffinity immutable)
- subPath 使わないアプリは `/opt/local-path-provisioner` で OK (immich/postgres とも subPath 不使用。/opt は Talos で writable overlay = 実機で hostPath passthrough 確認済)
- Prometheus 等 subPath を使うアプリは `/var/mnt/local-path-provisioner` + `var-mnt-writable` Talos patch が必要
- immich (server + library PVC) と postgres は `nodeSelector: pi5-w2` で w2 固定・同居 (cross-node 依存削減)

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
- 外部観測は NAS 常駐だったが **NAS 廃止 (2026-07-22) に伴い撤去済** → 現在 UART/ping-watch の外部オブザーバは無い。再開するには観測対象外の別ホストが要る。UART serial 対応: `029QEVEH`=w1 / `02U9PU7B`=w2 (cp は UART 無し)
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
- NAS は **2026-07-22 に廃止** (in-cluster postgres + local-path へ移行、`nixos/` 削除済)。旧 NAS/NixOS GitOps の経緯は memory `project_nas_gitops.md` 参照

## 質問 / 不確実な点があれば user に確認

user は homelab を運用してる本人なので、判らない・確証取れない事項は質問するのが速い。とくに「過去にどんな手動操作したか」は git に残らないので user の記憶が真実のソース。
