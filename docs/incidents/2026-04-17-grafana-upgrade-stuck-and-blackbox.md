# Incident: kube-prometheus-stack upgrade が 17 日間失敗し続けていた & Blackbox Exporter 導入

- **発覚日時**: 2026-04-17
- **検知**: Blackbox Exporter の community dashboard (gnetId 7587) を追加しようとしたら Grafana に反映されないことから、`HelmRelease` の upgrade が長期間失敗し続けていたと判明
- **影響範囲**: 17 日間 Grafana Deployment が古い spec（`emptyDir` 永続化なし）で動き続けていた。values 変更が一切反映されていなかった
- **復旧完了**: 2026-04-17 19:38 UTC 頃

## 症状

1. `kubectl get hr -n monitoring monitoring` が `False` でエラー:
   ```
   Helm upgrade failed for release monitoring/monitoring with chart kube-prometheus-stack@83.5.0:
     Deployment.apps "monitoring-grafana" is invalid:
     [spec.template.spec.volumes[1].persistentVolumeClaim: Forbidden: may not specify more than 1 volume type,
      spec.template.spec.containers[2].volumeMounts[1].name: Not found: "storage",
      spec.template.spec.initContainers[0].volumeMounts[0].name: Not found: "storage"]
     && admission webhook "validate.nginx.ingress.kubernetes.io" denied the request:
     nginx.ingress.kubernetes.io/configuration-snippet annotation cannot be used.
     Snippet directives are disabled by the Ingress administrator
   ```
2. Grafana に新しい dashboard / Grafana values 変更が反映されない
3. 調査中に control-plane ノード (192.168.1.100) の apiserver が応答停止（手動再起動で復旧）

## 原因

### 1. Three-way merge で古い `emptyDir` volume が剥がれず、PVC 追加で衝突

`da37f34` (Disable Grafana persistence temporarily) で `persistence.enabled=false` にしたときに、Live Deployment の `volumes[1]` は以下の状態になった:

```yaml
- name: storage
  emptyDir: {}
```

その後 `8f18a20` (Enable Grafana PVC persistence) で再び `persistence.enabled=true` に戻したが、Helm の kubectl apply (three-way merge patch) は**古い `emptyDir: {}` を剥がさずに新しい `persistentVolumeClaim` を追加**してしまい、結果として 1 volume に 2 つの volume type が入って admission で拒否されていた:

```yaml
- name: storage
  emptyDir: {}                    # 剥がれない古いキー
  persistentVolumeClaim:          # 新しく追加
    claimName: monitoring-grafana
```

この状態で `monitoring` HelmRelease は `8f18a20` 以降、17 日間失敗し続けていた。**既存 Pod は運良く動き続けていたため表面化が遅れた**。

### 2. ingress-nginx が `configuration-snippet` annotation を禁止していた

`f8a440c` (force HTTPS proto headers behind Cloudflare proxy) で以下を追加:

```yaml
annotations:
  nginx.ingress.kubernetes.io/configuration-snippet: |
    proxy_set_header X-Forwarded-Proto "https";
```

ところが直近の ingress-nginx のデフォルトでは snippet 系 annotation がセキュリティ上の理由で無効化されており、admission webhook で拒否されていた。Cloudflare が既に `X-Forwarded-Proto: https` を付与するためそもそも冗長な設定だった。

### 3. Grafana Deployment の volume 以外の問題（派生）

さらに community dashboard を `grafana.dashboards.default.blackbox-exporter.gnetId: 7587` で自動 import しようとしたところ、`persistence.enabled=true` + `downloadDashboards` initContainer の組み合わせで chart が無効な volume mount を生成して失敗した。

### 4. Flux HelmRelease の `upgrade.force` は使えない

「stale emptyDir を剥がすために helm `--force` (PUT replace) を使えばよい」と考えて以下を追加したが:

```yaml
spec:
  upgrade:
    force: true
```

Flux helm-controller は内部で server-side apply (force conflicts) を使うため、helm `--force` (client-side force replace) と両立せず以下のエラーに:

