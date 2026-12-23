#!/bin/bash
# devenv entrypoint (dev = uid 1000 で起動し、sshd を foreground 実行)
set -euo pipefail

HOME_DIR=/home/dev
KEY_DIR=$HOME_DIR/.devenv/ssh

# 空の PVC が mount された初回: skel を展開 (PVC の group は fsGroup=1000 で書き込み可)
if [ ! -f "$HOME_DIR/.bashrc" ]; then
  cp -rT /etc/skel "$HOME_DIR"
fi
mkdir -p "$HOME_DIR/.ssh" "$HOME_DIR/.local/bin"
chmod 0700 "$HOME_DIR/.ssh"

# host key を PVC 上に永続化 (無ければ生成)
install -d -m 0700 "$KEY_DIR"
for t in ed25519 rsa; do
  if [ ! -f "$KEY_DIR/ssh_host_${t}_key" ]; then
    ssh-keygen -q -t "$t" -N '' -f "$KEY_DIR/ssh_host_${t}_key"
  fi
done

exec /usr/sbin/sshd -D -e -f /etc/ssh/sshd_config_devenv
