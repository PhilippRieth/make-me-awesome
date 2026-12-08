#!/usr/bin/env bash
# make-me-awesome: turns a fresh Debian / Ubuntu / Kali box into something you are not ashamed to SSH into.
# https://github.com/PhilippRieth/make-me-awesome
#
# Asks everything up front, then does the work while you get coffee.
# Safe to re-run. Backs up what it touches. Logs everything.

# shellcheck disable=SC2034,SC2088,SC2329  # vars read via ${!name}; ~ expands in the inner bash; functions called inside the { } block
# Everything below sits inside one { } block. Bash parses the whole block before it
# runs a single line, so if a `curl | bash` download dies halfway, nothing runs at all.
{
set -Eeuo pipefail

APP="make-me-awesome"
MMA_VERSION="2.1.2"
INSTALL_ROOT="/opt/${APP}"
LOG="/var/log/${APP}.log"
BACKUP_DIR="/var/backups/${APP}/$(date +%Y%m%d-%H%M%S)"
NOTES="$(mktemp)"
export DEBIAN_FRONTEND=noninteractive

# ------------------------------------------------------------------ colours
if [[ -t 1 ]]; then
  RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[0;34m'
  PURPLE=$'\033[0;35m'; CYAN=$'\033[0;36m'; BOLD=$'\033[1m'; DIM=$'\033[2m'; NC=$'\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; BLUE=''; PURPLE=''; CYAN=''; BOLD=''; DIM=''; NC=''
fi

say()  { echo -e "${CYAN}[${APP}]${NC} $*"; }
ok()   { echo -e "${GREEN}[ok]${NC} $*"; }
warn() { echo -e "${YELLOW}[warn]${NC} $*"; }
die()  { echo -e "${RED}[dead]${NC} $*" >&2; exit 1; }
note() { echo "$*" >> "$NOTES"; }          # shown in the final summary
log()  { echo "[$(date +%T)] $*"; }        # inside steps, goes to the log file

trap 'die "Something exploded at line $LINENO ($BASH_COMMAND). Log: $LOG"' ERR
trap 'rm -f "$NOTES"' EXIT

# ------------------------------------------------------------------ defaults / args
D_GLOW=Y
D_HARDEN=Y
ASSUME_YES=false
DRY_RUN=false
PROFILE=""
TARGET_USER="${SUDO_USER:-${USER:-root}}"
SSH_PORT=22
SSH_SOURCES=()

usage() {
  cat <<EOF
${BOLD}${APP} v${MMA_VERSION}${NC}

Usage:
  sudo ./${APP}.sh [options]
  curl -fsSL https://github.com/PhilippRieth/${APP}/releases/latest/download/${APP}.sh | sudo bash
  curl -fsSL https://github.com/PhilippRieth/${APP}/releases/latest/download/${APP}.sh | sudo bash -s -- --yes --profile jumpbox

Options:
  -y, --yes               No questions, take the secure defaults (for automation)
  --profile NAME          server | jumpbox | pentest   (default: server)
  --user USER             The human who logs in (default: whoever ran sudo)
  --ssh-port PORT         SSH port (default: 22)
  --ssh-from CIDR         Allowed SSH source, repeatable. "any" = everywhere
  --glow-only             Just the shell glow-up, no security changes
  --harden-only           Just the hardening, leave the shell alone
  --dry-run               Ask the questions, show the plan, change nothing
  -h, --help              This. You are reading it. Well done.
EOF
  exit 0
}

while [[ $# -gt 0 ]]; do
  case $1 in
    -y|--yes)    ASSUME_YES=true; shift ;;
    --dry-run)   DRY_RUN=true; shift ;;
    --glow-only)    D_HARDEN=N; shift ;;
    --harden-only)  D_GLOW=N; shift ;;
    --profile)   PROFILE=$2; shift 2 ;;
    --user)      TARGET_USER=$2; shift 2 ;;
    --ssh-port)  SSH_PORT=$2; shift 2 ;;
    --ssh-from)  SSH_SOURCES+=("$2"); shift 2 ;;
    -h|--help)   usage ;;
    *)           die "Unknown option: $1. Try --help, it is free." ;;
  esac
done

# ------------------------------------------------------------------ generic helpers
backup() {
  local f
  for f in "$@"; do
    [[ -e $f ]] || continue
    mkdir -p "$BACKUP_DIR$(dirname "$f")"
    cp -a "$f" "$BACKUP_DIR$f"
  done
}

# write_file PATH [MODE] < content   (only rewrites when the content changed)
write_file() {
  local path=$1 mode=${2:-644} tmp
  tmp=$(mktemp)
  cat > "$tmp"
  if [[ -f $path ]] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"; chmod "$mode" "$path"; return 0
  fi
  backup "$path"
  install -D -m "$mode" "$tmp" "$path"
  rm -f "$tmp"
  log "wrote $path"
}

# set_kv FILE KEY VALUE   (space separated config like login.defs)
set_kv() {
  local f=$1 k=$2 v=$3
  if grep -qE "^[[:space:]]*${k}[[:space:]]" "$f"; then
    grep -qE "^${k} ${v}\$" "$f" && return 0
    backup "$f"; sed -ri "s|^[[:space:]]*${k}[[:space:]].*|${k} ${v}|" "$f"
  else
    backup "$f"; echo "${k} ${v}" >> "$f"
  fi
}

apt_install() {
  local opts=(-y -q --no-install-recommends -o Dpkg::Options::=--force-confold)
  apt-get install "${opts[@]}" "$@" && return 0
  local p
  for p in "$@"; do
    apt-get install "${opts[@]}" "$p" || note "Package '$p' does not exist on this distro. Skipped it, life goes on."
  done
}

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }
unit_exists()   { systemctl list-unit-files "$1" --no-legend 2>/dev/null | grep -q .; }

run_as_user() { sudo -u "$TARGET_USER" HOME="$TARGET_HOME" bash -lc "$*"; }

clone_or_update() {
  local repo=$1 dest=$2
  if [[ -d $dest/.git ]]; then
    git -C "$dest" pull -q --ff-only || note "Could not update $dest. Continuing because we are emotionally resilient."
  else
    git clone -q --depth=1 "$repo" "$dest"
  fi
}

