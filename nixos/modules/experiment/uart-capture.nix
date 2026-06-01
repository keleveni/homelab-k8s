# Issue #43: Talos node の UART serial console を NAS 上で 24/7 timestamped capture する。
# 沈黙ハング (network ごと死亡し talosctl/dmesg が取れない) の瞬間を、kernel panic /
# soft-lockup / RCU stall / NIC link down / PCIe-NVMe reset / undervoltage / OOM 等の
# console 出力ごと取りこぼさず記録するのが目的。
#
# 方式: `cat <dev> | gawk{strftime + fflush()}`。
#   - tio 3.9 は stdin に tty が無いと "Non-interactive mode" で即 Disconnect するため
#     headless daemon に使えない (検証済 2026-06-01)。
#   - cat は serial を永久ブロック読み (device 健在なら EOF 来ず落ちない)。Pi 再起動しても
#     adapter は NAS 側給電なので device は維持され、boot ログまで連続 capture できる。
#   - gawk の fflush() で per-line 即時書き出し → hang 直前の行も失わない (検証済)。
{ config, lib, pkgs, ... }:

let
  cfg = config.services.uart-capture;

  mkScript = name: dev: pkgs.writeShellScript "uart-capture-${name}" ''
    set -u
    dev="${dev}"
    # serial line discipline: 115200 8N1 raw / ローカルエコー無し / modem control 無視 (clocal) /
    # HW flow off。clocal が無いと open が DCD (キャリア) 待ちで block する = 旧 `cat` freeze の原因。
    ${pkgs.coreutils}/bin/stty -F "$dev" ${toString cfg.baud} raw -echo clocal -crtscts
    # 各行に JST タイムスタンプ付与、末尾 CR 除去、fflush() で即時フラッシュ。
    ${pkgs.coreutils}/bin/cat "$dev" \
      | ${pkgs.gawk}/bin/gawk '{ sub(/\r$/, ""); print strftime("%Y-%m-%dT%H:%M:%S%z") " " $0; fflush() }'
  '';
in
{
  options.services.uart-capture = {
    enable = lib.mkEnableOption "Talos UART serial console 24/7 capture (Issue #43 沈黙ハング観測)";

    logDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/log/uart";
      description = "capture ログ出力先ディレクトリ。<name>.log が作られる。";
    };

    baud = lib.mkOption {
      type = lib.types.int;
      default = 115200;
      description = "serial baud rate。Talos image factory は ttyAMA10,115200。";
    };

    lines = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = lib.literalExpression ''
        { w1 = "/dev/serial/by-id/usb-Silicon_Labs_CP2104_USB_to_UART_Bridge_Controller_029QEVEH-if00-port0"; }
      '';
      description = ''
        capture 対象。attr 名がログファイル名 (<name>.log) になり、値は安定 by-id device パス。
        ttyUSB 番号は再起動で入れ替わるため必ず /dev/serial/by-id/... を使う (取り違え防止)。
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [ "d ${cfg.logDir} 0755 root root -" ];

    systemd.services = lib.mapAttrs' (name: dev:
      lib.nameValuePair "uart-capture-${name}" {
        description = "UART capture ${name} (${dev})";
        wantedBy = [ "multi-user.target" ];
        after = [ "local-fs.target" ];
        # device がまだ生えてなくても落ちずに Restart で待ち続ける
        startLimitIntervalSec = 0;
        serviceConfig = {
          Type = "simple";
          Environment = "TZ=Asia/Tokyo";
          ExecStart = "${mkScript name dev}";
          StandardOutput = "append:${cfg.logDir}/${name}.log";
          StandardError = "journal";
          Restart = "always";
          RestartSec = "3s";
        };
      }) cfg.lines;

    # 24/7 capture が太らないよう日次ローテート。append fd を握ったままだと
    # copytruncate は sparse hole を作るので、postrotate で service 再起動 → 新ファイルを開き直す。
    services.logrotate.settings."uart-capture" = {
      files = "${cfg.logDir}/*.log";
      frequency = "daily";
      rotate = 14;
      compress = true;
      delaycompress = true;
      missingok = true;
      notifempty = true;
      sharedscripts = true;
      postrotate = "${pkgs.systemd}/bin/systemctl restart 'uart-capture-*.service'";
    };
  };
}
