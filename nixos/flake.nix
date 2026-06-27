# homelab-k8s NixOS flake.
#
# 含まれる host 構成:
#   - nas : x86_64-linux (i5-4460 PC、PostgreSQL + NFS + GitOps puller + nanoclaw)
#
# この flake は repo の nixos/ サブディレクトリに置く。flake URL からは
# `?dir=nixos` で参照する (auto-rebuild.nix の flakeUrl 参照)。
#
# よく使う build (repo root から):
#   nix build './nixos#nixosConfigurations.nas.config.system.build.toplevel'   # NAS
{
  description = "homelab-k8s NixOS configurations";

  inputs = {
    # NAS は安定 channel に追従。stateVersion = "25.11" と揃える。
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
  };

  outputs = { self, nixpkgs, ... }@inputs: {
    nixosConfigurations = {
      # === nas (x86_64) ===
      # i5-4460 PC、PostgreSQL/NFS/GitOps puller 兼。
      # GitOps の自己取り込みもこの flake URL 経由 (auto-rebuild.nix 参照)。
      nas = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = inputs;
        modules = [
          ./hosts/nas/configuration.nix
        ];
      };
    };
  };
}
