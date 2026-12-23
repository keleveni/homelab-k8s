# CLAUDE.md

このファイルは agent / subagent 向けの project context。新規 agent はまずこれを読んでから作業すること。

## What this is

Raspberry Pi 5 × 3 台で構築した Talos Linux K8s homelab cluster の repository。
manifests / Talos patches / 調査メモが入っている。**Flux v2 (GitOps) 導入済** (2026-07-02 再導入、bootstrap 方式)。main に push すると `clusters/homelab` 配下が自動 reconcile される。例外: **cilium は手動 helm** (kube-system、Flux 管理外)、**monitoring は helm out-of-band** (kustomize 対象外)。

**永続化はすべて in-cluster** (2026-07-22 に NAS を廃止し RPi5 自己完結化)。DB は in-cluster PostgreSQL StatefulSet (`apps/postgres`)、immich 写真/DB は local-path。外部 NAS の NFS / 外部 postgres 依存は撤去済 (経緯は memory `incident_...` / `project_nas_gitops.md`)。

## Cluster topology

| node | role | IP |
|---|---|---|
| `pi5-cp` | control plane | 192.168.1.100 |
| `pi5-w1` | worker | 192.168.1.101 |
| `pi5-w2` | worker | 192.168.1.102 |

- Cilium (kube-proxy replacement)、containerd 2.x
- **version はドキュメントに書かない** (更新漏れで嘘になるため)。正は以下:
  - Talos: `talos/version` = **rollout の目標 version** (実ノードの値ではない。node ごとに upgrade するので途中は混在する)。Renovate PR (patch 含む) を rollout チケットとし、全ノード upgrade 後に merge。各ノードの実際の version は `talosctl version` / `kubectl get nodes -o wide`。ノード再 install 時は他ノードの実 version に揃える
  - Cilium: `clusters/homelab/cilium/helmrelease.yaml`
  - K8s / kernel / containerd: Talos 同梱。実機の値は `kubectl get nodes -o wide`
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
├── talos/version                 # Talos の rollout 目標 version (Renovate 検出対象)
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
    ├── local-path-storage/       # local-path SC (Flux 管理、immich/postgres の永続先)
    ├── monitoring/               # Grafana k8s-monitoring (helm-based、kustomize 対象外)
    │   ├── values.yaml
    │   └── secrets/grafana-cloud-credentials.sops.yaml
    └── apps/                     # 各 app kustomize。secret は SOPS→Flux 復号 (下記)
        ├── cloudflared/          # Cloudflare Tunnel (Flux 管理。ingress は token 方式で Cloudflare 側管理)
        ├── devenv/               # Antigravity から Remote-SSH する開発環境 (Flux 管理、w1 固定、$HOME=local-path PVC、
        │                         #   非 root sshd :2222・sudo 無し・PSA restricted、SA は read-only の view)
        │                         #   image は images/devenv/ を GHA で build → ghcr.io/keleveni/devenv
        ├── fan-control/          # (Flux 管理)
        ├── fluent-bit/           # Talos syslog → Grafana Cloud Loki (Flux 管理、稼働中)
        ├── immich/               # (Flux 管理。DB=in-cluster postgres、写真=local-path PVC。immich-db secret は手動維持)
        ├── lgtv-devmode/         # LG TV Developer Mode session 週次延長 CronJob (Flux 管理、token は SOPS)
        ├── postgres/             # in-cluster PostgreSQL (immich/vaultwarden DB) + R2 backup CronJob (Flux 管理)
        ├── nic-watchdog/         # macb wedge 検知 DS (Flux 管理、3 ノード。#43 決着後 observe に降格=検知/ログのみ、toggle せず)
        └── vaultwarden/          # (Flux 管理、DB=in-cluster postgres)
