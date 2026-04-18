# Incident: .101 (worker) がネットワーク孤立 → カスケード障害

- **発生日時**: 2026-04-18 14:51 JST (05:51 UTC)
- **検知**: ノード NotReady、ping 不通、Talos API も `no route to host`
- **影響範囲**: talos-w5r-0uq (.101) の pod 全停止、直後に .100 (cp) も一時不安定化
- **復旧完了**: 2026-04-18 16:xx JST (.101 電源入れ直し) / 17:xx JST (.100 電源入れ直し)

## 症状タイムライン (UTC / JST)

- `05:51 / 14:51` kubelet が node status を post 不能に → node NotReady
- `05:52 / 14:52` .101 → `192.168.1.1:53` (DNS) が i/o timeout 連発
- `05:54 / 14:54` kubelet が `127.0.0.1:7445` (kubePrism) から EOF
- `06:55 / 15:55` kernel ログに `macb 1f00100000.ethernet end0: Link is Down`
- `07:xx / 16:xx` .101 物理電源入れ直し → 復活
- `07:4x / 16:4x` .100 (cp) が kubectl から `network is unreachable` → 電源入れ直し

## 原因

**LAN 側スイッチングハブが 100Mbps 止まりの低性能品** で、RPi5 native Gigabit 対応にも関わらず 3 ノードとも `speedMbit: 100` で張り付いていた:

```
$ talosctl -n 192.168.1.101 get link end0 -o yaml
...
    driver: macb
    speedMbit: 100
    port: TwistedPair
    duplex: Full
```

100Mbps の狭帯域で etcd replication / kubelet heartbeat / Cilium / Prometheus scrape 等が張り合い、バッファ飽和 → kubePrism / DNS / apiserver へのリクエストが軒並み timeout。OS 自体はクラッシュしていない（OOM / kernel panic / shutdown trigger は syslog に無し）が、外から見ると「落ちた」状態。

### 関連する負の連鎖

- .101 が孤立 → cp 側で etcd / controller-manager / scheduler が .101 宛てリソース更新でタイムアウト → kube-apiserver も一時応答不能に見える
- 結果 .100 まで巻き込まれた形で復旧作業中に "cp ダウン" が起き、二度目の物理電源入れ直しが要った

### fluent-bit syslog 受信器の配置ミスが調査を遅らせた

`fluent-bit-talos` pod は `.101` に pin されていた。まさに被害ノード上で syslog を受けていたので、孤立した瞬間に新規 syslog が書き込めなくなり、クラッシュ直前の状態把握が困難になった (PVC 内にある分は `talosctl cp` で事後救出可能だった)。

## 復旧手順

1. `.101` 電源入れ直し → Talos API / kubelet 復活、node Ready
2. 過渡的に `.100` の kube-apiserver が落ちたので `.100` も電源入れ直し → 全 3 ノード Ready
3. fluent-bit の PVC から `talos.log` を `talosctl -n .101 -e .101 cp /var/mnt/local-path-provisioner/pvc-xxx_logging_talos-syslog/talos.log /tmp/dump` で回収 (`talosctl read` は 4.6MB で打ち切られるので `cp` が必須)
4. 05:50-05:55 UTC 窓を grep → ネットワーク孤立が原因と確定

## 恒久対策

- [x] **スイッチングハブを Gigabit 対応品に交換** ← 2026-04-19 実施済み
- [x] 交換後 `talosctl get link end0` で `speedMbit: 1000` を確認 ← 2026-04-19 全3ノード確認済み
- [ ] `fluent-bit-talos` を `.100` か `.102` に移して、ログ収集ノードと障害発生ノードを分離 (nodeSelector 変更)
- [ ] `KubeNodeNotReady` Alertmanager 通知先設定 (Slack / mail) の疎通確認
- [ ] Talos ethtool extension は当面見送り（ハブ交換で解決見込み）

## 教訓

1. **RPi5 の `speedMbit: 100` は常に要警戒サイン**。前回 2026-04-17 incident でも同じ症状を書き残していたが、その時は "ケーブル/スイッチ疑い" で止めていた。次回見た瞬間にまず物理層交換判断する。
2. **syslog 受信器を "被害を受けやすいノード" に置くな**。今回たまたま PVC に残っていたから救えたが、孤立中にログが取れない = ポストモーテムが半分死ぬ。
3. **"ノードダウン" に見えても OS は生きてる可能性がある**。`talosctl get link / ping / DNS` の粒度で外界との接続を切り分けると正しい原因に早く辿り着く。
4. **`talosctl read` は大きめのファイルで暗黙に打ち切られる**（今回 4.6MB で停止）。PVC 等から丸ごと取り出すには `talosctl cp` を使う。

## 関連

- docs/incidents/2026-04-17-node-instability-and-prometheus-data-loss.md — 残課題に "Ethernet 100Mbps 問題" として記載されていた同根症状
- Issue #22 (control-plane 沈黙全般) — 本件も同じクラスタの "謎ダウン" の一例