# Keep only algorithms this OpenSSH build actually supports
filter_supported() {
  local type=$1 avail a out=()
  shift
  avail=$(ssh -Q "$type" 2>/dev/null || true)
  for a in "$@"; do grep -qx -- "$a" <<<"$avail" && out+=("$a"); done
  (IFS=,; echo "${out[*]}")
}

# IPv4 helpers, pure bash so we do not need python on minimal images
is_ipv4()  { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
ip2int()   { local IFS=. a b c d; read -r a b c d <<<"$1"; echo $(( (a<<24) + (b<<16) + (c<<8) + d )); }
is_private() { [[ $1 =~ ^10\. || $1 =~ ^192\.168\. || $1 =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]]; }
valid_source() {
  local s=$1 ip m
  [[ $s == any ]] && return 0
  [[ $s =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ && $s == *:* ]] && return 0   # IPv6, trust the human
  ip=${s%/*}; m=32; [[ $s == */* ]] && m=${s#*/}
  is_ipv4 "$ip" && [[ $m =~ ^[0-9]+$ ]] && (( m <= 32 ))
}
in_cidr() {
  local ip=$1 src=$2 net m mask
  [[ $src == any ]] && return 0
  is_ipv4 "$ip" || return 1
  net=${src%/*}; m=32; [[ $src == */* ]] && m=${src#*/}
  is_ipv4 "$net" || return 1
  mask=$(( m == 0 ? 0 : (0xFFFFFFFF << (32 - m)) & 0xFFFFFFFF ))
  (( ($(ip2int "$ip") & mask) == ($(ip2int "$net") & mask) ))
}

# Find the SSH client IP even under sudo or curl | bash, by walking up the process tree
detect_client_ip() {
  local pid=$$ v
  while [[ -n $pid && $pid -gt 1 ]]; do
    v=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | grep -m1 '^SSH_CLIENT=' || true)
    if [[ -n $v ]]; then v=${v#SSH_CLIENT=}; echo "${v%% *}"; return 0; fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ' || true)
  done
}

# ------------------------------------------------------------------ question helpers
INTERACTIVE=false
if ! $ASSUME_YES && { : </dev/tty; } 2>/dev/null; then INTERACTIVE=true; fi

section() { $INTERACTIVE && echo -e "\n${PURPLE}${BOLD}== $* ==${NC}"; return 0; }

# ask_yn VAR "question" Y|N ["hint"]
ask_yn() {
  local -n _ref=$1
  local q=$2 def=$3 hint=${4:-} ans prompt
  if ! $INTERACTIVE; then _ref=$def; return 0; fi
  [[ -n $hint ]] && echo -e "  ${DIM}${hint}${NC}"
  [[ $def == Y ]] && prompt="[Y/n]" || prompt="[y/N]"
  while true; do
    read -r -p "  ${BOLD}?${NC} ${q} ${prompt} " ans </dev/tty || ans=""
    ans=${ans:-$def}
    case ${ans,,} in
      y|yes) _ref=Y; return 0 ;;
      n|no)  _ref=N; return 0 ;;
      *)     echo "    It is a yes or no question. I believe in you." ;;
    esac
  done
}

# ask_val VAR "question" default validator_function ["hint"]
ask_val() {
  local -n _val=$1
  local q=$2 def=$3 check=$4 hint=${5:-} ans
  if ! $INTERACTIVE; then _val=$def; return 0; fi
  [[ -n $hint ]] && echo -e "  ${DIM}${hint}${NC}"
  while true; do
    read -r -p "  ${BOLD}?${NC} ${q} [${def}] " ans </dev/tty || ans=""
    ans=${ans:-$def}
    if $check "$ans"; then _val=$ans; return 0; fi
    echo "    '${ans}' is not a valid answer. Try again, I have all day."
  done
}

