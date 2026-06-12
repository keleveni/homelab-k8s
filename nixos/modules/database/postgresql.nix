{ lib, pkgs, ... }:

{
  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_18;
    # dataDir はデフォルト /var/lib/postgresql/18 を使う (専用ディスク廃止・sda 単体)。
    # PG18 は Neon (18.4) と同 major で dump/restore がクリーン。
    # default だと systemd StateDirectory が postgres 所有で安全に作成し、/srv/nas 配下の
    # keleveni→postgres unsafe path transition (tmpfiles 作成拒否 → 226/NAMESPACE) を回避する。
    # バックアップは pg_dump (論理・場所非依存、Issue #57)。
    enableTCPIP = true;
    extensions = ps: [
      ps.pgvector
    ];
    ensureDatabases = [
      "immich"
      "vaultwarden"
    ];
    ensureUsers = [
      {
        name = "immich";
        ensureDBOwnership = true;
      }
      # vaultwarden を Neon から移行 (Neon Free のコンピュート枠を always-on 接続で
      # 使い切ったため、課金のないローカル PG へ)。password は宣言的に設定しない
      # (nix に平文を置かない方針) → 初回のみ手動 `ALTER ROLE vaultwarden PASSWORD '...'`
      # を実行し、その値は vaultwarden 側の SOPS secret (vaultwarden-db-url) に保持する。
      {
        name = "vaultwarden";
        ensureDBOwnership = true;
      }
    ];
    settings = {
      listen_addresses = lib.mkForce "127.0.0.1,192.168.1.103";
      password_encryption = "scram-sha-256";
    };
    authentication = lib.mkOverride 10 ''
      local all all peer
      host all all 127.0.0.1/32 scram-sha-256
      host immich immich 192.168.1.100/32 scram-sha-256
      host immich immich 192.168.1.101/32 scram-sha-256
      host immich immich 192.168.1.102/32 scram-sha-256
      host vaultwarden vaultwarden 192.168.1.100/32 scram-sha-256
      host vaultwarden vaultwarden 192.168.1.101/32 scram-sha-256
      host vaultwarden vaultwarden 192.168.1.102/32 scram-sha-256
    '';
  };

  systemd.services.postgresql = {
    # 専用ディスク廃止 (sda 単体運用) により srv-nas.mount は存在しない。
    # /srv/nas/postgresql/16 は directories.nix の tmpfiles が boot 早期に作るので依存不要。
    postStart = lib.mkAfter ''
      if ! ${pkgs.postgresql_18}/bin/psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'immich';" | grep -q 1; then
        ${pkgs.postgresql_18}/bin/createdb immich
      fi
      # Immich 必須拡張。cube/earthdistance は superuser 必要なので
      # postgres role で事前 create しておけば、Immich migration の
      # CREATE EXTENSION IF NOT EXISTS は no-op で通る。
      ${pkgs.postgresql_18}/bin/psql -d immich -c 'CREATE EXTENSION IF NOT EXISTS vector;'
      ${pkgs.postgresql_18}/bin/psql -d immich -c 'CREATE EXTENSION IF NOT EXISTS cube;'
      ${pkgs.postgresql_18}/bin/psql -d immich -c 'CREATE EXTENSION IF NOT EXISTS earthdistance;'
    '';
  };

  networking.firewall.allowedTCPPorts = [ 5432 ];
}
