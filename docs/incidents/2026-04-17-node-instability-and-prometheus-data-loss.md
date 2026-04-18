# Incident: ノード複数回停止 & Prometheus TSDB の永続化が実は効いていなかった

- **発生日時**: 2026-04-17 (複数事象)
- **検知**: Grafana 応答鈍化 → ノード NotReady → Prometheus 過去メトリクス消失
- **影響範囲**: monitoring namespace 全般、途中 Vaultwarden / Hubble UI は無事
- **復旧完了**: 2026-04-17 18:20 JST 頃（subPath 根治）

## 症状

~1. **07:58 UTC: 3ノード同時再起動**~
   - dmesg から全ノードが同じ秒内にフレッシュブート（時刻 1970 スタート → NTP で 56 年跳躍）
   - ping 不通 → 手動再投入で復旧
2. **以降 talos-7pd-pv6 が不規則に NotReady**（ping→復旧→再不通の繰り返し）
3. **17:xx JST: talos-7sd-211 が ping 不通**
4. **Grafana UI で直近のメトリクス以外ごっそり消えている** と判明

## 原因 (二重構造)

### A. ~~物理層: 3ノード同時ダウンは電源系瞬断~~ → 修正: 100Mbps スイッチによるネットワーク帯域飽和

> **[2026-04-18 修正]** 「電源系瞬断」仮説は誤り。翌日の 2026-04-18 インシデントで、
> LAN スイッチが 100Mbps 固定の低性能品だったと確認。帯域飽和により
> kubelet heartbeat / etcd replication / kubePrism が同時タイムアウトし、
> ノードが「落ちた」状態に見えた。物理的な電源断は発生していない。
> 参照: [2026-04-18 incident](2026-04-18-node101-network-isolation.md)

- ~~3ノードが **2 秒以内に同時ブート** = 共通電源系統の瞬断としか説明がつかない~~
- **Ethernet が全ノード 100Mbps 固定** = 100Mbps スイッチが原因（当時「ケーブル/スイッチ疑い」と記載していた箇所が正解だった）
- **pwm-fan が全ノードで認識失敗**:
  ```
  platform cooling_fan: deferred probe pending: pwm-fan: Could not get PWM
  ```
  アクティブクーラー未制御（これは事実だが今回の同時ダウンとは無関係）

### B. Prometheus 永続化が実は効いていなかった (本命の発見)

再起動調査中に **Prometheus だけ過去 TSDB が消えている** ことが判明。PVC/PV 自体は存在するのに `/opt/local-path-provisioner/pvc-xxx/` が**完全に空**。

同じ local-path を使う Grafana / Vaultwarden の PV は無傷だったため「subPath を使う Prometheus 固有の何か」と推定。pod 内 `/proc/self/mountinfo` を見たところ:

```
1205 1198 0:62 /opt/local-path-provisioner/.../prometheus-db /prometheus rw,relatime
- overlay overlay lowerdir=.../containerd/snapshots/3/fs:...
  upperdir=/var/lib/containerd/.../snapshots/2245/fs
  workdir=/var/lib/containerd/.../snapshots/2245/work
```

**filesystem type が `overlay`** で upperdir が **コンテナの writable layer**。つまり:

- Prometheus は `/prometheus` に書いていたが、**PV ではなくコンテナ writable layer に落ちていた**
- pod 内からは自然に読み書きできる（overlay 経由）
- 物理 PV には一切書かれない（mtime が PVC 作成時から変化していないのが根拠）
- pod 破棄（=ノード再起動） = writable layer 消滅 = データ喪失

### 根本原因

**Talos の `/opt` が overlay (EPHEMERAL 上) として mount されている** + **local-path-provisioner のデフォルト保存先が `/opt/local-path-provisioner`** + **kubelet の subPath bind mount が overlay 越しのパスを正しく扱えない** の三位一体。

Grafana/Vaultwarden が無事だったのは subPath を使っていないから（PV 直マウント）。Prometheus は prometheus-operator 仕様で subPath 固定（`prometheus-db`）なのでこのバグを踏み抜いた。

## 復旧手順
~### Phase 0: Grafana/Prometheus のリソース limit 追加 (Issue #24 Phase 1)~

`clusters/homelab/monitoring/helmrelease.yaml`:

```yaml
grafana:
  resources:
    requests: { cpu: 50m, memory: 128Mi }
    limits:   { cpu: 500m, memory: 512Mi }

prometheus:
  prometheusSpec:
    resources:
      requests: { cpu: 200m, memory: 1Gi }
      limits:   { cpu: 1500m, memory: 2Gi }
```

**効果**: Grafana / Prometheus が暴走しても `OOMKilled` で pod 単位の再起動に留まり、ノード全体道連れを避ける。

### Phase 1: Talos MachineConfig patch で `/var/mnt` を書き込み可能に

Talos デフォルトでは `/var/mnt` は hostPath mount で read-only。以下の patch を追加:

```yaml
# patches/var-mnt-writable.yaml
machine:
  kubelet:
    extraMounts:
      - destination: /var/mnt
        type: bind
        source: /var/mnt
        options: [bind, rshared, rw]
```

