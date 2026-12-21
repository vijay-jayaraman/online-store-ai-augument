#!/usr/bin/env bash
# Provision and secure the staging VPS (M3-01). Run as root on Ubuntu 24.04 or 26.04 LTS.
# Safe to re-run: every step checks before it changes anything. See deploy/vps/README.md.
#
#   bash setup-staging-vps.sh setup <public-key-file|"ssh-ed25519 AAAA... comment">
#   bash setup-staging-vps.sh lockdown   # only after `ssh deploy@<server>` works with the key
#   bash setup-staging-vps.sh check      # read-only report for verification
#
# setup:    UTC timezone, security updates, `deploy` user with the SSH key, ufw (SSH/80/443 only),
#           fail2ban for sshd, unattended security upgrades, and a 2 GB swap file.
# lockdown: SSH key login only, as `deploy` only (no root login, no passwords).
#
# Options (environment variables):
#   SSH_PORT=10064             SSH port to allow in ufw, in addition to the port(s) sshd is
#                              configured with (detected automatically). Needed only when sshd
#                              listens on a port that `sshd -T` does not report.
#   EXTRA_SSH_USERS="name ..." other users who may still log in over SSH after lockdown
#                              (key only). Default: none, only `deploy`.
#
# On a NAT VPS the provider forwards a public port (for example 10064) to the server's sshd
# port (usually 22); ufw must allow the port sshd listens on inside the server.
# No server address, key, or password is stored in this file.
set -euo pipefail

readonly DEPLOY_USER=deploy
readonly EXTRA_SSH_USERS=${EXTRA_SSH_USERS:-}
readonly SWAP_FILE=/swapfile
readonly SWAP_SIZE=2G
readonly SSHD_DROPIN=/etc/ssh/sshd_config.d/00-hardening.conf
readonly SUPPORTED_UBUNTU="24.04 26.04"

log() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*" >&2; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
}

require_root() {
  [[ $EUID -eq 0 ]] || die "run as root (or with sudo)"
}

# The TCP port(s) SSH must be reachable on inside the server: the Port values sshd is configured
# with, plus SSH_PORT if given. One per line, sorted.
ssh_ports() {
  local ports
  ports=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }')
  if [[ -n ${SSH_PORT:-} ]]; then
    if ! [[ $SSH_PORT =~ ^[0-9]+$ ]] || ((SSH_PORT < 1 || SSH_PORT > 65535)); then
      die "SSH_PORT must be a port number, got '$SSH_PORT'"
    fi
    ports+=$'\n'$SSH_PORT
  fi
  ports=$(printf '%s\n' "$ports" | grep -E '^[0-9]+$' | sort -un)
  [[ -n $ports ]] || die "could not find the SSH port; pass it with SSH_PORT=<port>"
  printf '%s\n' "$ports"
}

# Users other than root and deploy who can log in (a real shell and a home directory with an
# SSH key or a password), so lockdown can say whose SSH access it removes.
other_login_users() {
  local name shell home
  while IFS=: read -r name _ uid _ _ home shell; do
    ((uid >= 1000 && uid < 65534)) || continue
    [[ $name == "$DEPLOY_USER" ]] && continue
    [[ $shell == */nologin || $shell == */false ]] && continue
    [[ " $EXTRA_SSH_USERS " == *" $name "* ]] && continue
    printf '%s\n' "$name"
  done < <(getent passwd)
}

check_os() {
  # shellcheck disable=SC1091 # provided by the OS
  . /etc/os-release
  [[ ${ID:-} == ubuntu ]] || die "expected Ubuntu, found ${PRETTY_NAME:-unknown}"
  [[ " $SUPPORTED_UBUNTU " == *" ${VERSION_ID:-} "* ]] ||
    die "expected Ubuntu ${SUPPORTED_UBUNTU// / or }, found ${PRETTY_NAME:-unknown}"
  info "OS: $PRETTY_NAME"
}

check_size() {
  local cpus mem_mb
  cpus=$(nproc)
  mem_mb=$(awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo)
  info "CPUs: $cpus, RAM: ${mem_mb} MB"
  ((cpus >= 2)) || warn "fewer than 2 vCPUs; the issue asks for at least 2"
  # 4 GB plans usually report a little less than 4096 MB.
  ((mem_mb >= 3500)) || warn "less than 4 GB RAM; the issue asks for at least 4 GB"
}

# Reads the public key from a file path or from the argument itself, and validates it.
read_public_key() {
  local source=${1:-} key
  [[ -n $source ]] || die "pass the deploy user's public key (file path or key text)"
  if [[ -f $source ]]; then key=$(<"$source"); else key=$source; fi
  key=$(printf '%s' "$key" | tr -d '\r' | head -n 1)
  [[ $key =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com)\  ]] ||
    die "that does not look like an SSH public key (use the .pub file, not the private key)"
  ssh-keygen -l -f <(printf '%s\n' "$key") >/dev/null 2>&1 || die "ssh-keygen rejected the public key"
  printf '%s\n' "$key"
}

