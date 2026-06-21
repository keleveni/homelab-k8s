# NanoClaw + Gemini を nas で 24/365 常駐させる module。
#
# nanoclaw は docker 前提の可変 Node アプリ (agent ごとに sibling コンテナを
# `docker run` で起動、host<->agent は共有 FS 上の SQLite 2本で IPC) で、
# K8s 非対応。よって Talos ではなく普通の Linux ホストである nas に、
# 完全 Nix パッケージ化せず「fork の checkout + systemd + docker」形で載せる。
#
# 設計の全文・経緯・リスク: homelab-k8s#65
#
# 更新は2系統:
#   - この module (docker 有効化 / toolchain / systemd unit) は homelab-k8s GitOps
#   - nanoclaw アプリ本体は fork (kodaikumatani/nanoclaw) を preStart で git pull
#
# secret (.env: GEMINI_API_KEY / TELEGRAM_BOT_TOKEN / NANOCLAW_NATIVE_CREDENTIALS /
# OPENCODE_* 設定) は age 暗号化して repo に commit (nixos/secrets/nanoclaw.env.age)。
#   - 暗号化先 = nas の SSH host 鍵 (ssh-ed25519) + user の age 鍵。
#   - 復号 = preStart が root 権限で `age -d -i /etc/ssh/ssh_host_ed25519_key`。
#   鍵配布も nas 手動操作も不要 (sops-nix を使わないので flake.lock 変更も不要)。
#
# data/ (Telegram ペアリング・group memory) は引っ越さない。nas で再ペアリングする
# 前提 (PoC clone は Colima ローカルで、状態移送には privileged な nas 書き込みが
# 必要だったため見送り。pairing は Telegram から再度行えば数分)。
{ config, pkgs, lib, ... }:

let
  # fork は public なので HTTPS の read-only clone で足りる (deploy key 不要)。
  # private 化したくなったら git+ssh + deploy key に切替える。
  repoUrl = "https://github.com/kodaikumatani/nanoclaw.git";
  stateDir = "/var/lib/nanoclaw";
  checkout = "${stateDir}/app";
  # age 暗号化済 .env (nix store にコピーされる)。host 鍵で preStart が復号。
  encEnv = ../../secrets/nanoclaw.env.age;
  hostKey = "/etc/ssh/ssh_host_ed25519_key";
