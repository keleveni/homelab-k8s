{ ... }:

let
  k8sNodes = [
    "192.168.1.100"
    "192.168.1.101"
    "192.168.1.102"
  ];
  immichExportOptions = "rw,sync,no_subtree_check,no_root_squash";
  immichExports = map (node: "/srv/nas/immich ${node}(${immichExportOptions})") k8sNodes;
in
{
  services.nfs.server = {
    enable = true;
    exports = builtins.concatStringsSep "\n" immichExports + "\n";
  };

  networking.firewall.allowedTCPPorts = [ 2049 ];
}
