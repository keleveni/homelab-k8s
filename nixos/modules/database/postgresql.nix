{ lib, pkgs, ... }:

{
  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_16;
    dataDir = "/srv/nas/postgresql/16";
    enableTCPIP = true;
    extensions = ps: [
      ps.pgvector
    ];
    ensureDatabases = [
      "immich"
    ];
    ensureUsers = [
      {
        name = "immich";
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
    '';
  };

  systemd.services.postgresql = {
    after = [ "srv-nas.mount" ];
    requires = [ "srv-nas.mount" ];
    postStart = lib.mkAfter ''
      if ! ${pkgs.postgresql_16}/bin/psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'immich';" | grep -q 1; then
        ${pkgs.postgresql_16}/bin/createdb immich
      fi
      # Immich 必須拡張。cube/earthdistance は superuser 必要なので
      # postgres role で事前 create しておけば、Immich migration の
      # CREATE EXTENSION IF NOT EXISTS は no-op で通る。
      ${pkgs.postgresql_16}/bin/psql -d immich -c 'CREATE EXTENSION IF NOT EXISTS vector;'
      ${pkgs.postgresql_16}/bin/psql -d immich -c 'CREATE EXTENSION IF NOT EXISTS cube;'
      ${pkgs.postgresql_16}/bin/psql -d immich -c 'CREATE EXTENSION IF NOT EXISTS earthdistance;'
    '';
  };

  networking.firewall.allowedTCPPorts = [ 5432 ];
}