```

## Operational conventions (重要)

### Deploy
- **Flux v2 (GitOps) 導入済** (2026-07-02 bootstrap 再導入)。`flux bootstrap github --owner=keleveni --repository=homelab-k8s --branch=main --path=clusters/homelab --personal`
- main に merge → `clusters/homelab/kustomization.yaml` の resources が自動 reconcile。手動確認/急ぎは `flux reconcile source git flux-system && flux reconcile kustomization flux-system`
- 作業は main から branch → PR → merge。adoption は SSA、既存 live からドリフトしてると初回 apply で 1 回 rolling restart する (git が source of truth になる)
- **Flux 管理外 (手動維持)**: cilium (手動 helm、kube-system)、monitoring (helm out-of-band、chart `grafana/k8s-monitoring 3.8.8` 手動 pin。4.x は schema 変更で既存 values.yaml が通らない)
- ⚠️ **Flux 管理外の live-only パッチは `kubectl apply -k` で無言で消える**。2026-07-22 の NAS 廃止時、main から `kubectl apply -k apps/nic-watchdog/` した際に、live にしか無かった実験用 exclude patch が上書きされ、w2 の観測実験 (#76) が誰にも気づかれないまま停止した。live だけに置く変更は必ず期限と検証手段をセットにすること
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
- **kernel arg は schematic (`customization.extraKernelArgs`) 側で管理**、machineconfig は `grubUseUKICmdline: true` + `extraKernelArgs` 無し。旧方式 (`extraKernelArgs` + `grubUseUKICmdline: false`) は v1.13+ の新 upgrade API が arg を渡さず、2026-10 の v1.13.9 upgrade で **全ノードの `pcie_aspm=off` が無言で消えていた** (upgrade は成功扱い)。**upgrade 後は必ず `/proc/cmdline` を確認**
- list 系 (kernelParams 等) は strategic merge で **既存 entry を replace せず append**、JSON 6902 patch は multi-doc で reject される
- **installer image は必ず RPi5 factory schematic を使う** (`factory.talos.dev/metal-installer/9f6f8580f1c311c35bf28174fab6b451061a9458a7d642a4e9fd439f1f8d809c:<version>`、中身は `overlay: siderolabs/sbc-raspberrypi / rpi_5`)。plain upstream の `ghcr.io/siderolabs/installer` には overlay が無く、**RPi5 で起動しない成果物になる**
  - `worker.yaml` / `controlplane.yaml` の `install.image` は 2026-08-10 にこの factory image へ修正済 (再インストール経路の保険)
  - ただし **`talosctl upgrade` は machineconfig の `install.image` を見ない**。CLI のデフォルトはクライアント版数由来の plain upstream なので、**upgrade 時は毎回 `--image` で factory image を明示すること**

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

## silent network wedge (#43) — 決着済み (2026-08-10)

**原因 = `macb` の TSO/GSO TX-ring race。PCIe ASPM でも NVMe でもない。** 上流 siderolabs/sbc-raspberrypi#91 が機構を説明: multi-segment skb が TX DMA head を進めずに queue でき、`trans_start` が更新され続けるため汎用 `dev_watchdog` が永久に発火しない → **カーネルログを一切残さない silent wedge**。

判定根拠 (二重解離):

| 方向 | 結果 |
|---|---|
| 除去 | n=10〜11 の wedge は**全て `pcie_aspm=off` の状態で発生** (#43 のタイトルそのもの) → ASPM は必要条件でない |
| 追加 | v1.13.0 → **v1.13.4 で消滅**。差分は macb TX-stall watchdog patch (siderolabs/pkgs #1526/#1546 → #1564) で **network driver のみ** |
| 機構 | 上流 #91 が silent 性をコードで説明。#76 STEP 1 で **RP1 側 `0002:` 含む全デバイス AER 全ゼロ** (旧「調査の穴」を埋めて陰性) |

- **ASPM の役割 = 原因ではなく増悪因子**。#75 の load 正規化計測で **macb TX-stall 3×**。v1.13.4 の re-kick が全て救済するため wedge 化しない
- **これ以上の追加検証は不可能**。因果経路が kernel patch で塞がれており、待っても wedge は出ない。H1 を再検証するには v1.13.0 へ戻す必要があり、割に合わない
- 実験 #75/#76 は 2026-08-10 に close、**全 3 ノード `pcie_aspm=off` に統一**して収束
- 別死因との混同注意: **#22 (cp 瞬死) は ASPM が真犯人**。etcd の小 write が数秒毎 → L1 遷移頻発 → 復帰失敗。#43 とは別物で、`pcie_aspm=off` はこちらの対策として必須
- 外部オブザーバ (UART/ping-watch) は NAS 廃止 (2026-07-22) で撤去済。UART serial 対応: `029QEVEH`=w1 / `02U9PU7B`=w2 (cp は UART 無し)
- 旧 NVMe/PCIe 段階切り分けメモ: Issue #43 に全文 archive (docs/investigations は撤去)

## 重要な対策設定 (sysfs 確認可能)

`pcie_aspm=off` + `nvme_core.default_ps_max_latency_us=0` を **schematic 経由で UKI に焼き込む** (2026-10 の v1.13.9 upgrade で一度消失 → 2026-11-06 に全 3 ノード再適用済):

```bash
talosctl read /proc/cmdline -n 192.168.1.100  # cmdline 確認
talosctl list /sys/bus/pci/devices/0001:01:00.0/link/ -n 192.168.1.100
# → 空 (l1_aspm 等が無い) = ASPM 完全 disable
```

**3 ノードとも同一設定** (2026-08-10 に統一。それ以前は #75/#76 の実験で w1=素・w2=`policy=powersave` に分岐していた)。

これは **#22 (cp 瞬死 = PCIe L1 復帰失敗) の恒久対策**であって、#43 の network wedge には効かない (そちらは macb 側で v1.13.4 の kernel patch が対処済)。

ノード別に分岐させないこと: kernel arg の変更は `talosctl upgrade` が必要で即応できないのに対し、危険度を決める DB/etcd の載っているノードは pod 再配置で動く (実際 2026-07 の NAS 廃止で postgres が w2 へ移動し、「worker は NVMe idle だから安全」という前提が無言で崩れた)。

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
