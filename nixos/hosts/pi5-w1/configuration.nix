# Issue #43 / #51: w1 を NixOS に切替え、fio K8s-pulse + K8s worker join の
# 両方を同時に走らせる。Talos+K8s (cp / w2) と並走させ、死亡頻度を比較する。
#
# 期待:
# - w1 (NixOS+fio+K8s) が死なず、Talos 側だけ死ぬ → Talos kernel が trigger
# - w1 も死ぬ → HW 起因 (PSU / PCIe / RPi5 fw)
# - fio だけ問題なくて kubelet/cilium 起動後に死ぬ → K8s workload が trigger
{ config, lib, pkgs, ... }:

{
  imports = [
    # hardware-configuration.nix は SD image build では不要 (raspberry-pi-5.base
    # が boot/firmware/dtb を提供する)。実機 install 後は ./hardware-configuration.nix
    # を別途 import する想定。
    ../../modules/common/ssh.nix
    ../../modules/cd/auto-rebuild.nix    # GitOps puller (5min 間隔で main を switch)
    ../../modules/experiment/fio-pulse.nix
    ../../modules/k8s/worker.nix
  ];

  # auto-rebuild が github fetch するため deploy key 経由で nix が trusted access
  # できるよう wheel を信頼。NAS と同じ運用。
  nix.settings.trusted-users = [ "root" "@wheel" ];

  # === Boot ===
  # raspberry-pi-5.base が bootloader 設定を行うため、generic-extlinux-compatible は
  # 不要。boot.loader 系は flake の nixos-raspberrypi モジュールが管理。

  # === Networking ===
  # IP は AXE5400 router で MAC ベースの DHCP 予約済 (192.168.1.101)
  networking.hostName = "pi5-w1";
  networking.useDHCP = lib.mkDefault true;
  # IPv6 経路が flaky で nix-daemon の DNS resolve が timeout するため無効化
  networking.enableIPv6 = false;
  # router DNS の AAAA 問い合わせが固まるので public DNS 固定
  networking.nameservers = [ "1.1.1.1" "8.8.8.8" ];

  # === Kernel netconsole (NAS の netconsole-receiver に kernel printk 送信) ===
  # Talos では fs_initcall 早すぎて end0 未 probe で失敗したが、
  # NixOS では module を post-boot で modprobe するため end0 ready 後に init される。
  # NAS MAC: f0:79:59:68:3e:e9 (192.168.1.103:6666)
  boot.kernelModules = [ "netconsole" ];
  boot.extraModprobeConfig = ''
    options netconsole netconsole=6666@192.168.1.101/end0,6666@192.168.1.103/f0:79:59:68:3e:e9
  '';

  # === Issue #22 / #37 対策 (Talos 側で入れていたものと同等) ===
  # cgroup_memory=1 は RPi firmware が `cgroup_disable=memory` を自動追加するのを
  # 抑止するためのフラグ (k8s の memory cgroup 必須)。cgroup_enable=memory は
  # 念のための明示。
  boot.kernelParams = [
    "pcie_aspm=off"
    "nvme_core.default_ps_max_latency_us=0"
    "cgroup_memory=1"
    "cgroup_enable=memory"
  ];

  # === User ===
  users.users.keleveni = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    # 初回 boot 用、SSH 接続後に passwd で変更すること。
    # 本番化する際は openssh.authorizedKeys.keys に鍵を追加。
    initialPassword = "homelab";
  };
  users.users.root.initialPassword = "homelab";

  # === fio K8s-pulse 実験 service ===
  services.fio-pulse = {
    enable = true;
    dataDir = "/var/lib/fio-pulse";
    fileSize = "4G";
    blockSize = "4k";
    thinktime = "2s";
    thinktimeBlocks = 4;
  };

  # === NTP (時刻ズレで Loki/journal 整合性が崩れないよう) ===
  services.timesyncd.enable = true;

  # === debug 用 tools ===
  environment.systemPackages = with pkgs; [
    curl
    fio
    git
    nvme-cli
    pciutils
    smartmontools
    tcpdump
    vim
  ];

  system.stateVersion = "25.11";
}
