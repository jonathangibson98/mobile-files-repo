ARG BUILD_FROM=ghcr.io/home-assistant/amd64-base:latest
FROM ${BUILD_FROM}

ARG BUILD_ARCH=amd64
ARG HA_CLI_VERSION="6.0.0"

# Samba + the web terminal / SSH tools (ttyd, openssh, nginx in front of the app)
# hadolint ignore=DL3018
RUN apk add --no-cache samba samba-common-tools bash procps shadow \
    openssh openssh-sftp-server ttyd nginx zsh tmux git nano mc curl wget jq \
    rsync nmap bind-tools iputils sudo pwgen htop tzdata \
    && curl -fsSL -o /usr/bin/ha \
        "https://github.com/home-assistant/cli/releases/download/${HA_CLI_VERSION}/ha_${BUILD_ARCH}" \
    && chmod a+x /usr/bin/ha \
    && sed -i -r 's#^(root:.*)/bin/(ash|sh|bash)$#\1/bin/zsh#' /etc/passwd

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app/ /app/
COPY terminal/ /terminal/
COPY run.sh /run.sh
RUN chmod +x /run.sh

CMD ["/run.sh"]
