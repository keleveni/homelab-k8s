# Pull-based GitOps for NixOS hosts.
#
# 5 分間隔で `nixos-rebuild switch --refresh --flake <repo>#<hostName>` を
# 実行する。--refresh は flake registry/lock の cache を無視して main を
# 再 fetch、結果が現 system と同じなら nixos-rebuild は no-op で終わる。
#
# 旧版は git clone + git worktree + applied-revision tracking を自前で
# 持っていたが、flake URL ベースなら nix 側が:
#   - fetch (lazy + cache)
#   - 評価 / build (store path で de-dup、何度実行しても idempotent)
#   - 失敗時 retry (state file 不要、次 timer で勝手に retry)
# を全部やってくれるので、shell script の手数が一気に減る。
#
# host の振り分けは config.networking.hostName を flake attribute に渡すだけで
# 完了するため、nas / 将来追加する host で同じ module をそのまま import できる
# (configRelPath を埋め込まなくて良い)。
{ config, pkgs, ... }:

let
  # flake は repo の nixos/ サブディレクトリにあるので dir=nixos で参照する。
  flakeUrl = "git+ssh://git@github.com/kodaikumatani/homelab-k8s?ref=main&dir=nixos";
  deployKeyPath = "/var/lib/nixos-cd/github-deploy-key";
  knownHostsPath = "/var/lib/nixos-cd/known_hosts";
in
{
  systemd.services.nixos-auto-rebuild = {
    description = "Pull homelab-k8s flake and rebuild NixOS if changed";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # nix の git+ssh fetcher は system git を経由するため GIT_SSH_COMMAND が効く。
    path = with pkgs; [ git openssh nixos-rebuild nix coreutils ];
    serviceConfig.Type = "oneshot";
    environment.GIT_SSH_COMMAND = "ssh -i ${deployKeyPath} -o IdentitiesOnly=yes -o UserKnownHostsFile=${knownHostsPath} -o StrictHostKeyChecking=yes";
    script = ''
      set -euo pipefail

      if [ ! -r "${deployKeyPath}" ] || [ ! -r "${knownHostsPath}" ]; then
        echo "[auto-rebuild] missing deploy key or known_hosts" >&2
        exit 1
      fi

      nixos-rebuild switch \
        --refresh \
        --flake "${flakeUrl}#${config.networking.hostName}"
    '';
  };

  systemd.timers.nixos-auto-rebuild = {
    description = "Periodic CD pull for NixOS";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "5min";
      RandomizedDelaySec = "30s";
      Persistent = true;
    };
  };
}