```
invalid operation: cannot use force conflicts and force replace together
```

## 復旧手順

### 1. 原因切り分け: ローカル render と Live Deployment の差分確認

```bash
# 現 HelmRelease の values を取り出す
kubectl -n monitoring get hr monitoring -o jsonpath='{.spec.values}' | \
  python3 -m json.tool > /tmp/values.json

# ローカルで Grafana Deployment だけ render
helm template monitoring \
  --repo https://prometheus-community.github.io/helm-charts \
  kube-prometheus-stack --version 83.5.0 \
  -f /tmp/values.yaml \
  --show-only charts/grafana/templates/deployment.yaml
# → volumes[1] = storage (PVC のみ、正常)

# Live Deployment を確認
kubectl -n monitoring get deploy monitoring-grafana -o yaml | yq '.spec.template.spec.volumes'
# → volumes[1] = storage (emptyDir) ← 差分!
```

### 2. ingress snippet 削除 + dashboard 方式を ConfigMap に変更

- `clusters/homelab/monitoring/helmrelease.yaml` から `nginx.ingress.kubernetes.io/configuration-snippet` annotation を削除
- 同じく `grafana.dashboards.default.blackbox-exporter` (gnetId 方式) を削除
- `clusters/homelab/monitoring/blackbox-exporter-dashboard.json` に dashboard 7587 JSON を保存
- `clusters/homelab/monitoring/kustomization.yaml` の `configMapGenerator` で `grafana_dashboard: "1"` ラベル付き ConfigMap を生成

### 3. Live Deployment を手動削除 → Helm に再作成させる

```bash
# emptyDir だったのでデータロスなし
kubectl -n monitoring delete deployment monitoring-grafana

# reconcile
flux reconcile source git flux-system
flux reconcile kustomization flux-system
flux reconcile hr -n monitoring monitoring

# 確認
kubectl -n monitoring get hr monitoring
# → True, Helm upgrade succeeded for release monitoring/monitoring.v24

kubectl -n monitoring get deploy monitoring-grafana -o yaml | yq '.spec.template.spec.volumes[1]'
# → name: storage, persistentVolumeClaim: {claimName: monitoring-grafana} ← 期待通り
```

## 副次成果

- **Blackbox Exporter 導入完了**: `prometheus-blackbox-exporter` HelmRelease + `Probe` CR (external: grafana/vault/1.1.1.1, internal: ingress-nginx healthz)
- **Community dashboard 7587 ロード成功**: ConfigMap 方式で `grafana-sc-dashboard` sidecar が `/tmp/dashboards/blackbox-exporter.json` を書き出し、`reload` API 200 OK
- **Grafana PVC 永続化**: 17 日越しに有効化成功。ダッシュボード/プラグイン/設定が pod 再起動をまたいで保持される

## 教訓

1. **Helm upgrade の失敗は気付きにくい** — Deployment が壊れず動き続けるタイプの失敗は GitOps でも表面化しない。`kubectl get hr -A` を定期確認する運用が要る
2. **volume 型変更（emptyDir ↔ PVC）は three-way merge が通らない** — `persistence.enabled` を toggle する変更は、values を変えるだけでなく **Deployment を手動削除**して Helm に再作成させる必要がある
3. **Flux v2 HelmRelease で `upgrade.force: true` は使えない** — helm-controller の内部 SSA と衝突する（`cannot use force conflicts and force replace together`）。同様の問題には削除 + reconcile で対処
4. **grafana.com の community dashboard 自動 import (`gnetId`) は `persistence.enabled` と相性が悪い** — Grafana chart が volume を壊す。**JSON を直接 ConfigMap に入れる**方が堅牢（記憶されない/勝手に download されないため GitOps 的にも純粋）
5. **ingress-nginx の `configuration-snippet` は新しめのバージョンでデフォルト無効** — Cloudflare 経由なら snippet なしで運用できる。代替で必要なら `proxy-set-headers` annotation + ConfigMap を使う
6. **ローカル `helm template` vs Live Deployment の diff を取る** — Helm upgrade エラー時に最速で原因切り分けできる
