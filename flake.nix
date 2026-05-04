# homelab-k8s NixOS flake.
#
# 含まれる host 構成:
#   - nas      : x86_64-linux (i5-4460 PC、PostgreSQL + NFS + GitOps puller)
#   - pi5-w1   : aarch64-linux RPi5 (Issue #43 沈黙ハング experiment 用、
#                Talos から NixOS に切替えて OS 層を独立変数化、fio K8s-pulse)
#   - pi5-w2   : aarch64-linux RPi5 (Issue #43 関連、NixOS K8s worker として
#                Talos cp に join し K8s workload trigger 分離を観察)
#
# binary cache:
#   - nixos-raspberrypi.cachix.org : RPi5 firmware/kernel を NAS x86_64
#     からほぼ download だけで build できる (aarch64 cross-compile 不要)
#
# よく使う build:
#   nix build '.#nixosConfigurations.nas.config.system.build.toplevel'   # NAS
#   nix build '.#images.pi5-w1'                                          # w1 SD image
#   nix build '.#images.pi5-w2'                                          # w2 SD image
{
  description = "homelab-k8s NixOS configurations";

  inputs = {
    # NAS は安定 channel に追従。stateVersion = "25.11" と揃える。
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";

    # RPi5 用。nixos-raspberrypi 自身が nixpkgs を follow する想定なので
    # ここで follow を強制せず、本家の pin に任せる (RPi 側の整合性優先)。
    nixos-raspberrypi.url = "github:nvmd/nixos-raspberrypi/main";
  };

  nixConfig = {
    extra-substituters = [
      "https://nixos-raspberrypi.cachix.org"
    ];
    extra-trusted-public-keys = [
      "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
    ];
  };

  outputs = { self, nixpkgs, nixos-raspberrypi, ... }@inputs: {
    nixosConfigurations = {
      # === nas (x86_64) ===
      # i5-4460 PC、PostgreSQL/NFS/GitOps puller 兼。
      # GitOps の自己取り込みもこの flake URL 経由 (auto-rebuild.nix 参照)。
      nas = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = inputs;
        modules = [
          ./nixos/hosts/nas/configuration.nix
        ];
      };

      # === pi5-w1 (aarch64 RPi5) ===
      # Issue #43 沈黙ハング experiment 用 (NixOS+fio)。
      pi5-w1 = nixos-raspberrypi.lib.nixosSystem {
        specialArgs = inputs;
        modules = [
          ({ ... }: {
            imports = with nixos-raspberrypi.nixosModules; [
              raspberry-pi-5.base
              raspberry-pi-5.page-size-16k
              # sd-image module が `system.build.sdImage` を提供する
              # (nixosSystem builder には含まれない)
              sd-image
            ];
          })
          ./nixos/hosts/pi5-w1/configuration.nix
        ];
      };

      # === pi5-w2 (aarch64 RPi5) ===
      # NixOS K8s worker (Talos cp に join)。Issue #43 切り分けの片翼。
      pi5-w2 = nixos-raspberrypi.lib.nixosSystem {
        specialArgs = inputs;
        modules = [
          ({ ... }: {
            imports = with nixos-raspberrypi.nixosModules; [
              raspberry-pi-5.base
              raspberry-pi-5.page-size-16k
              sd-image
            ];
          })
          ./nixos/hosts/pi5-w2/configuration.nix
        ];
      };
    };

    # SD image 出力 (RPi5 用、aarch64-linux で build 可)
    images = {
      pi5-w1 = self.nixosConfigurations.pi5-w1.config.system.build.sdImage;
      pi5-w2 = self.nixosConfigurations.pi5-w2.config.system.build.sdImage;
    };
  };
}
