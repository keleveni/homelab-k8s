# devenv: Antigravity (Remote-SSH) から接続する汎用開発環境。
# - glibc 系 (Ubuntu) にするのは Antigravity / VS Code の remote server が musl 非対応のため
# - 言語ランタイム (Go / Node / Python 等) は image に焼かず、mise で $HOME (PVC) に入れる
#   → image を作り直さなくても version 追加でき、Pod 再作成でも消えない
# - build 依存 (libssl-dev 等) で足りないものはここに追加して PR (main merge で GHA が再 build)
FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      openssh-server sudo tini locales tzdata ca-certificates gnupg \
      git git-lfs curl wget rsync unzip zip xz-utils jq less vim tmux htop \
      procps iproute2 iputils-ping dnsutils netcat-openbsd \
      build-essential pkg-config cmake autoconf automake libtool \
      libssl-dev zlib1g-dev libffi-dev libbz2-dev libreadline-dev libsqlite3-dev \
      liblzma-dev libncurses-dev uuid-dev \
      python3 python3-venv python3-pip ripgrep fd-find \
 && locale-gen en_US.UTF-8 ja_JP.UTF-8 \
 && rm -rf /var/lib/apt/lists/*

# mise (言語ランタイム manager) を system-wide に置く。ランタイム本体は ~/.local/share/mise。
RUN curl -fsSL https://mise.run | MISE_INSTALL_PATH=/usr/local/bin/mise sh

# ubuntu:24.04 に最初からいる ubuntu (uid 1000) を消して dev (uid 1000) を作る
RUN userdel -r ubuntu 2>/dev/null || true \
 && useradd -m -u 1000 -s /bin/bash dev \
 && echo 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/dev \
 && chmod 0440 /etc/sudoers.d/dev \
 && echo 'eval "$(mise activate bash)"' >> /etc/skel/.bashrc \
 && cp /etc/skel/.bashrc /home/dev/.bashrc

COPY sshd_config /etc/ssh/sshd_config.d/10-devenv.conf
COPY entrypoint.sh /usr/local/bin/devenv-entrypoint
RUN chmod 0755 /usr/local/bin/devenv-entrypoint \
 && rm -f /etc/ssh/ssh_host_*

ENV LANG=en_US.UTF-8 TZ=Asia/Tokyo

EXPOSE 22
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/devenv-entrypoint"]
