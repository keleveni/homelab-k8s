{ ... }:

{
  services.samba = {
    enable = true;
    openFirewall = true;
    settings = {
      global = {
        "workgroup" = "WORKGROUP";
        "server string" = "nixos-nas";
        "security" = "user";
        "map to guest" = "Bad User";
      };

      share = {
        path = "/srv/nas/share";
        browseable = "yes";
        "read only" = "no";
        "valid users" = "keleveni";
        "create mask" = "0664";
        "directory mask" = "0775";
      };
    };
  };

  services.samba-wsdd = {
    enable = true;
    openFirewall = true;
  };
}
