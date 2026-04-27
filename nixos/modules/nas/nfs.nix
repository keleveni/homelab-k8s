{ ... }:

let
  k8sNodes = [
    "192.168.1.100"
    "192.168.1.101"
    "192.168.1.102"
  ];
  exportOptions = "rw,sync,no_subtree_check,no_root_squash";
  exportPaths = [
    "/srv/nas/immich"  # Immich の写真本体を直接マウント (flat path で Samba からも触れる)
    "/srv/nas/k8s"     # nfs-subdir-external-provisioner の root、汎用 RWX PVC 用
  ];
  exports = builtins.concatLists (
    map (path: map (node: "${path} ${node}(${exportOptions})") k8sNodes) exportPaths
  );
in
{
  services.nfs.server = {
    enable = true;
    exports = builtins.concatStringsSep "\n" exports + "\n";
  };

  networking.firewall.allowedTCPPorts = [ 2049 ];
}
