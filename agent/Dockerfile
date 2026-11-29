# loop-agent: the container each Phase 4 coding job runs in (docs/PHASE4.md).
# Claude Code, git, gh, PowerShell, Python and jq - nothing is installed on the PC.
#
#   docker build -t vault-loop-agent agent
#
# Every download is pinned to an exact version at least two weeks old (CLAUDE.md)
# and checked against its published checksum. Bump the ARGs to update.
FROM node:22.23.5-bookworm-slim

ARG CLAUDE_CODE_VERSION=2.1.325
ARG GH_VERSION=2.104.0
ARG PWSH_VERSION=7.7.0

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git jq python3 python3-venv openssh-client less \
      libicu72 \
 && rm -rf /var/lib/apt/lists/*

# gh, checked against the release's checksums file
RUN set -eux; cd /tmp; \
    f="gh_${GH_VERSION}_linux_amd64.tar.gz"; \
    curl -fsSLO "https://github.com/cli/cli/releases/download/v${GH_VERSION}/${f}"; \
    curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_checksums.txt" | grep " ${f}\$" | sha256sum -c -; \
    tar -xzf "$f"; install -m 755 "gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh; rm -rf /tmp/gh_*

# PowerShell, checked against the release's hashes file
RUN set -eux; cd /tmp; \
    f="powershell-${PWSH_VERSION}-linux-x64.tar.gz"; \
    curl -fsSLO "https://github.com/PowerShell/PowerShell/releases/download/v${PWSH_VERSION}/${f}"; \
    # the hashes file is UTF-16 with CRLF; lines read "<sha256> *<file>"
    curl -fsSL "https://github.com/PowerShell/PowerShell/releases/download/v${PWSH_VERSION}/hashes.sha256" \
      | iconv -f UTF-16LE -t UTF-8 | tr -d '\r' | grep " \*${f}\$" | sed 's/ \*/  /' > want.sha256; \
    test -s want.sha256; sha256sum -c want.sha256; \
    mkdir -p /opt/microsoft/powershell; tar -xzf "$f" -C /opt/microsoft/powershell; \
    chmod +x /opt/microsoft/powershell/pwsh; ln -s /opt/microsoft/powershell/pwsh /usr/local/bin/pwsh; rm -f /tmp/*

# Claude Code, pinned; the image never updates itself
RUN npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" && npm cache clean --force
ENV DISABLE_AUTOUPDATER=1 \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1

# /work holds the job's clone (a Docker volume), /job the job's files from the
# PC. A new volume copies this directory's owner, so the node user can write it.
RUN mkdir -p /work /job /vault && chown node:node /work /job /vault

# Not root: Claude Code refuses unattended permission modes as root, and the
# repos it clones are owned by this user.
USER node
WORKDIR /home/node
RUN git config --global init.defaultBranch main
