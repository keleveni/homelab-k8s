# Grafana alert rules (source of truth)

dashboards と同じく正本は repo。Grafana Cloud (`https://kodaikumatani.grafana.net`) へ自動 provision していないため、**変更したら手で反映**する。

- folder: `homelab-alerts` (既存の `homelab-network` group と同居)
- labels: `service` / `severity`。notification policy は `service=homelab-wedge` のみ oncall、それ以外は default (email)
- lgtv-devmode は rule の `notification_settings.receiver: homelab-oncall` で IRM 直送 (email には流さない)
- data source uid: `grafanacloud-logs` (Loki) / `grafanacloud-prom` (Prometheus)

## 反映手順

### API (provisioning API で group 単位に PUT、uid 固定なので上書き)

Service Account token (Editor) を `~/.config/grafana/token` (600) に置いた上で:

```bash
f=clusters/homelab/monitoring/alerts/lgtv-devmode.yaml
ruby -ryaml -rjson -e '
  g = YAML.load_file(ARGV[0])["groups"].first
  rules = g["rules"].map { |r| r.slice("uid","title","condition","data","noDataState","execErrState","for","annotations","labels","notification_settings")
    .merge("folderUID" => g["folder"], "ruleGroup" => g["name"], "orgID" => g["orgId"]) }
  puts JSON.generate("title" => g["name"], "folderUid" => g["folder"],
                     "interval" => g["interval"].to_i * 60, "rules" => rules)' "$f" |
curl -sS -X PUT -H "Authorization: Bearer $(cat ~/.config/grafana/token)" \
  -H 'Content-Type: application/json' -H 'X-Disable-Provenance: true' --data @- \
  "https://kodaikumatani.grafana.net/api/v1/provisioning/folder/homelab-alerts/rule-groups/lgtv-devmode"
```

`X-Disable-Provenance: true` を付けないと UI から編集不可 (provisioned) になる。既存ルールに合わせて付けている。

### UI

Alerting → Alert rules → **Import** (Grafana-managed rules へ) で YAML をアップロード。

## rules

| file | uid | 用途 |
|---|---|---|
| `lgtv-devmode.yaml` | `lgtv-devmode-failed` | 延長 Job の全 retry 失敗を即時通知 |
| | `lgtv-devmode-remaining-low` | dead-man。8 日 ok ログ無し or 残り 800h 未満 |

※ alloy-logs は `tail_from_end = true` (chart で変更不可) のため、ファイル発見前に書かれた行は Loki に届かない。数秒で終わる Job はログが丸ごと欠落するので、lgtv-devmode の Job は冒頭で `sleep 30` している (2026-11 に実際に欠落を確認)。