3 ノード全てに apply:

```sh
talosctl -n 192.168.1.101 patch machineconfig --patch @patches/var-mnt-writable.yaml
talosctl -n 192.168.1.102 patch machineconfig --patch @patches/var-mnt-writable.yaml
talosctl -n 192.168.1.100 patch machineconfig --patch @patches/var-mnt-writable.yaml
```

**Applied configuration without a reboot** で kubelet だけ再起動、ノードダウン無し。

### Phase 2: local-path-provisioner の保存先を `/opt` → `/var/mnt` に移行

```sh
kubectl -n local-path-storage patch cm local-path-config --type=merge -p '{"data":{"config.json":"{\n  \"nodePathMap\": [\n    {\n      \"node\": \"DEFAULT_PATH_FOR_NON_LISTED_NODES\",\n      \"paths\": [\"/var/mnt/local-path-provisioner\"]\n    }\n  ]\n}\n"}}'
kubectl -n local-path-storage rollout restart deploy local-path-provisioner
```

### Phase 3: Prometheus PVC を作り直す

既存 PV は `/opt` 配下なので破棄、新規プロビジョニングさせる:

```sh
# operator が scale を戻さないよう一時停止
flux suspend hr -n monitoring monitoring
kubectl -n monitoring scale deploy monitoring-kube-prometheus-operator --replicas=0

# STS scale down → pod 削除 → PVC 削除 → scale up
kubectl -n monitoring scale sts prometheus-monitoring-kube-prometheus-prometheus --replicas=0
kubectl -n monitoring delete pvc prometheus-monitoring-kube-prometheus-prometheus-db-prometheus-monitoring-kube-prometheus-prometheus-0
kubectl -n monitoring scale sts prometheus-monitoring-kube-prometheus-prometheus --replicas=1

# 新 PV が /var/mnt/ に bind されたことを確認
kubectl get pv $(kubectl -n monitoring get pvc prometheus-monitoring-kube-prometheus-prometheus-db-prometheus-monitoring-kube-prometheus-prometheus-0 -o jsonpath='{.spec.volumeName}') -o jsonpath='{.spec.hostPath.path}{"\n"}'
# → /var/mnt/local-path-provisioner/pvc-xxx_monitoring_..._0

# 復帰
kubectl -n monitoring scale deploy monitoring-kube-prometheus-operator --replicas=1
flux resume hr -n monitoring monitoring
```

### 検証

```
$ kubectl -n monitoring exec prometheus-monitoring-kube-prometheus-prometheus-0 -c prometheus -- \
    cat /proc/self/mountinfo | grep /prometheus

802 795 259:10 /mnt/local-path-provisioner/.../prometheus-db /prometheus rw,relatime
- xfs /dev/nvme0n1p5 rw,...,prjquota
```

**filesystem type が `xfs`** (NVMe XFS 直マウント) に変化。writable layer fallback が解消。host から `talosctl ls` してもリアルタイムで TSDB ファイルが増えるのが見える。

## 教訓

1. **「PVC が bound」= 「データが永続化されている」ではない**。今回 PVC も PV もずっと存在していたが、実質ただの overlay で writable layer にしか書けていなかった。`/proc/self/mountinfo` で filesystem type を実測する習慣大事
2. **`/opt` が overlay mount されている環境で subPath を使う chart は要注意**。Prometheus Operator は固定で `subPath: prometheus-db` を使う → Talos デフォルトのまま local-path を使うと踏む。StatefulSet + subPath の組み合わせ全般でリスクあり
3. **Talos の hostPath は明示的 allowlist**。`/var/mnt` など任意の path を pod から書き込むには `machine.kubelet.extraMounts` が必須
4. **リソース limit なしで RPi5 のような小型ノードに pod を載せるとノードごと落ちる**。熱制御 (pwm-fan) やネットワーク (100Mbps) の問題と複合して致命的になりやすい
5. **ローカル storage だけで監視データを持つのは危険**。ノード故障時のために remote_write や定期 backup を別 issue (#23 / #25 Option B) で検討しておく

## 関連

- Issue #22 (control-plane 沈黙全般、pwm-fan / 電源問題)
- Issue #24 (Grafana が重くなるとノード応答不能) - Phase 1 対処済み
- Issue #25 (Prometheus TSDB 消失) - 本 incident で根治、Close 予定
- docs/incidents/2026-03-31-cluster-down-grafana-pvc.md (関連する過去の Grafana PVC 問題)
- docs/incidents/2026-04-17-grafana-upgrade-stuck-and-blackbox.md (同日別事案)

## 残課題

- [ ] `patches/var-mnt-writable.yaml` は repo に追加済み、**commit 未完了**
- [ ] `local-path-config` ConfigMap の変更が kubectl 直編集のまま = Flux 管理外。再構築で戻る (#26 として起票予定)
- [ ] pwm-fan 問題 (#22)
- [ ] 電源系の物理確認 (#22)
- [ ] Ethernet 100Mbps 問題
