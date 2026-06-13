# Issue #57: vaultwarden DB を restic で Cloudflare R2 へ暗号化バックアップする。
#
# 秘密情報 (R2 アクセスキー / restic パスワード / リポジトリ URL) は nix に置かず、
# NAS 上の /var/lib/restic-backup/env に手動配置し EnvironmentFile で読む
# (deploy key / vaultwarden パスワードと同じ「秘密は手動配置」方式)。
#
# /var/lib/restic-backup/env (root:root 0400, git 管理しない):
#   AWS_ACCESS_KEY_ID=<R2 Access Key ID>
#   AWS_SECRET_ACCESS_KEY=<R2 Secret Access Key>
#   RESTIC_PASSWORD=<restic リポジトリパスワード ※紛失=復元不能>
#   RESTIC_REPOSITORY=s3:https://<accountid>.r2.cloudflarestorage.com/<bucket>
{ config, pkgs, ... }:

{
  systemd.tmpfiles.rules = [
    "d /var/lib/restic-backup 0700 root root - -"
  ];

  systemd.services.restic-vaultwarden-backup = {
    description = "Backup vaultwarden DB to Cloudflare R2 via restic";
    after = [ "network-online.target" "postgresql.service" ];
    wants = [ "network-online.target" ];
    requires = [ "postgresql.service" ];
    path = with pkgs; [ restic postgresql_18 coreutils util-linux ];
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = "/var/lib/restic-backup/env";
      # R2 は region 概念が無いので "auto" を渡す (S3 SDK が region 必須)
      Environment = [
        "RESTIC_CACHE_DIR=/var/cache/restic"
        "AWS_DEFAULT_REGION=auto"
      ];
      CacheDirectory = "restic";
    };
    script = ''
      set -euo pipefail

      # リポジトリ未初期化なら init (既存なら snapshots が成功するのでスキップ)
      if ! restic snapshots >/dev/null 2>&1; then
        echo "[restic] repository not found, initializing"
        restic init
      fi

      # vaultwarden DB を pg_dump (postgres peer auth) → restic に stdin 投入。
      # root から runuser で postgres に降りて local socket peer 認証。
      runuser -u postgres -- pg_dump vaultwarden \
        | restic backup --stdin --stdin-filename vaultwarden.sql --tag vaultwarden

      # 世代保持 + 不要スナップショット削除
      restic forget --tag vaultwarden \
        --keep-daily 7 --keep-weekly 4 --keep-monthly 6 \
        --prune
    '';
  };

  systemd.timers.restic-vaultwarden-backup = {
    description = "Daily vaultwarden restic backup to R2";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "30min";
    };
  };
}
