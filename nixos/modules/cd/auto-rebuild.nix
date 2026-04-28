{ config, pkgs, lib, ... }:

let
  repoUrl = "git@github.com:kodaikumatani/homelab-k8s.git";
  repoPath = "/var/lib/nixos-cd/homelab-k8s";
  statePath = "/var/lib/nixos-cd/homelab-k8s.applied-revision";
  deployKeyPath = "/var/lib/nixos-cd/github-deploy-key";
  knownHostsPath = "/var/lib/nixos-cd/known_hosts";
  worktreePath = "/run/nixos-cd/homelab-k8s-build";
  configRelPath = "nixos/hosts/nas/configuration.nix";
  branch = "main";
in
{
  systemd.services.nixos-auto-rebuild = {
    description = "Pull homelab-k8s and rebuild NixOS if changed";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = with pkgs; [ git openssh nixos-rebuild nix coreutils ];
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
    script = ''
      set -euo pipefail

      if [ ! -r "${deployKeyPath}" ]; then
        echo "[auto-rebuild] missing deploy key: ${deployKeyPath}" >&2
        exit 1
      fi
      if [ ! -r "${knownHostsPath}" ]; then
        echo "[auto-rebuild] missing SSH known_hosts: ${knownHostsPath}" >&2
        exit 1
      fi

      export GIT_SSH_COMMAND="ssh -i ${deployKeyPath} -o IdentitiesOnly=yes -o UserKnownHostsFile=${knownHostsPath} -o StrictHostKeyChecking=yes"

      if [ ! -d "${repoPath}/.git" ]; then
        mkdir -p "$(dirname ${repoPath})"
        git clone --branch ${branch} --depth 1 ${repoUrl} "${repoPath}"
      fi

      cd "${repoPath}"
      git fetch --quiet origin ${branch}

      LOCAL=none
      if [ -f "${statePath}" ]; then
        LOCAL=$(tr -d '\n' < "${statePath}")
      fi
      REMOTE=$(git rev-parse origin/${branch})

      if [ "$LOCAL" = "$REMOTE" ]; then
        echo "[auto-rebuild] up-to-date ($LOCAL)"
        exit 0
      fi

      echo "[auto-rebuild] $LOCAL -> $REMOTE"

      mkdir -p "$(dirname ${worktreePath})"
      rm -rf "${worktreePath}"
      git worktree prune
      git worktree add --force --detach "${worktreePath}" "$REMOTE"
      cleanup() {
        git -C "${repoPath}" worktree remove --force "${worktreePath}" >/dev/null 2>&1 || rm -rf "${worktreePath}"
      }
      trap cleanup EXIT

      # Rebuild from a temporary checkout. Only mark the revision as applied after
      # nixos-rebuild succeeds, so failed commits are retried on the next timer.
      nixos-rebuild switch -I nixos-config="${worktreePath}/${configRelPath}"
      git reset --hard "$REMOTE"
      printf '%s\n' "$REMOTE" > "${statePath}"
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
