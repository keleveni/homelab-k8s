{ ... }:

{
  # 専用データディスク (nas-data) は未投入のため、/srv/nas はシステムディスク (sda) 上の
  # ディレクトリとして運用する (実体は directories.nix が systemd.tmpfiles で作成)。
  # vaultwarden DB は小さく sda の空き (190G+) で十分。冗長性は無いので backup (Issue #57) 必須。
  #
  # 将来 nas-data 専用ディスクを追加するときは以下を戻す:
  #   fileSystems."/srv/nas" = {
  #     device = "/dev/disk/by-label/nas-data";
  #     fsType = "ext4";
  #     options = [ "nofail" "x-systemd.device-timeout=10s" ];
  #   };
}
