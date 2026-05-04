# NixOS K8s worker module.
#
# Talos cp (192.168.1.100) の K8s cluster (homelab-k8s, v1.35.x) に
# NixOS node を join する。kubelet client cert は TLS bootstrap で取得。
#
# 前提:
#   - Cilium が CNI、kubeProxyReplacement=true で動作中
#   - kubeprism.nix が 127.0.0.1:7445 → cp:6443 を proxy
#   - ./ca.crt に cp の CA cert (PEM) が plaintext で置かれている
#   - 初回 boot 前に bootstrap token が手動 scp で配置される:
#       /var/lib/kubelet/bootstrap-token  (内容は token 文字列のみ、改行可)
#
# 初回 join の流れ:
#   1. kubelet が bootstrap-kubeconfig (token 入り) で cp に接続
#   2. CSR を投げる → cp の csrapprover が承認 → 自前 client cert 取得
#   3. kubelet.kubeconfig が生成され、以降 token 不要
#   4. cp scheduler が cilium-agent DS を w2 に schedule
#   5. cilium-agent が /opt/cni/bin と /etc/cni/net.d を populate
#   6. kubelet が CNI ready を検知して Node を Ready に遷移
{ config, lib, pkgs, ... }:

let
  apiServer = "https://192.168.1.100:6443";
  caCertSrc = ./ca.crt;
  caCertPath = "/etc/kubernetes/pki/ca.crt";
  bootstrapTokenFile = "/var/lib/kubelet/bootstrap-token";
  bootstrapKubeconfig = "/var/lib/kubelet/bootstrap-kubeconfig";
  kubeconfig = "/var/lib/kubelet/kubeconfig";

  kubeletConfig = pkgs.writeText "kubelet-config.yaml" ''
    apiVersion: kubelet.config.k8s.io/v1beta1
    kind: KubeletConfiguration
    cgroupDriver: systemd
    clusterDomain: cluster.local
    clusterDNS:
      - 10.96.0.10
    runtimeRequestTimeout: 5m
    rotateCertificates: true
    authentication:
      anonymous:
        enabled: false
      webhook:
        enabled: true
      x509:
        clientCAFile: ${caCertPath}
    authorization:
      mode: Webhook
    failSwapOn: true
    featureGates: {}
  '';
in
{
  imports = [ ./kubeprism.nix ];

  # === Container runtime: containerd (systemd cgroup, overlayfs snapshotter) ===
  # - snapshotter: nixos-raspberrypi が default で zfs を埋めてくるので overlayfs に上書き
  #   (RPi5 NVMe は ext4)
  # - cni.bin_dir: NixOS default は nix store の cni-plugins/bin だが、
  #   cilium-agent は /opt/cni/bin に cilium-cni を install するため containerd
  #   からは見えない。/opt/cni/bin に向け直す。
  virtualisation.containerd = {
    enable = true;
    settings = {
      plugins."io.containerd.grpc.v1.cri" = {
        cni.bin_dir = lib.mkForce "/opt/cni/bin";
        containerd = {
          snapshotter = lib.mkForce "overlayfs";
          runtimes.runc.options.SystemdCgroup = true;
        };
      };
    };
  };

  # === Filesystem prerequisites ===
  # /opt/cni/bin: cilium-agent が CNI binary を install する hostPath
  # /etc/cni/net.d: cilium-agent が CNI conf を書き込む hostPath
  # /var/lib/kubelet: kubelet の state directory
  systemd.tmpfiles.rules = [
    "d /opt/cni/bin    0755 root root - -"
    "d /etc/cni/net.d  0755 root root - -"
    "d /var/lib/kubelet      0700 root root - -"
    "d /var/lib/kubelet/pki  0700 root root - -"
  ];

  # === CA cert (public、commit OK) ===
  environment.etc."kubernetes/pki/ca.crt".source = caCertSrc;

  # === Kernel prerequisites ===
  boot.kernelModules = [ "br_netfilter" "overlay" ];
  boot.kernel.sysctl = {
    "net.bridge.bridge-nf-call-iptables" = lib.mkDefault 1;
    "net.bridge.bridge-nf-call-ip6tables" = lib.mkDefault 1;
    "net.ipv4.ip_forward" = lib.mkDefault 1;
  };

  # cilium / kubelet が iptables を直接触るため firewall は無効化
  # (192.168.1/24 home network 前提)
  networking.firewall.enable = false;

  # swap 無効化 (failSwapOn=true との整合)
  swapDevices = lib.mkForce [ ];
  zramSwap.enable = lib.mkDefault false;

  # === bootstrap-kubeconfig 生成 (kubelet 起動前に一度だけ) ===
  systemd.services.kubelet-bootstrap-kubeconfig = {
    description = "Build kubelet bootstrap kubeconfig from token + CA";
    requiredBy = [ "kubelet.service" ];
    before = [ "kubelet.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = with pkgs; [ coreutils ];
    script = ''
      set -euo pipefail

      # 既に kubelet が自前 kubeconfig を持っているなら何もしない (re-bootstrap しない)
      if [ -f ${kubeconfig} ]; then
        echo "kubelet already bootstrapped (${kubeconfig} exists), skipping"
        exit 0
      fi

      if [ ! -s ${bootstrapTokenFile} ]; then
        echo "ERROR: ${bootstrapTokenFile} missing or empty." >&2
        echo "Run on cp: kubectl -n kube-system apply -f bootstrap-token.yaml" >&2
        echo "Then scp the token string to ${bootstrapTokenFile} on this host." >&2
        exit 1
      fi

      TOKEN=$(tr -d '[:space:]' < ${bootstrapTokenFile})

      umask 077
      cat > ${bootstrapKubeconfig} <<EOF
      apiVersion: v1
      kind: Config
      clusters:
        - name: homelab-k8s
          cluster:
            server: ${apiServer}
            certificate-authority: ${caCertPath}
      users:
        - name: kubelet-bootstrap
          user:
            token: $TOKEN
      contexts:
        - name: bootstrap
          context:
            cluster: homelab-k8s
            user: kubelet-bootstrap
      current-context: bootstrap
      EOF
    '';
  };

  # === kubelet ===
  systemd.services.kubelet = {
    description = "kubelet: K8s node agent";
    after = [ "containerd.service" "haproxy.service" "network-online.target" ];
    wants = [ "containerd.service" "haproxy.service" "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    path = with pkgs; [ kubernetes iptables conntrack-tools socat ethtool iproute2 util-linux ];
    serviceConfig = {
      ExecStart = ''
        ${pkgs.kubernetes}/bin/kubelet \
          --kubeconfig=${kubeconfig} \
          --bootstrap-kubeconfig=${bootstrapKubeconfig} \
          --cert-dir=/var/lib/kubelet/pki \
          --container-runtime-endpoint=unix:///run/containerd/containerd.sock \
          --root-dir=/var/lib/kubelet \
          --config=${kubeletConfig} \
          --v=2
      '';
      Restart = "always";
      RestartSec = "5s";
      KillMode = "process";
      OOMScoreAdjust = -999;
    };
  };

  # 手元で kubectl 使いたい場合用
  environment.systemPackages = with pkgs; [ kubernetes ];
}
