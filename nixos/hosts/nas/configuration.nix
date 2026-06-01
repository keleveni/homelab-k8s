{ config, pkgs, ... }:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/common/ssh.nix
    ../../modules/cd/auto-rebuild.nix
    ../../modules/database/postgresql.nix
    ../../modules/nas/directories.nix
    ../../modules/nas/nfs.nix
    ../../modules/nas/storage.nix
  ];

  networking.hostName = "nas";
  networking.networkmanager.enable = true;

  # aarch64 cross-build を qemu-user で可能にする (Issue #43 の pi5-w1 用 sd-image build)
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  # cachix の binary cache を信頼する trusted-users 設定 (sudo 抜きで cache 効くように)
  nix.settings.trusted-users = [ "root" "@wheel" ];

  boot.loader.grub.enable = true;
  boot.loader.grub.device = "/dev/sda";
  boot.loader.systemd-boot.enable = false;

  users.users.keleveni = {
    isNormalUser = true;
    # dialout: USB-UART (/dev/ttyUSB*) を sudo 無しで読み書きするため
    # (UART debug capture 用、Issue #43 沈黙ハング観測)
    extraGroups = [ "wheel" "dialout" ];
  };

  environment.systemPackages = with pkgs; [
    curl
    e2fsprogs
    fio
    git
    nvme-cli
    parted
    pciutils
    postgresql_16
    smartmontools
    vim
  ];

  system.stateVersion = "25.11";
}
