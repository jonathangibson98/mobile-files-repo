#!/usr/bin/with-contenv bashio
set -e

OPTS=/data/options.json

export ADMIN_USER="$(bashio::config 'admin_user')"
export ADMIN_PASSWORD="$(bashio::config 'admin_password')"
export PUID="$(bashio::config 'puid')"
export PGID="$(bashio::config 'pgid')"
export SAMBA_ENABLED=0
bashio::config.true 'samba_enabled' && SAMBA_ENABLED=1
export PORT=8080
export MF_ADDON=1   # settings come from the Configuration tab, not the web UI

ROOT_PATH="$(bashio::config 'root_path')"
case "$ROOT_PATH" in /*) ;; *) bashio::log.warning "root_path must start with '/', using '/'"; ROOT_PATH=/ ;; esac
export DATA_DIR="$ROOT_PATH"

TRASH_PATH="$(jq -r '.trash_path // ""' "$OPTS")"
export TRASH_DIR="${TRASH_PATH}"
bashio::log.info "Trash folder: ${TRASH_DIR:-off}"

export HIDE_WEB_JSON="$(jq -c '.hide_from_web // []' "$OPTS")"
export HIDE_SAMBA_JSON="$(jq -c '.hide_from_samba // []' "$OPTS")"
bashio::log.info "Root folder: ${DATA_DIR}"
bashio::log.info "Hidden in web UI: ${HIDE_WEB_JSON}"
bashio::log.info "Hidden in Samba (names only): ${HIDE_SAMBA_JSON}"

# The add-on's own persistent storage (settings, Samba users). /config is Home Assistant's config.
export CONFIG_DIR=/data
mkdir -p /data/samba-db /var/log/samba /run/samba

# Persist Samba's password database across restarts/updates
rm -rf /var/lib/samba
ln -sfn /data/samba-db /var/lib/samba
mkdir -p /var/lib/samba/private

if [ "$SAMBA_ENABLED" = "1" ]; then
  getent group files >/dev/null || groupadd -o -g "$PGID" files
  id files >/dev/null 2>&1 || useradd -o -M -N -u "$PUID" -g files -s /sbin/nologin files
fi

bashio::log.info "Restoring config..."
python /app/main.py restore

# ------------------------------------------------ terminal / SSH / tools ---
TERMINAL_ON=0
bashio::config.true 'terminal_enabled' && TERMINAL_ON=1
export TERMINAL_ENABLED="$TERMINAL_ON"

# Home Assistant CLI + Supervisor token for every shell (web terminal and SSH)
{
  echo "export SUPERVISOR_TOKEN=\"${SUPERVISOR_TOKEN}\""
  echo 'export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"'
} > /etc/profile.d/homeassistant.sh
mkdir -p /etc/zsh
cp /etc/profile.d/homeassistant.sh /etc/zsh/zshenv
cp /terminal/tmux.conf /root/.tmux.conf
cp /terminal/zshrc /root/.zshrc
touch /data/.zsh_history; chmod 600 /data/.zsh_history
for d in config share media backup ssl addons addon_configs; do
  [ -e "/root/$d" ] || ln -s "/$d" "/root/$d" 2>/dev/null || true
done
touch /data/.gitconfig; ln -sfn /data/.gitconfig /root/.gitconfig

# Extra Alpine packages (non-fatal: the add-on must still start without a network)
if bashio::config.has_value 'packages'; then
  if apk update >/dev/null 2>&1; then
    for pkg in $(bashio::config 'packages'); do
      apk add --no-cache "$pkg" >/dev/null 2>&1 || bashio::log.warning "Could not install package ${pkg}"
    done
  else
    bashio::log.warning "Could not update package lists, skipping custom packages"
  fi
fi

# Commands to run on start
if bashio::config.has_value 'init_commands'; then
  n=$(bashio::config 'init_commands | length')
  for (( i=0; i<n; i++ )); do
    c=$(bashio::config "init_commands[${i}]")
    bashio::log.info "Init command: ${c}"
    eval "$c" || bashio::log.warning "Init command failed: ${c}"
  done
fi

PIDS=""

# SSH: runs whenever a password or key is set. To reach it from other devices, also set a port for 22 in Network.
SSH_PORT="$(bashio::addon.port 22 2>/dev/null || true)"
case "$SSH_PORT" in ""|null) SSH_PORT_OUT="" ;; *) SSH_PORT_OUT="$SSH_PORT" ;; esac
SSH_USER="$(bashio::config 'ssh_username')"
case "$SSH_USER" in ""|null) SSH_USER=root ;; esac
SSH_USER="$(echo "$SSH_USER" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9_-')"
[ -n "$SSH_USER" ] || SSH_USER=root
SSH_PW="$(bashio::config 'ssh_password')"
[ "$SSH_PW" = "null" ] && SSH_PW=""
SSH_KEYS="$(jq -r '.ssh_authorized_keys // [] | .[]' "$OPTS")"
if [ -z "$SSH_PW" ] && [ -z "$SSH_KEYS" ]; then
  bashio::log.info "SSH off (set ssh_password or ssh_authorized_keys to turn it on)"
else
  cp /terminal/sshd_config /etc/ssh/sshd_config
  [ -f /data/ssh_host_rsa_key ] || ssh-keygen -q -t rsa -b 3072 -f /data/ssh_host_rsa_key -N ""
  [ -f /data/ssh_host_ed25519_key ] || ssh-keygen -q -t ed25519 -f /data/ssh_host_ed25519_key -N ""
  printf '%s\n' "$SSH_KEYS" > /data/ssh_authorized_keys
  chmod 600 /data/ssh_authorized_keys
  # Any name you pick is another login for root (same user id), so SFTP and the shell see every folder
  if [ "$SSH_USER" != "root" ]; then
    if id "$SSH_USER" >/dev/null 2>&1; then
      # Already there (for example a Samba user with the same name): give it a real shell and home
      usermod -o -u 0 -g 0 -d /root -s /bin/zsh "$SSH_USER" 2>/dev/null \
        || bashio::log.warning "Could not set up the existing user ${SSH_USER} for SSH"
    else
      useradd -o -u 0 -g 0 -d /root -s /bin/zsh -M "$SSH_USER" 2>/dev/null \
        || bashio::log.warning "Could not create the SSH user ${SSH_USER}"
    fi
  fi
  sed -i "s/^AllowUsers .*//" /etc/ssh/sshd_config
  echo "AllowUsers ${SSH_USER}" >> /etc/ssh/sshd_config
  sed -i "s/^Port .*/Port 22/" /etc/ssh/sshd_config
  if [ -n "$SSH_PW" ]; then
    echo "${SSH_USER}:${SSH_PW}" | chpasswd 2>/dev/null || bashio::log.warning "Could not set the SSH password"
    sed -i 's/^PasswordAuthentication .*/PasswordAuthentication yes/' /etc/ssh/sshd_config
    bashio::log.warning "SSH password login is on. Keys are safer."
  elif [ "$SSH_USER" = "root" ]; then
    passwd -l root >/dev/null 2>&1 || true
  fi
  if bashio::config.true 'ssh_sftp'; then
    sed -i '/Subsystem sftp/s/^#//' /etc/ssh/sshd_config
  fi
  if bashio::config.true 'ssh_allow_tcp_forwarding'; then
    sed -i 's/^AllowTcpForwarding .*/AllowTcpForwarding yes/' /etc/ssh/sshd_config
  fi
  mkdir -p /run/sshd
  /usr/sbin/sshd -D -e &
  PIDS="$PIDS $!"
  if [ -n "$SSH_PORT_OUT" ]; then
    bashio::log.info "SSH is on: log in as '${SSH_USER}' on port ${SSH_PORT_OUT}"
  else
    bashio::log.warning "SSH is running, but no port is set for 22 in the Network section, so other devices can't reach it yet."
  fi
fi

# Web terminal: ttyd on localhost, reached only through nginx (login or ingress required)
if [ "$TERMINAL_ON" = "1" ]; then
  ( cd /root && TTYD=1 exec ttyd -i 127.0.0.1 -p 7681 -b /terminal --writable -t fontSize=15 \
      tmux -u new -A -s homeassistant zsh -l ) &
  PIDS="$PIDS $!"
  bashio::log.info "Web terminal ready (Terminal tab)"
fi

if [ "$SAMBA_ENABLED" = "1" ]; then
  nmbd --foreground --no-process-group &
  PIDS="$PIDS $!"
  smbd --foreground --no-process-group &
  PIDS="$PIDS $!"
fi

term() { kill $PIDS $WEB 2>/dev/null || true; }
trap term TERM INT

# The app listens on 8081 (localhost); nginx on 8080 adds the terminal in front of it
gunicorn --bind "127.0.0.1:8081" --workers 1 --threads 8 --timeout 3600 \
  --chdir /app main:app &
WEB=$!
nginx -c /terminal/nginx.conf -g 'daemon off;' &
PIDS="$PIDS $!"

wait -n $PIDS $WEB
term
wait
