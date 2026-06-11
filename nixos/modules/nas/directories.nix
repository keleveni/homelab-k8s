{ ... }:

{
  systemd.tmpfiles.rules = [
    "d /srv/nas 0775 keleveni users - -"
    "d /srv/nas/immich 0775 keleveni users - -"
    "d /srv/nas/k8s 0755 root root - -"
    "d /srv/nas/backups 0775 keleveni users - -"
    # postgresql データは NixOS 標準の /var/lib/postgresql (StateDirectory) に置く。
    # /srv/nas 配下 (keleveni 所有) に postgres 所有の subdir を作ると、systemd が
    # "unsafe path transition keleveni→postgres" として作成を拒否するため。
  ];
}
