# Grafana dashboards (source of truth)

このディレクトリの JSON が dashboard の正本。Grafana Cloud は push 型で本リポジトリから自動 provision していないため、**変更したら手で import** する（編集は repo 側で行い、UI で上書き import する運用）。

## Import 手順 (Grafana Cloud UI)

1. Dashboards → New → **Import**
2. JSON を貼り付け or アップロード
3. プロンプトで data source (Prometheus) を選ぶ
4. Save

`uid` を固定してあるので、再 import すると同じ dashboard を上書きする（重複作成されない）。

## dashboards

| file | uid | 用途 |
|---|---|---|
| `rpi5-network-wedge.json` | `rpi5-net-wedge` | Issue #43「沈黙ハング = network-path wedge」調査用。end0 の throughput flatline / データ欠落、drop、最終受信からの経過を可視化 |

### rpi5-network-wedge が使うメトリクス

Alloy が収集しているもの（2026-06-13 確認）:

- `node_network_transmit_bytes_total` / `node_network_receive_bytes_total`
- `node_network_transmit_drop_total` / `node_network_receive_drop_total`
- `node_network_up` — carrier/link 状態。`../values.yaml` の node-exporter `includeMetrics` に追加済 (helm release `grafana-k8s-monitoring` REVISION 3、config-reloader で hot-reload・pod 再起動なし)

**未収集**（必要なら `includeMetrics` に追加 → helm upgrade）:

- `node_network_(receive|transmit)_errs_total` — silent wedge では動かない可能性が高く優先度低のため見送り

### 読み方

- **TX/RX throughput が 0 に flatline、または線が途切れる** = data-path wedge の核心 signal。end0 が死ぬと node は Grafana Cloud へ push できず、系列が**欠落**として現れる
- **最終データ受信からの経過 (stat)** が赤 = その node が途絶。NAS 常駐 ping-watch / UART capture の死亡時刻と突き合わせる。※ 平常時も 〜60s（1スクレイプ間隔）はブレるので、戻らず増え続ける場合のみ異常
- **Carrier state (state-timeline)**: throughput が途切れた時間帯に carrier が UP のままなら link 層を棄却 → macb ドライバ / 内部 PCIe (RP1) 側に絞れる
