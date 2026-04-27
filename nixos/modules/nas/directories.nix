{ ... }:

{
  systemd.tmpfiles.rules = [
    "d /srv/nas 0775 keleveni users - -"
    "d /srv/nas/share 0775 keleveni users - -"
    "d /srv/nas/immich 0775 keleveni users - -"
    "d /srv/nas/backups 0775 keleveni users - -"
    "d /srv/nas/postgresql 0700 postgres postgres - -"
    "d /srv/nas/postgresql/16 0700 postgres postgres - -"
  ];
}
