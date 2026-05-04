# Talos の KubePrism を NixOS 上で再現する。
#
# Cilium HelmRelease (clusters/homelab/cilium/helmrelease.yaml) は
#   kubeProxyReplacement: true
#   k8sServiceHost: 127.0.0.1
#   k8sServicePort: 7445
# を要求している。Talos node は localhost:7445 で kube-apiserver への
# LB (KubePrism) を提供しているが、NixOS node には無いので haproxy で
# 同等の TCP proxy を立てる。これにより w2 上の cilium-agent が他の
# node と同じ前提で起動できる。
{ ... }:

{
  services.haproxy = {
    enable = true;
    config = ''
      global
        log stdout local0 info
        maxconn 1024

      defaults
        mode tcp
        log global
        timeout connect 5s
        timeout client 1h
        timeout server 1h

      frontend kubeprism
        bind 127.0.0.1:7445
        default_backend kube-apiserver

      backend kube-apiserver
        option tcp-check
        server cp 192.168.1.100:6443 check inter 5s
    '';
  };
}
