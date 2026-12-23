#!/bin/bash
# devenv entrypoint (root で起動し、sshd を foreground 実行)
set -euo pipefail

HOME_DIR=/home/dev
KEY_DIR=$HOME_DIR/.devenv/ssh

# 空の PVC が mount された初回: skel を展開して所有者を dev に
if [ ! -f "$HOME_DIR/.bashrc" ]; then
  cp -rT /etc/skel "$HOME_DIR"
  chown -R dev:dev "$HOME_DIR"
fi
chown dev:dev "$HOME_DIR"

# host key を PVC 上に永続化 (無ければ生成)。sshd の要求で root 所有・0600
install -d -m 0755 -o dev -g dev "$HOME_DIR/.devenv"
install -d -m 0700 -o root -g root "$KEY_DIR"
for t in ed25519 rsa; do
  if [ ! -f "$KEY_DIR/ssh_host_${t}_key" ]; then
    ssh-keygen -q -t "$t" -N '' -f "$KEY_DIR/ssh_host_${t}_key"
  fi
done

mkdir -p /run/sshd
exec /usr/sbin/sshd -D -e
