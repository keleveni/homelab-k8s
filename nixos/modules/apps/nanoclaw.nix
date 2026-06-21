# NanoClaw + Gemini を nas で 24/365 常駐させる module。
#
# nanoclaw は docker 前提の可変 Node アプリ (agent ごとに sibling コンテナを
# `docker run` で起動、host<->agent は共有 FS 上の SQLite 2本で IPC) で、
# K8s 非対応。よって Talos ではなく普通の Linux ホストである nas に、
# 完全 Nix パッケージ化せず「fork の checkout + systemd + docker」形で載せる。
#
# 設計の全文・経緯・リスク: homelab-k8s#65
#
# 【非 root 実行が必須】nanoclaw は agent コンテナを `--user <hostUid>:<hostGid>`
# で起動するが、container-runner は hostUid が 0/1000 のとき --user を付けず
# image 既定の `node`(uid1000) で動かす。root(0) 実行だと session の SQLite が
# root 所有になりコンテナ(node)が書けず "readonly database" で落ちる。よって
# 専用の非 root user `nanoclaw` (uid は system 範囲 = 0/1000 以外) で動かし、
# docker group で docker socket にアクセスする。
#
# 更新は2系統:
#   - この module (docker / user / systemd unit) は homelab-k8s GitOps
#   - nanoclaw アプリ本体は fork (kodaikumatani/nanoclaw) を preStart で git pull
#
# secret (.env: GEMINI_API_KEY / TELEGRAM_BOT_TOKEN / OPENCODE_* / OWNER_*) は
# age 暗号化して repo に commit (nixos/secrets/nanoclaw.env.age)。
#   - 暗号化先 = nas の SSH host 鍵 (ssh-ed25519) + user の age 鍵。
#   - 復号は preStart の root step が `age -d -i /etc/ssh/ssh_host_ed25519_key`。
#   鍵配布も nas 手動操作も不要 (sops-nix を使わないので flake.lock 変更も不要)。
#
# data/ (Telegram ペアリング・group memory) は引っ越さず、起動後に oneshot が
# scripts/init-first-agent.ts で最初の agent group を作り provider=opencode に
# 設定する (暗号化 .env の OWNER_* を使用)。
{ config, pkgs, lib, ... }:

let
  repoUrl = "https://github.com/kodaikumatani/nanoclaw.git";
  user = "nanoclaw";
  stateDir = "/var/lib/nanoclaw";
  checkout = "${stateDir}/app";
  encEnv = ../../secrets/nanoclaw.env.age;
  hostKey = "/etc/ssh/ssh_host_ed25519_key";

  # preStart: 復号は host 鍵が要るので root、それ以外は nanoclaw user。
  preRoot = pkgs.writeShellScript "nanoclaw-pre-root" ''
    set -euo pipefail
    # 過去 root 実行で作られた state の所有権を是正 (初回の非root化時のみ実走)。
    # StateDirectory が stateDir 直下を先に user 所有にするため、判定は checkout で。
    if [ "$(stat -c %U "${checkout}" 2>/dev/null || echo x)" != "${user}" ]; then
      chown -R ${user}:${user} "${stateDir}"
    fi
    # secret を host 鍵で復号 → nanoclaw が読める固定パスへ
    age -d -i "${hostKey}" -o "${stateDir}/secrets.env" "${encEnv}"
    chown ${user}:${user} "${stateDir}/secrets.env"
    chmod 600 "${stateDir}/secrets.env"
  '';

  preUser = pkgs.writeShellScript "nanoclaw-pre-user" ''
    set -euo pipefail
    # 1) コード同期 (fork)
    if [ ! -d "${checkout}/.git" ]; then
      git clone "${repoUrl}" "${checkout}"
    else
      git -C "${checkout}" fetch --prune origin
      git -C "${checkout}" reset --hard origin/main
    fi
    # 2) 復号済 secret を checkout の .env に展開 (nanoclaw が cwd の .env を読む)
    install -m600 "${stateDir}/secrets.env" "${checkout}/.env"
    cd "${checkout}"
    # 3) build (host + agent image)。build.sh の #!/bin/bash は NixOS に無いので
    #    PATH 上の bash で明示実行 (fork は無改造)。
    pnpm install --frozen-lockfile
    pnpm build
    bash ./container/build.sh
    # 4) upgrade tripwire 解除 (GitOps + git reset が正規の更新者なので marker を set)
    pnpm exec tsx scripts/upgrade-state.ts set
    # 5) circuit breaker クリア (再起動は systemd が管理、内部バックオフは不要)
    rm -f "${checkout}/data/circuit-breaker.json"
  '';
