# Issue #43: w1 を Talos から NixOS に切替えて OS 層を独立変数化する実験用設定。
# 同じ RPi5 + SK Hynix BC711 NVMe + 公式 PSU で、K8s/Talos 抜きで fio K8s-pulse
# を走らせる。1〜2 週間観察し、死亡頻度を Talos+K8s と比較。
#
# 期待:
# - w1 (NixOS+fio) が死なず、cp/w2 (Talos+K8s) が死ぬ → OS+K8s 層が trigger
# - w1 も同等に死ぬ → HW 起因確定 (PSU / PCIe / RPi5 fw / SD)
{ config, lib, pkgs, ... }:

{
  imports = [
    # hardware-configuration.nix は SD image build では不要 (raspberry-pi-5.base
    # が boot/firmware/dtb を提供する)。実機 install 後は ./hardware-configuration.nix
    # を別途 import する想定。
    ../../modules/common/ssh.nix
    ../../modules/experiment/fio-pulse.nix
  ];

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
  boot.kernelParams = [
    "pcie_aspm=off"
    "nvme_core.default_ps_max_latency_us=0"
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
    raspberrypi-utils    # vcgencmd 等
    rpi-eeprom           # rpi-eeprom-update / rpi-eeprom-config (NVMe boot 設定用)
    smartmontools
    tcpdump
    vim
  ];

  system.stateVersion = "25.11";
}
