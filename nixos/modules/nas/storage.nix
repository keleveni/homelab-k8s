{ ... }:

{
  fileSystems."/srv/nas" = {
    device = "/dev/disk/by-label/nas-data";
    fsType = "ext4";
    options = [
      "nofail"
      "x-systemd.device-timeout=10s"
    ];
  };
}
