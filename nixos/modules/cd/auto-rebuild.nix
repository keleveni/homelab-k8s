{ config, pkgs, lib, ... }:

let
  repoUrl = "https://github.com/kodaikumatani/homelab-k8s.git";
  repoPath = "/var/lib/nixos-cd/homelab-k8s";
  configPath = "${repoPath}/nixos/hosts/nas/configuration.nix";
  branch = "main";
in
{
  systemd.services.nixos-auto-rebuild = {
    description = "Pull homelab-k8s and rebuild NixOS if changed";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = with pkgs; [ git nixos-rebuild nix coreutils ];
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
    script = ''
      set -euo pipefail

      # 初回は clone
      if [ ! -d "${repoPath}/.git" ]; then
        mkdir -p "$(dirname ${repoPath})"
        git clone --branch ${branch} --depth 1 ${repoUrl} "${repoPath}"
      fi

      cd "${repoPath}"
      git fetch --quiet origin ${branch}

      LOCAL=$(git rev-parse HEAD)
      REMOTE=$(git rev-parse origin/${branch})

      if [ "$LOCAL" = "$REMOTE" ]; then
        echo "[auto-rebuild] up-to-date ($LOCAL)"
        exit 0
      fi

      echo "[auto-rebuild] $LOCAL -> $REMOTE"
      git reset --hard origin/${branch}

      # Rebuild。失敗時は前 generation のまま (nixos-rebuild は atomic)
      nixos-rebuild switch -I nixos-config=${configPath}
      echo "[auto-rebuild] rebuild complete: $REMOTE"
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
