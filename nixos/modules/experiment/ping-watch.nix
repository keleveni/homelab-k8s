# Issue #43: ノード死活を 5 秒間隔 ICMP で記録する常駐監視。
# 旧来は Mac の tmux + caffeinate で回していたが 2 度 session が死んで死亡時刻を
# 取り逃した (2026-05-17, 2026-05-23) ため、NAS 上の systemd service に恒久化。
# 再起動で自動復帰し GitOps 管理下に入る。
#
# 出力 CSV: <ISO8601 JST>,<node>,<ip>,<rtt_ms|DOWN>  (旧 ping-watch.sh と同形式)
{ config, lib, pkgs, ... }:

let
  cfg = config.services.ping-watch;

  probes = lib.concatStringsSep "\n" (lib.mapAttrsToList (name: ip: ''
    out=$(${pkgs.iputils}/bin/ping -c1 -W1 -n ${ip} 2>/dev/null || true)
    rtt=$(printf '%s' "$out" | ${pkgs.gnused}/bin/sed -n 's/.*time=\([0-9.]*\) ms.*/\1/p')
    [ -z "$rtt" ] && rtt=DOWN
    printf '%s,%s,%s,%s\n' "$(${pkgs.coreutils}/bin/date +%Y-%m-%dT%H:%M:%S%z)" "${name}" "${ip}" "$rtt"
  '') cfg.targets);

  script = pkgs.writeShellScript "ping-watch" ''
    set -u
    while true; do
    ${probes}
      ${pkgs.coreutils}/bin/sleep ${toString cfg.interval}
    done
  '';
in
{
  options.services.ping-watch = {
    enable = lib.mkEnableOption "5 秒間隔 ICMP 死活監視 (Issue #43 沈黙ハング死亡時刻捕捉)";

    targets = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = lib.literalExpression ''{ cp = "192.168.1.100"; w1 = "192.168.1.101"; }'';
      description = "監視対象 name -> IP。CSV の node 列に name が入る。";
    };

    interval = lib.mkOption {
      type = lib.types.int;
      default = 5;
      description = "1 周あたりの sleep 秒数。";
    };

    logFile = lib.mkOption {
      type = lib.types.path;
      default = "/var/log/ping-watch/ping-watch.log";
      description = "CSV ログ出力先。";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [ "d ${builtins.dirOf cfg.logFile} 0755 root root -" ];

    systemd.services.ping-watch = {
      description = "ICMP liveness watch (Issue #43)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "simple";
        Environment = "TZ=Asia/Tokyo";
        ExecStart = "${script}";
        StandardOutput = "append:${cfg.logFile}";
        StandardError = "journal";
        Restart = "always";
        RestartSec = "3s";
      };
    };

    services.logrotate.settings."ping-watch" = {
      files = cfg.logFile;
      frequency = "daily";
      rotate = 30;
      compress = true;
      delaycompress = true;
      missingok = true;
      notifempty = true;
      sharedscripts = true;
      postrotate = "${pkgs.systemd}/bin/systemctl restart ping-watch.service";
    };
  };
}