in
{
  # nanoclaw が agent コンテナを spawn するための docker daemon。
  # nas は普通の Linux ホストなので素直に入る (Talos の containerd 制約が無い)。
  virtualisation.docker.enable = true;

  systemd.services.nanoclaw = {
    description = "NanoClaw + Gemini personal assistant (Telegram, via OpenCode/Gemini)";
    after = [ "network-online.target" "docker.service" ];
    wants = [ "network-online.target" ];
    requires = [ "docker.service" ];
    wantedBy = [ "multi-user.target" ];

    # host プロセスの build/run と agent image build (./container/build.sh)、
    # および .env の age 復号に必要。bun は agent image build context で使われる。
    path = with pkgs; [
      nodejs_22
      pnpm
      bun
      git
      docker
      age
      coreutils
      bash
      gnused
      gnugrep
    ];

    environment = {
      HOME = stateDir; # pnpm/bun/node のキャッシュ書き込み先
    };

    serviceConfig = {
      Type = "simple";
      WorkingDirectory = checkout;
      StateDirectory = "nanoclaw"; # /var/lib/nanoclaw を mode 0700 で用意
      Restart = "on-failure";
      RestartSec = "10s";
      TimeoutStartSec = "600"; # 初回 pnpm install + agent image build は時間がかかる
      # 注: agent は docker で別 cgroup に spawn されるため、ここの MemoryMax 等では
      #     縛れない。agent 同時数/上限は nanoclaw 側の設定で締める (要追検討、#65)。
    };

    # 起動前に fork を main へ同期 → secret を復号 → build。
    # git reset --hard は tracked のみ対象なので、gitignore された data/ groups/ logs/
    # (= 稼働中の SQLite・セッション・ログ) は破壊しない。
    preStart = ''
      set -euo pipefail

      # 1) コード同期 (fork)
      if [ ! -d "${checkout}/.git" ]; then
        git clone "${repoUrl}" "${checkout}"
      else
        git -C "${checkout}" fetch --prune origin
        git -C "${checkout}" reset --hard origin/main
      fi

      # 2) secret を nas host 鍵で復号し、checkout 直下の .env に展開 (mode 600)
      umask 077
      age -d -i "${hostKey}" -o "${checkout}/.env" "${encEnv}"
      chmod 600 "${checkout}/.env"

      # 3) build (host + agent image)
      # build.sh の shebang は #!/bin/bash だが NixOS に /bin/bash は無いので、
      # PATH 上の bash で明示実行して shebang を回避する (fork は無改造のまま)。
      cd "${checkout}"
      pnpm install --frozen-lockfile
      pnpm build
      bash ./container/build.sh

      # 4) upgrade tripwire を解除。nanoclaw は「sanctioned な upgrade flow 以外
      #    (= 生 git pull) で更新された install」を起動拒否する。本構成では GitOps +
      #    preStart の git reset が正規の更新者なので、marker を毎回 set して通す
      #    (idempotent。code version が変わっても現行に追従)。
      pnpm exec tsx scripts/upgrade-state.ts set

      # 5) circuit breaker をクリア。nanoclaw は連続クラッシュ時に自己バックオフ
      #    (最大 900s) するが、本構成では systemd の Restart=on-failure が再起動を
      #    管理するので不要・むしろ起動を阻害する。毎回消して即起動にする。
      rm -f "${checkout}/data/circuit-breaker.json"
    '';

    script = ''
      exec node dist/index.js
    '';
  };

  # 最初の agent group を 1 回だけ bootstrap する oneshot。
  # nanoclaw は data/ (Telegram ペアリング・group) を引っ越していないため、
  # 起動直後は「agent group 未設定」で DM に応答しない (Channel registration
  # skipped — Run /init-first-agent)。`/init-first-agent` の実体は
  # scripts/init-first-agent.ts で、稼働中サービスの CLI socket 経由で welcome を
  # 流すため service 稼働が前提。root が必要で keleveni では実行できないので
  # ここで宣言的に実行する。owner identity は暗号化 .env の OWNER_* から取得。
  # sentinel で 1 回だけ (welcome DM の連投防止)。
  systemd.services.nanoclaw-init-first-agent = {
    description = "Bootstrap NanoClaw first agent group (one-time)";
    after = [ "nanoclaw.service" ];
    requires = [ "nanoclaw.service" ];
    wantedBy = [ "multi-user.target" ];
    # sentinel があればスキップ (再 boot/再 deploy で再実行しない)。
    unitConfig.ConditionPathExists = "!${stateDir}/.first-agent-initialized";
    path = with pkgs; [ nodejs_22 pnpm coreutils ];
    environment = { HOME = stateDir; };
    serviceConfig = {
      Type = "oneshot";
      WorkingDirectory = checkout;
      RemainAfterExit = true;
      # 復号済 .env (nanoclaw.service の preStart が生成) から OWNER_* を読む。
      EnvironmentFile = "-${checkout}/.env";
    };
    script = ''
      set -euo pipefail
      # 稼働中サービスの CLI socket を待つ (welcome の hand-off に必要)
      for _ in $(seq 1 60); do
        [ -S "${checkout}/data/ncl.sock" ] && break
        sleep 2
      done
      pnpm exec tsx scripts/init-first-agent.ts \
        --channel telegram \
        --user-id "$OWNER_USER_ID" \
        --platform-id "$OWNER_PLATFORM_ID" \
        --display-name "$OWNER_DISPLAY_NAME" \
        --agent-name "Andy"
      touch "${stateDir}/.first-agent-initialized"
    '';
  };
}
