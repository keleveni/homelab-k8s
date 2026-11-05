# Grafana alert rules (source of truth)

dashboards と同じく正本は repo。Grafana Cloud へ自動 provision していないため、**変更したら手で import** する。

## Import 手順 (Grafana Cloud UI)

1. Alerting → Alert rules → **Import** (Grafana-managed rules へ)
2. YAML をアップロード
3. folder `homelab` が無ければ作成される / 既存なら同じ `uid` のルールが上書きされる

data source の uid は Grafana Cloud 既定の `grafanacloud-logs` (Loki) を前提にしている。違う場合は
Connections → Data sources で uid を確認して書き換える。

通知先はルール側で指定していない = **default notification policy** の contact point に飛ぶ。

## rules

| file | uid | 用途 |
|---|---|---|
| `lgtv-devmode.yaml` | `lgtv-devmode-failed` | 延長 Job の全 retry 失敗を即時通知 |
| | `lgtv-devmode-remaining-low` | dead-man。8 日 ok ログ無し or 残り 800h 未満 |
