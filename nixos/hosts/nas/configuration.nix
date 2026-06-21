{ config, pkgs, ... }:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/common/ssh.nix
    ../../modules/cd/auto-rebuild.nix
    ../../modules/database/postgresql.nix
    ../../modules/database/restic-backup.nix
    ../../modules/nas/directories.nix
    ../../modules/nas/nfs.nix
    ../../modules/nas/storage.nix
    ../../modules/experiment/uart-capture.nix
    ../../modules/experiment/ping-watch.nix
    ../../modules/apps/nanoclaw.nix
  ];

  # Issue #43 沈黙ハング観測: w1/w2 の Talos UART を NAS で 24/7 capture。
  # device は by-id (CP2104 シリアル) で固定 (ttyUSB 番号は再起動で入れ替わる)。
  # serial -> 物理ノード (w1/w2) の対応は未確定 → 次の boot banner で確定予定。
  services.uart-capture = {
    enable = true;
    lines = {
      "029QEVEH" = "/dev/serial/by-id/usb-Silicon_Labs_CP2104_USB_to_UART_Bridge_Controller_029QEVEH-if00-port0";
      "02U9PU7B" = "/dev/serial/by-id/usb-Silicon_Labs_CP2104_USB_to_UART_Bridge_Controller_02U9PU7B-if00-port0";
    };
  };

  # 死活監視 (旧 Mac tmux ping-watch を NAS 常駐化)
  services.ping-watch = {
    enable = true;
    targets = {
      cp = "192.168.1.100";
      w1 = "192.168.1.101";
      w2 = "192.168.1.102";
    };
  };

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
    postgresql_18
    restic          # 手動リストア/snapshots 確認用 (Issue #57 バックアップ)
    smartmontools
    vim
  ];

  system.stateVersion = "25.11";
}
