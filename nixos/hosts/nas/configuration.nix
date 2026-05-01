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
    ../../modules/observability/netconsole-receiver.nix
  ];

  networking.hostName = "nas";
  networking.networkmanager.enable = true;

  boot.loader.grub.enable = true;
  boot.loader.grub.device = "/dev/sda";
  boot.loader.systemd-boot.enable = false;

  users.users.keleveni = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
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