set_timezone() {
  log "Timezone"
  case $(timedatectl show -p Timezone --value) in
    UTC | Etc/UTC) ;;
    *) timedatectl set-timezone UTC ;;
  esac
  info "$(timedatectl show -p Timezone --value)"
}

install_packages() {
  log "Security updates and packages"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get -y -q upgrade
  # python3-systemd lets fail2ban read sshd failures from the journal.
  apt-get -y -q install ufw fail2ban python3-systemd unattended-upgrades
}

create_deploy_user() {
  local key=$1 home ssh_dir keys
  log "User '$DEPLOY_USER'"
  if id "$DEPLOY_USER" >/dev/null 2>&1; then
    info "already exists"
  else
    adduser --disabled-password --gecos "" "$DEPLOY_USER"
  fi
  usermod -aG sudo "$DEPLOY_USER"

  home=$(getent passwd "$DEPLOY_USER" | cut -d: -f6)
  ssh_dir=$home/.ssh
  keys=$ssh_dir/authorized_keys
  install -d -m 700 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "$ssh_dir"
  touch "$keys"
  if grep -qxF "$key" "$keys"; then
    info "public key already authorized"
  else
    printf '%s\n' "$key" >>"$keys"
    info "public key added to $keys"
  fi
  chmod 600 "$keys"
  chown "$DEPLOY_USER:$DEPLOY_USER" "$keys"

  # The password is only for sudo: SSH never accepts passwords after `lockdown`.
  if passwd -S "$DEPLOY_USER" | awk '{ exit ($2 == "P") ? 0 : 1 }'; then
    info "sudo password already set"
  elif [[ -t 0 ]]; then
    info "Choose a password for '$DEPLOY_USER'. It is used only for sudo, never for SSH."
    passwd "$DEPLOY_USER"
  else
    warn "no terminal, so no sudo password was set. Run 'passwd $DEPLOY_USER' as root before lockdown."
  fi
}

configure_firewall() {
  local ports port
  ports=$(ssh_ports)
  log "Firewall (ufw): allow SSH ($(paste -sd, <<<"$ports")), 80, 443 only"
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  # Allow SSH before enabling, so the current session survives.
  while read -r port; do
    ufw allow "$port/tcp" comment 'SSH' >/dev/null
  done <<<"$ports"
  # An earlier run may have opened 22; close it when sshd does not listen there.
  if ! grep -qx 22 <<<"$ports" && grep -qE '^22/tcp\b' <<<"$(ufw status)"; then
    ufw delete allow 22/tcp >/dev/null
    info "removed the rule for 22/tcp (sshd does not listen on 22)"
  fi
  ufw allow 80/tcp comment 'HTTP' >/dev/null
  ufw allow 443/tcp comment 'HTTPS' >/dev/null
  ufw --force enable >/dev/null
  ufw status verbose | sed 's/^/    /'
}

configure_fail2ban() {
  log "fail2ban (sshd jail)"
  cat >/etc/fail2ban/jail.local <<'EOF'
# Managed by deploy/vps/setup-staging-vps.sh (M3-01).
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
backend = systemd
EOF
  systemctl enable --now fail2ban >/dev/null 2>&1
  systemctl restart fail2ban
  sleep 2
  fail2ban-client status sshd | sed 's/^/    /' || warn "fail2ban is not answering yet; run 'check' in a minute"
}

configure_unattended_upgrades() {
  log "Unattended security upgrades"
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  systemctl enable --now unattended-upgrades >/dev/null 2>&1
  info "unattended-upgrades: $(systemctl is-enabled unattended-upgrades)"
}

configure_swap() {
  log "Swap ($SWAP_SIZE)"
  if [[ -n $(swapon --show --noheadings) ]]; then
    info "swap already active:"
    swapon --show | sed 's/^/    /'
  else
    [[ -f $SWAP_FILE ]] || fallocate -l "$SWAP_SIZE" "$SWAP_FILE"
    chmod 600 "$SWAP_FILE"
    mkswap "$SWAP_FILE" >/dev/null
    swapon "$SWAP_FILE"
    info "swap enabled on $SWAP_FILE"
  fi
  if [[ -f $SWAP_FILE ]] && ! grep -qE "^$SWAP_FILE\s" /etc/fstab; then
    printf '%s none swap sw 0 0\n' "$SWAP_FILE" >>/etc/fstab
    info "added $SWAP_FILE to /etc/fstab"
  fi
  printf 'vm.swappiness=10\n' >/etc/sysctl.d/99-swappiness.conf
  sysctl -q -p /etc/sysctl.d/99-swappiness.conf
}