in
{
  virtualisation.docker.enable = true;

  users.groups.${user} = { };
  users.users.${user} = {
    isSystemUser = true;
    group = user;
    extraGroups = [ "docker" ]; # docker socket アクセス
    home = stateDir;
    description = "NanoClaw service user";
  };

  systemd.services.nanoclaw = {
    description = "NanoClaw + Gemini personal assistant (Telegram, via OpenCode/Gemini)";
    after = [ "network-online.target" "docker.service" ];
    wants = [ "network-online.target" ];
    requires = [ "docker.service" ];
    wantedBy = [ "multi-user.target" ];

    path = with pkgs; [ nodejs_22 pnpm bun git docker age coreutils bash gnused gnugrep ];
    environment.HOME = stateDir;

    serviceConfig = {
      Type = "simple";
      User = user;
      Group = user;
      WorkingDirectory = checkout;
      StateDirectory = "nanoclaw"; # /var/lib/nanoclaw を user 所有で用意
      Restart = "on-failure";
      RestartSec = "10s";
      TimeoutStartSec = "600";
      # 復号(root) → build(nanoclaw) の順。"+" は root で実行。
      ExecStartPre = [ "+${preRoot}" "${preUser}" ];
    };

    script = "exec node dist/index.js";
  };

  # 最初の agent group を bootstrap し、provider を opencode(Gemini) にする oneshot。
  # data/ を引っ越していないため初回は agent group 未設定 → DM 無応答。
  # init-first-agent は service 稼働中の CLI socket 経由で動くので After=nanoclaw。
  # init+welcome は sentinel で1回だけ。provider 設定は冪等なので毎回実行して
  # 確実に opencode にする (init が作る group は既定 claude のため)。
  systemd.services.nanoclaw-init-first-agent = {
    description = "Bootstrap NanoClaw first agent group + set Gemini provider";
    after = [ "nanoclaw.service" ];
    requires = [ "nanoclaw.service" ];
    wantedBy = [ "multi-user.target" ];
    path = with pkgs; [ nodejs_22 pnpm coreutils bash ];
    environment.HOME = stateDir;
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = user;
      WorkingDirectory = checkout;
      RemainAfterExit = true;
      EnvironmentFile = "-${checkout}/.env"; # OWNER_* を参照
    };
    script = ''
      set -euo pipefail
      # 稼働中サービスの CLI socket を待つ
      for _ in $(seq 1 60); do
        [ -S "${checkout}/data/ncl.sock" ] && break
        sleep 2
      done

      # 初回のみ agent group 作成 + welcome (sentinel で連投防止)
      if [ ! -e "${stateDir}/.first-agent-initialized" ]; then
        pnpm exec tsx scripts/init-first-agent.ts \
          --channel telegram \
          --user-id "$OWNER_USER_ID" \
          --platform-id "$OWNER_PLATFORM_ID" \
          --display-name "$OWNER_DISPLAY_NAME" \
          --agent-name "Andy"
        touch "${stateDir}/.first-agent-initialized"
      fi

      # provider を opencode(Gemini) に設定 (冪等)。init 生成 group は既定 claude。
      # CLI コマンドは複数形リソース名 (groups-list 等)。pnpm script 経由だと --json
      # の取り違えがあるので client.ts を直叩きする。
      ncl() { pnpm exec tsx src/cli/client.ts "$@"; }
      GID=$(ncl groups list --json 2>/dev/null | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);const a=Array.isArray(j)?j:(j.data||j.groups||j.rows||[]);const g=a.find(x=>String(x.folder||"").startsWith("dm-with-"))||a[0]||{};process.stdout.write(String(g.id||g.agent_group_id||""))}catch(e){}})' || true)
      if [ -n "''${GID:-}" ]; then
        ncl groups config update --id "$GID" --provider opencode || true
        ncl groups restart --id "$GID" || true
        echo "nanoclaw: set provider=opencode for group $GID"
      else
        echo "nanoclaw: WARN could not resolve agent group id; provider not set" >&2
      fi
    '';
  };
}