valid_port()    { [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }
valid_time()    { [[ $1 =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; }
valid_profile() { [[ $1 =~ ^[123]$ ]]; }
valid_user()    { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ && $1 != root ]]; }
valid_sources() { local s; for s in $1; do valid_source "$s" || return 1; done; }

on() { [[ ${!1} == Y ]]; }

# ------------------------------------------------------------------ preflight
[[ $EUID -eq 0 ]] || die "Run me as root. Yes, power corrupts. sudo me anyway."
command -v apt-get >/dev/null || die "This script expects apt-get. This is Debian/Ubuntu/Kali territory, not interpretive dance."
# shellcheck disable=SC1091
. /etc/os-release
[[ $ID == debian || $ID == ubuntu || $ID == kali || ${ID_LIKE:-} == *debian* ]] || die "Unsupported distro: $ID. Bring a Debian derivative."

touch "$LOG"; chmod 600 "$LOG"
echo "===== ${APP} v${MMA_VERSION} run $(date -Is) =====" >> "$LOG"

VIRT=$(systemd-detect-virt 2>/dev/null || true)
CLIENT_IP=$(detect_client_ip || true)
HAS_GUI=false
if [[ $(systemctl get-default 2>/dev/null) == graphical.target ]]; then HAS_GUI=true; fi

# ------------------------------------------------------------------ banner
clear 2>/dev/null || true
cat <<EOF
${PURPLE}${BOLD}
   __  __       _
  |  \/  | __ _| | _____   _ __ ___   ___    __ ___      _____  ___  ___  _ __ ___   ___
  | |\/| |/ _\` | |/ / _ \ | '_ \` _ \ / _ \  / _\` \ \ /\ / / _ \/ __|/ _ \| '_ \` _ \ / _ \\
  | |  | | (_| |   <  __/ | | | | | |  __/ | (_| |\ V  V /  __/\__ \ (_) | | | | | |  __/
  |_|  |_|\__,_|_|\_\___| |_| |_| |_|\___|  \__,_| \_/\_/ \___||___/\___/|_| |_| |_|\___|
${NC}
  ${DIM}v${MMA_VERSION}. Fresh installs are spiritually unfinished. Let us fix that.${NC}

  ${BOLD}Distro${NC}    ${PRETTY_NAME}
  ${BOLD}Hardware${NC}  ${VIRT:-bare metal, how retro}
  ${BOLD}User${NC}      ${TARGET_USER}
  ${BOLD}You from${NC}  ${CLIENT_IP:-console, or I could not tell}
  ${BOLD}Desktop${NC}   $($HAS_GUI && echo "yes, a GUI is booting" || echo "no, as nature intended")
EOF

if $INTERACTIVE; then
  echo -e "\n  I will ask everything now. Then you lean back while I do the work."
  echo -e "  ${DIM}Defaults are the secure option. Mashing Enter is a valid strategy.${NC}"
else
  echo -e "\n  ${YELLOW}Non-interactive mode.${NC} Taking the secure defaults. Hope you read the README."
fi

# ------------------------------------------------------------------ the wizard
for v in C_SHELL C_HARDEN C_SSH C_FWD C_UFW C_F2B C_UPDATES C_AUTOREBOOT C_SYSCTL C_USB C_GUI C_REMOVE C_COMPILERS C_LOCKROOT C_AUDIT C_INTEGRITY C_LYNIS C_REBOOT_NOW GO; do printf -v "$v" N; done
SRC_INPUT=""

section "What are we doing today?"
ask_yn C_SHELL "Shell glow-up (zsh, Powerlevel10k, Oh My Tmux, fzf, the good CLI tools)?" "$D_GLOW" \
  "Because typing full paths is peasant work."
ask_yn C_HARDEN "Security hardening (SSH, firewall, updates, kernel, audit logging)?" "$D_HARDEN" \
  "Say no for a pretty terminal without any of the lockdown."
on C_SHELL || on C_HARDEN || { say "Nothing to do. Bold strategy."; exit 0; }

ADMIN_USER=$TARGET_USER
CREATE_USER=N
if on C_HARDEN; then
  section "What is this box?"
  PROFILE_NUM=1
  case ${PROFILE,,} in jumpbox|jump|bastion) PROFILE_NUM=2 ;; pentest|kali) PROFILE_NUM=3 ;; esac
  [[ -z $PROFILE && $ID == kali ]] && PROFILE_NUM=3
  if $INTERACTIVE; then
    echo "    1) Server        a normal server that should be boring and safe"
    echo "    2) Jump box      admins SSH through it to reach other things"
    echo "    3) Pentest box   needs to listen, pivot and generally misbehave"
  fi
  ask_val PROFILE_NUM "Pick one" "$PROFILE_NUM" valid_profile
  case $PROFILE_NUM in 1) PROFILE=server ;; 2) PROFILE=jumpbox ;; 3) PROFILE=pentest ;; esac

  # Profile driven defaults: secure unless the profile would break with them
  D_REBOOT=Y; D_FWD=N; D_USB=Y; D_GUI=Y; D_REMOVE=Y; D_COMPILERS=Y; D_INTEGRITY=Y
  case $PROFILE in
    jumpbox) D_FWD=Y ;;
    pentest) D_REBOOT=N; D_FWD=Y; D_USB=N; D_GUI=N; D_REMOVE=N; D_COMPILERS=N; D_INTEGRITY=N ;;
  esac


  section "SSH"
  ask_yn C_SSH "Harden SSH (keys only, modern crypto, no root login)?" Y
  if on C_SSH; then
    if [[ $ADMIN_USER == root ]]; then
      if $INTERACTIVE; then
        echo -e "  ${YELLOW}You are root. Root is about to lose SSH access, so you need a normal admin user.${NC}"
        ask_val ADMIN_USER "Admin username (created if missing, gets root's SSH keys)" "admin" valid_user
        id "$ADMIN_USER" &>/dev/null || CREATE_USER=Y
      else
        note "Running as root with no --user. Root keeps key-only SSH access (prohibit-password) so you do not get locked out."
      fi
    fi
    ask_val SSH_PORT "SSH port" "$SSH_PORT" valid_port "Changing it mostly reduces log noise. Real security comes from keys."

    DEF_SRC="any"
    if [[ ${#SSH_SOURCES[@]} -gt 0 ]]; then
      DEF_SRC="${SSH_SOURCES[*]}"
    elif [[ -n $CLIENT_IP ]] && is_ipv4 "$CLIENT_IP" && is_private "$CLIENT_IP"; then
      DEF_SRC="${CLIENT_IP%.*}.0/24"
    fi
    while true; do
      ask_val SRC_INPUT "Allow SSH from (space separated CIDRs, or 'any')" "$DEF_SRC" valid_sources \
        "Defaulted to the network you are connecting from. Public VPS on a home IP? Use 'any', fail2ban has your back."
      read -r -a SSH_SOURCES <<<"$SRC_INPUT"
      LOCKED_OUT=true
      if [[ -z $CLIENT_IP ]] || ! is_ipv4 "$CLIENT_IP"; then LOCKED_OUT=false; fi
      for s in "${SSH_SOURCES[@]}"; do in_cidr "$CLIENT_IP" "$s" && LOCKED_OUT=false; done
      if $LOCKED_OUT; then
        echo -e "  ${RED}Your own IP ($CLIENT_IP) is not in that list. That is a lockout, not a security control.${NC}"
        $INTERACTIVE || die "Refusing to lock you out in non-interactive mode. Pass --ssh-from that includes $CLIENT_IP."
        continue
      fi
      break
    done

    ask_yn C_FWD "Allow SSH port forwarding (ProxyJump, tunnels, pivots)?" "$D_FWD" \
      "Jump boxes and pentest boxes need this. Normal servers do not."
  fi

  # SSH key sanity check, so we never disable passwords on a box with no keys
  KEY_USER=$ADMIN_USER; [[ $CREATE_USER == Y ]] && KEY_USER=root
  KEY_HOME=$(getent passwd "$KEY_USER" | cut -d: -f6 || true)
  AUTH_KEYS="${KEY_HOME}/.ssh/authorized_keys"
  HAS_KEY=false; ONLY_ED25519=false
  if [[ -s $AUTH_KEYS ]] && grep -qE '^(ssh-|ecdsa-|sk-)' "$AUTH_KEYS"; then
    HAS_KEY=true
    grep -E '^(ssh-|ecdsa-|sk-)' "$AUTH_KEYS" | grep -qvE '^(sk-)?ssh-ed25519 ' || ONLY_ED25519=true
  fi
  if on C_SSH && ! $HAS_KEY; then
    echo -e "  ${YELLOW}No SSH key found in ${AUTH_KEYS}.${NC}"
    echo -e "  ${DIM}I will harden everything else but leave password login ON. Add a key and re-run me.${NC}"
  fi

  section "Firewall"
  ask_yn C_UFW "Enable UFW (deny all inbound except SSH)?" Y \
    "$([[ $PROFILE == pentest ]] && echo 'Pentest box: you will need ufw allow <port> for listeners and reverse shells.' || echo 'Only the SSH sources above get in.')"
  ask_yn C_F2B "Install fail2ban for SSH brute force?" Y

  section "Updates"
  ask_yn C_UPDATES "Automatic security updates?" Y "Tiny robot janitor that patches things while you sleep."
  C_AUTOREBOOT=N; REBOOT_TIME="03:30"
  if on C_UPDATES; then
    ask_yn C_AUTOREBOOT "Reboot automatically when an update needs it?" "$D_REBOOT" \
      "Kernel patches do nothing until a reboot. Say no if a 3am reboot would ruin someone's engagement."
    on C_AUTOREBOOT && ask_val REBOOT_TIME "Reboot time (24h, local)" "$REBOOT_TIME" valid_time
  fi

  section "System hardening"
  ask_yn C_SYSCTL "Kernel and network hardening (sysctl, unused protocols off)?" Y
  ask_yn C_USB "Block USB storage devices?" "$D_USB" "Stops the 'found this USB in the car park' plan."
  C_GUI=N
  $HAS_GUI && ask_yn C_GUI "Stop booting the desktop (console only, re-enable any time)?" "$D_GUI" \
    "A GUI on a server is a lot of attack surface for some nice fonts."
  ask_yn C_REMOVE "Remove insecure leftovers (telnet, rsh, tftp, kdeconnect, avahi, cups)?" "$D_REMOVE"
  ask_yn C_COMPILERS "Restrict compilers to root only?" "$D_COMPILERS" "Makes compiling a local exploit slightly more annoying."
  ask_yn C_LOCKROOT "Lock the root password (sudo only)?" Y

  section "Logging and detection"
  ask_yn C_AUDIT "Audit logging (every command users run, config changes)?" Y
  ask_yn C_INTEGRITY "File integrity and rootkit checks (AIDE + rkhunter)?" "$D_INTEGRITY" \
    "Daily checks. Builds a baseline, which takes a few minutes."
  ask_yn C_LYNIS "Run a Lynis audit at the end and show the score?" Y "Adds about 3 to 5 minutes. Worth it for the bragging rights."

  section "Almost there"
  ask_yn C_REBOOT_NOW "Reboot automatically when finished?" N \
    "Default is no on purpose. Test a NEW SSH login first. Rebooting into a broken config is how legends are made, and not the good kind."
fi

# ------------------------------------------------------------------ confirmation
tick() { on "$1" && echo -e "  ${GREEN}✔${NC} $2" || echo -e "  ${DIM}·  $2 (skipped)${NC}"; }
echo -e "\n${BOLD}Here is the plan ($(on C_HARDEN && echo "${PROFILE} profile" || echo "glow-up only, no hardening")):${NC}"
tick C_SHELL "Shell glow-up for ${ADMIN_USER}"
if on C_HARDEN; then
  tick C_SSH "SSH hardening on port ${SSH_PORT}, from: ${SSH_SOURCES[*]:-any}$(on C_FWD && echo ', forwarding allowed')"
  [[ $CREATE_USER == Y ]] && echo -e "  ${GREEN}✔${NC} Create admin user ${ADMIN_USER} with root's SSH keys"
  tick C_UFW "UFW firewall"
  tick C_F2B "fail2ban"
  tick C_UPDATES "Automatic security updates$(on C_AUTOREBOOT && echo ", reboot at ${REBOOT_TIME}")"
  tick C_SYSCTL "Kernel and network hardening"
  tick C_USB "Block USB storage"
  $HAS_GUI && tick C_GUI "Boot to console instead of desktop"
  tick C_REMOVE "Remove insecure packages and services"
  tick C_COMPILERS "Compilers root only"
  tick C_LOCKROOT "Lock root password"
  tick C_AUDIT "Audit and process accounting"
  tick C_INTEGRITY "AIDE + rkhunter"
  tick C_LYNIS "Lynis audit"
  tick C_REBOOT_NOW "Reboot at the end"
fi

if $DRY_RUN; then
  say "Dry run. That was the plan. Nothing was changed, your server remains blissfully unaware."
  exit 0
fi

if $INTERACTIVE; then
  echo
  ask_yn GO "Make it awesome?" Y
  on GO || { say "Fine. Nothing changed. Your server remains spiritually unfinished."; exit 0; }
fi

# ------------------------------------------------------------------ steps (each runs in a subshell, output to log)
step_packages() {
  apt-get update -q
  apt-get -y -q -o Dpkg::Options::=--force-confold full-upgrade
  local p=(ca-certificates curl git wget gnupg lsb-release sudo openssh-server chrony locales)
  on C_SHELL     && p+=(tmux zsh vim nano htop btop jq ripgrep fd-find tree unzip rsync net-tools dnsutils bash-completion less man-db ncdu)
  on C_UFW       && p+=(ufw)
  on C_F2B       && p+=(fail2ban python3-systemd)
  on C_UPDATES   && p+=(unattended-upgrades apt-listchanges needrestart)
  on C_SYSCTL    && p+=(apparmor apparmor-utils libpam-tmpdir libpam-pwquality debsums apt-show-versions)
  on C_AUDIT     && p+=(auditd acct sysstat)
  on C_INTEGRITY && p+=(aide aide-common rkhunter)
  on C_LYNIS     && p+=(lynis)
  case $VIRT in
    vmware)    p+=(open-vm-tools) ;;
    kvm|qemu)  p+=(qemu-guest-agent) ;;
    microsoft) p+=(hyperv-daemons) ;;
  esac
  apt_install "${p[@]}"

  # Fix the classic "perl: warning: Setting locale failed"
  if locale 2>&1 | grep -q 'Cannot set'; then
    sed -i 's/^# *en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen
    locale-gen >/dev/null && update-locale LANG=en_US.UTF-8
  fi
  for u in open-vm-tools qemu-guest-agent; do
    unit_exists "$u.service" && systemctl enable --now "$u" >/dev/null 2>&1 || true
  done
}

step_shell() {
  mkdir -p "$INSTALL_ROOT"
  clone_or_update "https://github.com/gpakosz/.tmux.git" "$INSTALL_ROOT/oh-my-tmux"
  run_as_user "mkdir -p ~/.config/tmux && ln -sf '$INSTALL_ROOT/oh-my-tmux/.tmux.conf' ~/.config/tmux/tmux.conf"
  [[ -f $TARGET_HOME/.config/tmux/tmux.conf.local ]] || run_as_user "cp '$INSTALL_ROOT/oh-my-tmux/.tmux.conf.local' ~/.config/tmux/tmux.conf.local"

  # Plain git clone instead of piping Oh My Zsh's installer into a shell. Practise what we preach.
  clone_or_update "https://github.com/ohmyzsh/ohmyzsh.git" "$TARGET_HOME/.oh-my-zsh"
  local zc="$TARGET_HOME/.oh-my-zsh/custom"
  mkdir -p "$zc/plugins" "$zc/themes"
  clone_or_update "https://github.com/zsh-users/zsh-syntax-highlighting.git" "$zc/plugins/zsh-syntax-highlighting"
  clone_or_update "https://github.com/zsh-users/zsh-autosuggestions.git" "$zc/plugins/zsh-autosuggestions"
  clone_or_update "https://github.com/romkatv/powerlevel10k.git" "$zc/themes/powerlevel10k"
  chown -R "$TARGET_USER:" "$TARGET_HOME/.oh-my-zsh"

  local rc="$TARGET_HOME/.zshrc"
  backup "$rc"
  # A .zshrc that never loads Oh My Zsh (missing, a distro default, fzf's one-liner) gets the template.
  # Otherwise the theme and plugin lines below are set and nothing ever reads them.
  if ! grep -qs 'oh-my-zsh.sh' "$rc"; then
    [[ -f $rc ]] && note "Replaced ~/.zshrc with the Oh My Zsh template so the theme actually loads. Old one: $BACKUP_DIR$rc"
    cp "$TARGET_HOME/.oh-my-zsh/templates/zshrc.zsh-template" "$rc"
  fi
  if grep -q '^ZSH_THEME=' "$rc"; then
    sed -i 's|^ZSH_THEME=.*|ZSH_THEME="powerlevel10k/powerlevel10k"|' "$rc"
  else
    sed -i '1i ZSH_THEME="powerlevel10k/powerlevel10k"' "$rc"
  fi
  if grep -q '^plugins=' "$rc"; then
    sed -i 's/^plugins=.*/plugins=(git sudo history fzf zsh-autosuggestions zsh-syntax-highlighting)/' "$rc"
  else
    printf '\nplugins=(git sudo history fzf zsh-autosuggestions zsh-syntax-highlighting)\n' >> "$rc"
  fi
  grep -q 'source ~/.p10k.zsh' "$rc" || printf '\n# Powerlevel10k runs its wizard on first launch.\n[[ ! -f ~/.p10k.zsh ]] || source ~/.p10k.zsh\n' >> "$rc"
  chown "$TARGET_USER:" "$rc"

  # After .zshrc exists, so fzf appends its line to the real one instead of creating a stub
  clone_or_update "https://github.com/junegunn/fzf.git" "$TARGET_HOME/.fzf"
  chown -R "$TARGET_USER:" "$TARGET_HOME/.fzf"
  run_as_user "~/.fzf/install --all --no-bash --no-fish >/dev/null"

  local zsh_bin; zsh_bin=$(command -v zsh)
  grep -qx "$zsh_bin" /etc/shells || echo "$zsh_bin" >> /etc/shells
  chsh -s "$zsh_bin" "$TARGET_USER" || note "Could not change shell to zsh. The shell gods were moody."
}

step_users() {
  if [[ $CREATE_USER == Y ]]; then
    useradd -m -s /bin/bash "$ADMIN_USER"
    install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "/home/$ADMIN_USER/.ssh"
    install -m 600 -o "$ADMIN_USER" -g "$ADMIN_USER" /root/.ssh/authorized_keys "/home/$ADMIN_USER/.ssh/authorized_keys"
    note "Created $ADMIN_USER with root's SSH keys. Give it a password for sudo: passwd $ADMIN_USER"
  fi
  getent group sshusers >/dev/null || groupadd sshusers
  [[ $ADMIN_USER != root ]] && usermod -aG sshusers,sudo "$ADMIN_USER"
  [[ $ADMIN_USER == root ]] && usermod -aG sshusers root
  # Anyone else who already logs in with a key keeps working
  local u h
  while IFS=: read -r u _ _ _ _ h _; do
    [[ -s $h/.ssh/authorized_keys ]] || continue
    id -nG "$u" | grep -qw sshusers && continue
    usermod -aG sshusers "$u"
    note "Added existing key user '$u' to sshusers so they are not locked out."
  done < <(getent passwd | awk -F: '$3>=1000 && $3<65534')
  return 0
}

step_ssh() {
  systemctl enable ssh >/dev/null 2>&1 || true
  [[ -f /etc/ssh/ssh_host_ed25519_key ]] || ssh-keygen -q -t ed25519 -N "" -f /etc/ssh/ssh_host_ed25519_key

  local banner="Authorised access only. All activity is logged and monitored. Disconnect now if you are not authorised."
  echo "$banner" | write_file /etc/issue
  echo "$banner" | write_file /etc/issue.net

  local kex ciphers macs pubkeys fwd=no pw=no root_login=no
  kex=$(filter_supported kex mlkem768x25519-sha256 sntrup761x25519-sha512 sntrup761x25519-sha512@openssh.com curve25519-sha256 curve25519-sha256@libssh.org)
  ciphers=$(filter_supported cipher chacha20-poly1305@openssh.com aes256-gcm@openssh.com aes128-gcm@openssh.com)
  macs=$(filter_supported mac hmac-sha2-512-etm@openssh.com hmac-sha2-256-etm@openssh.com)
  if $ONLY_ED25519; then
    pubkeys=$(filter_supported key-sig ssh-ed25519 sk-ssh-ed25519@openssh.com)
  else
    pubkeys=$(filter_supported key-sig ssh-ed25519 sk-ssh-ed25519@openssh.com ecdsa-sha2-nistp256 rsa-sha2-512 rsa-sha2-256)
  fi
  # Lockout guard: every key type that logs in today must still be accepted after this
  local t sig
  if $HAS_KEY; then
    while read -r t; do
      sig=$t; [[ $t == ssh-rsa ]] && sig=rsa-sha2-256   # RSA keys sign with SHA-2 names
      [[ ",$pubkeys," == *",$sig,"* ]] && continue
      echo "Refusing: the $t key in $AUTH_KEYS would be locked out (accepted: $pubkeys)"
      return 1
    done < <(grep -oE '^(ssh-|ecdsa-|sk-)[^ ]+' "$AUTH_KEYS" | sort -u)
  fi
  if on C_FWD; then [[ $PROFILE == pentest ]] && fwd=yes || fwd=local; fi
  $HAS_KEY || pw=yes
  [[ $ADMIN_USER == root ]] && root_login=prohibit-password

  rm -f /etc/ssh/sshd_config.d/99-make-me-awesome-hardening.conf   # v1 file, sorted last so it lost to cloud-init
  write_file /etc/ssh/sshd_config.d/00-make-me-awesome.conf 600 <<EOF
# Managed by make-me-awesome. Bring keys, not vibes.
# Named 00- because sshd uses the FIRST value it sees, and cloud-init loves 50-.
Port $SSH_PORT
HostKey /etc/ssh/ssh_host_ed25519_key
PermitRootLogin $root_login
PubkeyAuthentication yes
PasswordAuthentication $pw
KbdInteractiveAuthentication no
PermitEmptyPasswords no
UsePAM yes
AllowGroups sshusers
MaxAuthTries 3
MaxSessions 2
MaxStartups 10:30:60
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
TCPKeepAlive no
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding $fwd
AllowStreamLocalForwarding no
GatewayPorts no
PermitTunnel no
PermitUserEnvironment no
Compression no
UseDNS no
LogLevel VERBOSE
Banner /etc/issue.net
KexAlgorithms $kex
Ciphers $ciphers
MACs $macs
HostKeyAlgorithms $(filter_supported key-sig ssh-ed25519)
PubkeyAcceptedAlgorithms $pubkeys
EOF
  chmod 600 /etc/ssh/sshd_config

  if ! sshd -t; then
    if [[ -f $BACKUP_DIR/etc/ssh/sshd_config.d/00-make-me-awesome.conf ]]; then
      cp -a "$BACKUP_DIR/etc/ssh/sshd_config.d/00-make-me-awesome.conf" /etc/ssh/sshd_config.d/
    else
      rm -f /etc/ssh/sshd_config.d/00-make-me-awesome.conf
    fi
    echo "sshd -t failed, previous config restored"
    return 1
  fi
  # Ubuntu socket activation ignores Port in sshd_config
  if [[ $SSH_PORT != 22 ]] && systemctl is-enabled ssh.socket &>/dev/null; then
    systemctl disable --now ssh.socket
    systemctl enable ssh.service
  fi
  systemctl restart ssh
  $HAS_KEY || note "Password SSH login is still ON because no key was found. Add a key, then re-run me."
}

step_firewall() {
  ufw default deny incoming  >/dev/null
  ufw default allow outgoing >/dev/null
  ufw default deny routed    >/dev/null
  local s
  if [[ ${#SSH_SOURCES[@]} -eq 0 ]]; then SSH_SOURCES=(any); fi
  for s in "${SSH_SOURCES[@]}"; do
    if [[ $s == any ]]; then
      ufw limit "$SSH_PORT/tcp" comment 'ssh' >/dev/null
    else
      ufw limit proto tcp from "$s" to any port "$SSH_PORT" comment 'ssh' >/dev/null
    fi
  done
  ufw logging medium >/dev/null
  ufw --force enable
  if [[ ! " ${SSH_SOURCES[*]} " =~ " any " ]] && ufw status | grep -qE "^${SSH_PORT}(/tcp)?( \(v6\))? +(ALLOW|LIMIT)( IN)? +Anywhere"; then
    note "An older SSH rule open to Anywhere still exists. Review it: ufw status numbered"
  fi
}

step_fail2ban() {
  write_file /etc/fail2ban/jail.d/10-make-me-awesome.local <<EOF
# Managed by make-me-awesome
[DEFAULT]
backend = systemd
bantime = 1h
bantime.increment = true
bantime.maxtime = 1w
findtime = 10m
maxretry = 3
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled = true
port = $SSH_PORT
EOF
  systemctl enable fail2ban >/dev/null 2>&1
  systemctl restart fail2ban
}

step_updates() {
  write_file /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  local reboot=false; on C_AUTOREBOOT && reboot=true
  write_file /etc/apt/apt.conf.d/52make-me-awesome <<EOF
// Managed by make-me-awesome
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Automatic-Reboot "$reboot";
Unattended-Upgrade::Automatic-Reboot-Time "$REBOOT_TIME";
Unattended-Upgrade::SyslogEnable "true";
EOF
  write_file /etc/needrestart/conf.d/50-make-me-awesome.conf <<'EOF'
$nrconf{restart} = 'a';
EOF
  systemctl enable --now unattended-upgrades apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1
}

step_kernel() {
  local ptrace=2 fwd_lines="net.ipv4.ip_forward = 0
net.ipv4.conf.all.forwarding = 0"
  if [[ $PROFILE == pentest ]]; then ptrace=1; fwd_lines="# forwarding left alone: pentest box, pivots need it"; fi
  write_file /etc/sysctl.d/99-make-me-awesome.conf <<EOF
# Managed by make-me-awesome
$fwd_lines
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
kernel.yama.ptrace_scope = $ptrace
kernel.kexec_load_disabled = 1
kernel.sysrq = 0
kernel.core_uses_pid = 1
dev.tty.ldisc_autoload = 0
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
fs.suid_dumpable = 0
EOF
  sysctl -q -p /etc/sysctl.d/99-make-me-awesome.conf || note "Some sysctl keys are not supported by this kernel. The rest applied."

  {
    echo "# Managed by make-me-awesome"
    for m in dccp sctp rds tipc firewire-core firewire-ohci; do echo "install $m /bin/false"; done
    if on C_USB; then echo "install usb-storage /bin/false"; fi
  } | write_file /etc/modprobe.d/make-me-awesome.conf

  # Accounts, umask, timeouts, core dumps, sudo
  set_kv /etc/login.defs UMASK 027
  set_kv /etc/login.defs FAILLOG_ENAB yes
  set_kv /etc/login.defs SHA_CRYPT_MIN_ROUNDS 5000
  set_kv /etc/login.defs SHA_CRYPT_MAX_ROUNDS 10000
  if [[ $PROFILE == pentest ]]; then
    printf '# Managed by make-me-awesome\numask 027\n' | write_file /etc/profile.d/99-make-me-awesome.sh
  else
    printf '# Managed by make-me-awesome\nTMOUT=900\nreadonly TMOUT\nexport TMOUT\numask 027\n' | write_file /etc/profile.d/99-make-me-awesome.sh
  fi
  printf '* soft core 0\n* hard core 0\n' | write_file /etc/security/limits.d/10-make-me-awesome.conf
  printf '[Coredump]\nStorage=none\nProcessSizeMax=0\n' | write_file /etc/systemd/coredump.conf.d/make-me-awesome.conf
  write_file /etc/sudoers.d/99-make-me-awesome 440 <<'EOF'
# Managed by make-me-awesome
Defaults use_pty
Defaults logfile="/var/log/sudo.log"
Defaults timestamp_timeout=5
Defaults passwd_tries=3
EOF
  visudo -cf /etc/sudoers.d/99-make-me-awesome >/dev/null || { rm -f /etc/sudoers.d/99-make-me-awesome; return 1; }

  chmod 750 /etc/sudoers.d
  [[ -f /etc/crontab ]] && chmod 600 /etc/crontab   # genericcloud images ship without cron
  local d
  for d in /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.weekly /etc/cron.monthly; do
    [[ -d $d ]] && chmod 700 "$d"
  done
  return 0
}

step_services() {
  local u units=(avahi-daemon.socket avahi-daemon.service cups.socket cups.service cups-browsed.service)
  [[ $PROFILE != pentest ]] && units+=(bluetooth.service ModemManager.service)
  for u in "${units[@]}"; do
    unit_exists "$u" || continue
    systemctl disable --now "$u" >/dev/null 2>&1 || true
    systemctl mask "$u" >/dev/null 2>&1 || true
  done
  local p purge=()
  for p in telnet rsh-client rsh-redone-client talk xinetd nis tftp tftp-hpa kdeconnect; do
    pkg_installed "$p" && purge+=("$p")
  done
  [[ ${#purge[@]} -gt 0 ]] && apt-get -y -q purge "${purge[@]}"
  pkill -f kdeconnectd 2>/dev/null || true
  # Never purge other packages' leftover configs ("rc" state): purging docker.io runs its
  # postrm, which deletes /var/lib/docker even when docker-ce is the engine in use.
  return 0
}

step_gui() {
  systemctl set-default multi-user.target
  note "Desktop no longer starts at boot. Want it back? systemctl set-default graphical.target"
}

step_compilers() {
  local c
  for c in /usr/bin/gcc* /usr/bin/cc /usr/bin/x86_64-linux-gnu-gcc* /usr/bin/as /usr/bin/x86_64-linux-gnu-as; do
    [[ -e $c ]] && chmod o-rx "$(readlink -f "$c")"
  done
  return 0
}

step_lockroot() {
  [[ $ADMIN_USER == root ]] && { note "Root password NOT locked: root is your only admin. Create a user and re-run."; return 0; }
  # A user with a password, or passwordless sudo (cloud-init images), can still get root once it is locked
  if [[ $(passwd -S "$ADMIN_USER" | awk '{print $2}') == P ]] || sudo -l -U "$ADMIN_USER" 2>/dev/null | grep -q 'NOPASSWD: *ALL$'; then
    passwd -S root | awk '{print $2}' | grep -q '^L' || passwd -l root
  else
    note "Root password NOT locked: $ADMIN_USER has no password, so sudo would not work. Run: passwd $ADMIN_USER, then re-run me."
  fi
}

step_audit() {
  printf '[Journal]\nStorage=persistent\nSystemMaxUse=1G\n' | write_file /etc/systemd/journald.conf.d/make-me-awesome.conf
  systemctl restart systemd-journald
  write_file /etc/audit/rules.d/50-make-me-awesome.rules 640 <<'EOF'
## Managed by make-me-awesome
-w /etc/passwd -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/gshadow -p wa -k identity
-w /etc/sudoers -p wa -k sudoers
-w /etc/sudoers.d/ -p wa -k sudoers
-w /etc/ssh/sshd_config -p wa -k sshd
-w /etc/ssh/sshd_config.d/ -p wa -k sshd
-w /var/log/sudo.log -p wa -k sudo_log
-a always,exit -F arch=b64 -S execve -F auid>=1000 -F auid!=unset -k user_cmds
EOF
  systemctl enable --now auditd >/dev/null 2>&1
  augenrules --load >/dev/null 2>&1 || note "Audit rules load on next reboot."
  [[ -f /etc/default/sysstat ]] && sed -i 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat
  systemctl enable --now sysstat >/dev/null 2>&1 || true
  systemctl enable --now acct >/dev/null 2>&1 || true
}

step_integrity() {
  if [[ -f /etc/default/rkhunter ]]; then
    sed -i -e 's/^CRON_DAILY_RUN=.*/CRON_DAILY_RUN="true"/' -e 's/^APT_AUTOGEN=.*/APT_AUTOGEN="true"/' /etc/default/rkhunter
  fi
  rkhunter --propupd -q || true
  if [[ -f /var/lib/aide/aide.db ]]; then
    echo "AIDE baseline already exists, leaving it alone"
  else
    aideinit -y -f
  fi
}

step_lynis() {
  lynis audit system --quick --no-colors
}

# ------------------------------------------------------------------ runner
FAILED=()
FRAMES=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
# Rough guesses on a small VM with decent internet. Anything not listed is under a minute.
declare -A ETA=([step_packages]="3-10 min" [step_shell]="1-2 min" [step_services]="1-2 min"
                [step_integrity]="5-15 min" [step_lynis]="1-3 min")

elapsed() { local d=$((SECONDS - $1)); (( d < 60 )) && echo "${d}s" || echo "$((d / 60))m$((d % 60))s"; }

run_step() {
  local desc=$1 fn=$2 critical=${3:-false} pid rc=0 i=0 t0=$SECONDS cols last eta
  eta=${ETA[$fn]:-"<1 min"}
  echo -e "\n===== $desc =====" >> "$LOG"
  (
    set -Eeuo pipefail
    trap 'echo "!! failed at line $LINENO: $BASH_COMMAND" >&2' ERR
    "$fn"
  ) >> "$LOG" 2>&1 &
  pid=$!
  if [[ -t 1 ]]; then
    cols=$(tput cols 2>/dev/null || echo 80)
    # Two lines: spinner + timer, then (dimmed) whatever the step last wrote to the log
    while kill -0 "$pid" 2>/dev/null; do
      last=$(tail -n 1 "$LOG" 2>/dev/null | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' | LC_ALL=C tr -cd '[:print:]')
      printf '\r  %s%s%s %s %s[%s, usually %s]%s\033[K\n      %s%s%s\033[K\033[1A' \
        "$CYAN" "${FRAMES[i++ % ${#FRAMES[@]}]}" "$NC" "$desc" "$DIM" "$(elapsed "$t0")" "$eta" "$NC" \
        "$DIM" "${last:0:cols-8}" "$NC"
      sleep 0.2
    done
  fi
  wait "$pid" || rc=$?
  if (( rc == 0 )); then
    printf '\r  %s✔%s %s %s[%s]%s\033[K\n\033[K' "$GREEN" "$NC" "$desc" "$DIM" "$(elapsed "$t0")" "$NC"
  else
    printf '\r  %s✘%s %s %s[%s]%s\033[K\n\033[K' "$RED" "$NC" "$desc" "$DIM" "$(elapsed "$t0")" "$NC"
    tail -n 4 "$LOG" | sed "s/^/      ${DIM}/;s/\$/${NC}/"
    $critical && die "That one was important, so I am stopping before I make things worse. Full log: $LOG"
    FAILED+=("$desc")
  fi
}

TARGET_USER=$ADMIN_USER
[[ $CREATE_USER == Y ]] || TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
[[ $CREATE_USER == Y ]] && TARGET_HOME="/home/$TARGET_USER"
mkdir -p "$BACKUP_DIR"
START=$SECONDS

echo -e "\n${BOLD}Lean back. I am making things secure.${NC} ${DIM}(log: $LOG, backups: $BACKUP_DIR)${NC}\n"

run_step "Updating everything and installing tools" step_packages true
on C_SSH         && run_step "Sorting out users and the sshusers group" step_users true
on C_SHELL       && run_step "Shell glow-up (zsh, p10k, tmux, fzf)" step_shell
on C_SSH         && run_step "Hardening SSH" step_ssh true
on C_UFW         && run_step "Raising the firewall" step_firewall true
on C_F2B         && run_step "Deploying fail2ban" step_fail2ban
on C_UPDATES     && run_step "Hiring the tiny robot janitor (auto updates)" step_updates
on C_SYSCTL      && run_step "Hardening kernel, accounts and permissions" step_kernel
on C_REMOVE      && run_step "Evicting insecure packages and services" step_services
on C_GUI         && run_step "Turning off the desktop at boot" step_gui
on C_COMPILERS   && run_step "Locking compilers to root" step_compilers
on C_AUDIT       && run_step "Turning on audit logging" step_audit
on C_INTEGRITY   && run_step "Building the AIDE baseline (go get coffee)" step_integrity
on C_LOCKROOT    && run_step "Locking the root password" step_lockroot
on C_LYNIS       && run_step "Running Lynis (grading my own homework)" step_lynis

# ------------------------------------------------------------------ the end
ELAPSED=$(( SECONDS - START ))
cat <<EOF

${PURPLE}${BOLD}========================================================================
 ${APP} finished in $((ELAPSED / 60))m $((ELAPSED % 60))s. Your box is now considerably less cursed.
========================================================================${NC}
EOF

if on C_LYNIS && [[ -f /var/log/lynis-report.dat ]]; then
  SCORE=$(grep -oP '^hardening_index=\K[0-9]+' /var/log/lynis-report.dat || true)
  [[ -n $SCORE ]] && echo -e "\n  ${BOLD}Lynis hardening index: ${GREEN}${SCORE}${NC}  ${DIM}(details: /var/log/lynis-report.dat)${NC}"
fi

if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo -e "\n${RED}${BOLD}Things that did not go to plan:${NC}"
  printf '  - %s\n' "${FAILED[@]}"
  echo -e "  ${DIM}Details in $LOG${NC}"
fi

if [[ -s $NOTES ]]; then
  echo -e "\n${YELLOW}${BOLD}Read these, they matter:${NC}"
  sed 's/^/  - /' "$NOTES"
fi

cat <<EOF

${BOLD}Before you do anything else:${NC}
  1. Open a ${BOLD}new${NC} SSH session and check you can log in and sudo.
     Seriously. Do not YOLO your only session.
     ${GREEN}ssh -p ${SSH_PORT} ${ADMIN_USER}@<this box>${NC}
  2. Reboot to load the module blacklist and audit rules.
  3. Start zsh with ${GREEN}exec zsh${NC}, configure the prompt with ${GREEN}p10k configure${NC}.

${DIM}Optional extra credit: GRUB password (grub-mkpasswd-pbkdf2), remote syslog, MFA on SSH.${NC}
EOF

if on C_REBOOT_NOW; then
  echo -e "\n${YELLOW}Rebooting in 15 seconds. Ctrl+C if you changed your mind.${NC}"
  sleep 15
  systemctl reboot
fi
exit
}
