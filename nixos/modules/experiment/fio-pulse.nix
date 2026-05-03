# Issue #43: K8s/etcd 風 burst-idle pattern を NVMe に流す systemd service。
# experiments/nvme-stress-w2.yaml の K8s Job 版と同等の負荷を OS 直接で実行。
# Talos+K8s 経由でなく素の Linux OS で動かすことで、OS 層 (Talos kernel /
# kubelet / containerd / cilium 等) が trigger かを切り分ける。
{ config, lib, pkgs, ... }:

let
  cfg = config.services.fio-pulse;
  testFile = "${cfg.dataDir}/testfile";
in
{
  options.services.fio-pulse = {
    enable = lib.mkEnableOption "fio K8s-pulse pattern (Issue #43 沈黙ハング再現実験)";

    dataDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/fio-pulse";
      description = "fio が test file を書き込むディレクトリ。NVMe 上であること。";
    };

    fileSize = lib.mkOption {
      type = lib.types.str;
      default = "4G";
      description = "test file サイズ。";
    };

    blockSize = lib.mkOption {
      type = lib.types.str;
      default = "4k";
      description = "I/O block size。etcd 等は 4KB、kubelet は様々。";
    };

    thinktime = lib.mkOption {
      type = lib.types.str;
      default = "2s";
      description = "burst 後の idle 時間。SSD 内部 GC が走る隙を作る。";
    };

    thinktimeBlocks = lib.mkOption {
      type = lib.types.int;
      default = 4;
      description = "thinktime 前の連続書き込みブロック数 (= burst サイズ)。";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.fio-pulse = {
      description = "fio K8s-pulse pattern stress (Issue #43)";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" ];

      preStart = ''
        ${pkgs.coreutils}/bin/mkdir -p ${cfg.dataDir}
      '';

      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.fio}/bin/fio "
          + "--name=k8s-pulse "
          + "--filename=${testFile} "
          + "--size=${cfg.fileSize} "
          + "--direct=1 "
          + "--sync=1 "
          + "--ioengine=psync "
          + "--bs=${cfg.blockSize} "
          + "--rw=randwrite "
          + "--thinktime=${cfg.thinktime} "
          + "--thinktime_blocks=${toString cfg.thinktimeBlocks} "
          + "--time_based "
          + "--runtime=8760h "  # 1 年、実質永久
          + "--eta=always "
          + "--eta-newline=60s "
          + "--output-format=normal";
        Restart = "always";
        RestartSec = "5s";
        Nice = 10;
        IOSchedulingClass = "best-effort";

        StandardOutput = "journal";
        StandardError = "journal";
        SyslogIdentifier = "fio-pulse";
      };
    };
  };
}