cmd_setup() {
  require_root
  log "Checks"
  check_os
  check_size
  local key
  key=$(read_public_key "${1:-}")
  set_timezone
  install_packages
  create_deploy_user "$key"
  configure_firewall
  configure_fail2ban
  configure_unattended_upgrades
  configure_swap

  log "Next step: test the key login BEFORE running lockdown"
  info "1. Keep this root session open."
  info "2. In a NEW terminal on your PC (not on this server):  ssh -p <public SSH port> $DEPLOY_USER@<server>"
  info "   It must log in with the key (only the key passphrase is asked, no account password)."
  info "   On a NAT VPS the public SSH port is the one your provider gave you (for example 10064)."
  info "3. There, run 'sudo -v' and enter the $DEPLOY_USER sudo password."
  info "4. Back in this root session:  bash $0 lockdown"
}

cmd_lockdown() {
  require_root
  local home keys
  home=$(getent passwd "$DEPLOY_USER" | cut -d: -f6) || die "user '$DEPLOY_USER' does not exist; run setup first"
  keys=$home/.ssh/authorized_keys
  [[ -s $keys ]] || die "$keys is missing or empty; run setup first"
  passwd -S "$DEPLOY_USER" | awk '{ exit ($2 == "P") ? 0 : 1 }' ||
    die "'$DEPLOY_USER' has no sudo password; run 'passwd $DEPLOY_USER' first, or you lose sudo"

  local user allowed=$DEPLOY_USER port ports others
  for user in $EXTRA_SSH_USERS; do
    id "$user" >/dev/null 2>&1 || die "EXTRA_SSH_USERS: user '$user' does not exist"
    allowed+=" $user"
  done

  # Never lock SSH down while the firewall would block it.
  local ufw_status
  ports=$(ssh_ports)
  ufw_status=$(ufw status)
  if grep -q '^Status: active' <<<"$ufw_status"; then
    while read -r port; do
      grep -qE "^$port/tcp\b.*ALLOW" <<<"$ufw_status" ||
        die "ufw does not allow the SSH port $port/tcp; run setup again (with SSH_PORT=$port if needed)"
    done <<<"$ports"
  fi

  others=$(other_login_users)
  if [[ -n $others ]]; then
    warn "these users will no longer be able to log in over SSH: $(paste -sd' ' <<<"$others")"
    warn "to keep one, run: EXTRA_SSH_USERS=\"<name>\" bash $0 lockdown (key login only)"
  fi

  log "SSH: key login only, allowed users: $allowed"
  # sshd uses the first value it reads, and Ubuntu includes sshd_config.d/* before the main file,
  # so the 00- prefix wins over cloud-init's 50-cloud-init.conf (PasswordAuthentication yes).
  cat >"$SSHD_DROPIN" <<EOF
# Managed by deploy/vps/setup-staging-vps.sh (M3-01).
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AllowUsers $allowed
EOF
  chmod 644 "$SSHD_DROPIN"
  if ! sshd -t; then
    rm -f "$SSHD_DROPIN"
    die "sshd rejected the configuration; nothing was changed"
  fi
  systemctl try-reload-or-restart ssh
  sshd -T | grep -Ei '^(permitrootlogin|passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication|allowusers) ' |
    sed 's/^/    /'
  info "Existing sessions stay open. Test from your PC (with your public SSH port):"
  info "  ssh -p <port> root@<server>     -> Permission denied (publickey)"
  info "  ssh -p <port> $DEPLOY_USER@<server>   -> logs in"
}

cmd_check() {
  require_root
  log "SSH (effective settings)"
  sshd -T | grep -Ei '^(port|permitrootlogin|passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication|allowusers) ' |
    sed 's/^/    /'
  log "Firewall"
  ufw status verbose | sed 's/^/    /'
  log "fail2ban"
  fail2ban-client status sshd | sed 's/^/    /' || warn "fail2ban sshd jail is not running"
  log "Unattended upgrades"
  info "unattended-upgrades: $(systemctl is-enabled unattended-upgrades 2>/dev/null || echo disabled)"
  sed 's/^/    /' /etc/apt/apt.conf.d/20auto-upgrades 2>/dev/null || warn "20auto-upgrades not found"
  log "Time and memory"
  info "Timezone: $(timedatectl show -p Timezone --value)"
  swapon --show | sed 's/^/    /'
  free -h | sed 's/^/    /'
  log "Listening TCP ports"
  ss -tlnH | awk '{ print "    " $4 }' | sort -u
}

case ${1:-} in
  setup) cmd_setup "${2:-}" ;;
  lockdown) cmd_lockdown ;;
  check) cmd_check ;;
  *) usage ;;
esac
