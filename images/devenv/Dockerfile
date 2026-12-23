# devenv: Antigravity (Remote-SSH) から接続する汎用開発環境。
# - glibc 系 (Ubuntu) にするのは Antigravity / VS Code の remote server が musl 非対応のため
# - sshd は uid 1000 (dev) のまま port 2222 で動かす (root / sudo 無し、PSA restricted 相当)。
#   実行時に apt install はできないので、足りない system package はここに追加して PR
#   (PR / main merge で GHA が再 build)
# - 言語ランタイム (Go / Node / Python 等) は image に焼かず、mise で $HOME (PVC) に入れる
#   → image を作り直さなくても version 追加でき、Pod 再作成でも消えない
FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG TARGETARCH

# renovate: datasource=github-releases depName=kubernetes/kubernetes
ARG KUBECTL_VERSION=v1.38.0
# renovate: datasource=github-releases depName=helm/helm
ARG HELM_VERSION=v4.3.3
# renovate: datasource=github-releases depName=x-motemen/ghq
ARG GHQ_VERSION=v1.12.0

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      openssh-server tini locales tzdata ca-certificates gnupg \
      git git-lfs curl wget rsync unzip zip xz-utils jq less vim neovim tmux zsh htop fzf \
      procps iproute2 iputils-ping dnsutils netcat-openbsd \
      build-essential pkg-config cmake autoconf automake libtool \
      libssl-dev zlib1g-dev libffi-dev libbz2-dev libreadline-dev libsqlite3-dev \
      liblzma-dev libncurses-dev uuid-dev \
      python3 python3-venv python3-pip ripgrep fd-find \
 && ln -s /usr/bin/fdfind /usr/local/bin/fd \
 && locale-gen en_US.UTF-8 ja_JP.UTF-8 \
 && rm -rf /var/lib/apt/lists/*

# GitHub CLI (公式 apt repo)
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
 && chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends gh \
 && rm -rf /var/lib/apt/lists/*

# kubectl / helm / ghq (version は上の ARG で pin、Renovate が更新)。
# kubectl は Pod の ServiceAccount (view = read-only) でクラスタを参照する用途。
RUN curl -fsSL -o /usr/local/bin/kubectl \
      "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
 && chmod 0755 /usr/local/bin/kubectl \
 && curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-${TARGETARCH}.tar.gz" \
      | tar -xz -C /usr/local/bin --strip-components=1 "linux-${TARGETARCH}/helm" \
 && curl -fsSL -o /tmp/ghq.zip \
      "https://github.com/x-motemen/ghq/releases/download/${GHQ_VERSION}/ghq_linux_${TARGETARCH}.zip" \
 && unzip -q /tmp/ghq.zip -d /tmp/ghq \
 && install -m 0755 "/tmp/ghq/ghq_linux_${TARGETARCH}/ghq" /usr/local/bin/ghq \
 && rm -rf /tmp/ghq /tmp/ghq.zip

# mise (言語ランタイム manager) を system-wide に置く。ランタイム本体は ~/.local/share/mise。
RUN curl -fsSL https://mise.run | MISE_INSTALL_PATH=/usr/local/bin/mise sh

# ubuntu:24.04 に最初からいる ubuntu (uid 1000) を消して dev (uid 1000) を作る。
# password は '*' (ロックではなく「password 無し」) にする。'!' だと sshd が locked 扱いで拒否する。
RUN userdel -r ubuntu 2>/dev/null || true \
 && useradd -m -u 1000 -U -s /bin/bash dev \
 && usermod -p '*' dev \
 && printf '%s\n' 'export PATH="$HOME/.local/bin:$HOME/go/bin:$PATH"' 'eval "$(mise activate bash)"' >> /etc/skel/.bashrc \
 && printf '%s\n' 'export PATH="$HOME/.local/bin:$HOME/go/bin:$PATH"' 'eval "$(mise activate zsh)"' > /etc/skel/.zshrc \
 && rm -f /etc/ssh/ssh_host_*

COPY sshd_config /etc/ssh/sshd_config_devenv
COPY --chmod=0755 entrypoint.sh /usr/local/bin/devenv-entrypoint

ENV LANG=en_US.UTF-8 TZ=Asia/Tokyo

USER dev
WORKDIR /home/dev
EXPOSE 2222
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/devenv-entrypoint"]
