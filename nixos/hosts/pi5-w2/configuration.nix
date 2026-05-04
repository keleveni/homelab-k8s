# Issue #43 関連: w2 を Talos から NixOS に切替えて K8s worker として join。
# w1 (NixOS+fio) と並走させ、Talos kernel と K8s workload trigger を分離する
# 実験 setup の片翼。
#
# 期待される観測:
#   - w1 (NixOS+fio) も w2 (NixOS+K8s workload) も死なない → Talos kernel 黒
#   - w2 だけ死ぬ → K8s workload (cgroup/kubelet/containerd) が trigger
#   - 両方死ぬ → HW 起因 (PSU/PCIe/RPi5 fw)
{ config, lib, pkgs, ... }:

{
  imports = [
    # hardware-configuration.nix は SD image build では不要
    ../../modules/common/ssh.nix
    ../../modules/cd/auto-rebuild.nix
    ../../modules/k8s/worker.nix
  ];

  # === Networking ===
  # AXE5400 router で MAC ベース DHCP 予約 (192.168.1.102)
  networking.hostName = "pi5-w2";
  networking.useDHCP = lib.mkDefault true;
  # IPv6 経路が flaky で nix-daemon の DNS resolve が timeout するため無効化
  networking.enableIPv6 = false;
  networking.nameservers = [ "1.1.1.1" "8.8.8.8" ];

  # === Kernel netconsole (NAS 192.168.1.103:6666 へ printk 送信) ===
  # NAS MAC: f0:79:59:68:3e:e9
  boot.kernelModules = [ "netconsole" ];
  boot.extraModprobeConfig = ''
    options netconsole netconsole=6666@192.168.1.102/end0,6666@192.168.1.103/f0:79:59:68:3e:e9
  '';

  # === Issue #22 / #37 対策 (Talos と同等) ===
  boot.kernelParams = [
    "pcie_aspm=off"
    "nvme_core.default_ps_max_latency_us=0"
  ];

  # === User ===
  users.users.keleveni = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    initialPassword = "homelab";
  };
  users.users.root.initialPassword = "homelab";

  # === NTP ===
  services.timesyncd.enable = true;

  # === debug 用 tools ===
  environment.systemPackages = with pkgs; [
    curl
    fio
    git
    nvme-cli
    pciutils
    raspberrypi-utils
    rpi-eeprom
    smartmontools
    tcpdump
    vim
  ];

  system.stateVersion = "25.11";
}
