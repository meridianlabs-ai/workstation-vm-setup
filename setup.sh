#!/usr/bin/env bash
#
# setup.sh — Set up an Ubuntu or Fedora virtual machine for Meridian development.
#
# The local counterpart of the build that sets up Meridian's EC2 workstations:
# the same tools and guardrails, on a VM you make with MokaRig on your Mac. That
# build runs unattended as root at first boot; this one is run by you, in a
# terminal on the VM, and uses sudo where it needs to.
#
# Asks only what is personal or optional, all of it at the start, then runs
# without asking. Idempotent, so it's safe to re-run.
#
# Usage:
#   ./setup.sh          run the setup steps
#
set -euo pipefail

# uv, claude and codex install into ~/.local/bin, which a fresh login doesn't
# have on PATH until the folder exists. Later steps (and a re-run's "already
# installed" checks) need to find them.
export PATH="$HOME/.local/bin:$PATH"

# The distro this is running on: "ubuntu" or "fedora". Set by preflight. Most
# of this script is the same on both; where a step differs, it branches on this.
DISTRO=""

# Packages installed on Ubuntu, with apt: the EC2 build's list, one per line for
# easy diffs. Keep the two in step. bubblewrap is there for Codex's sandbox,
# earlyoom for the memory limits.
PACKAGES_UBUNTU=(
  bubblewrap
  build-essential
  ca-certificates
  curl
  docker-buildx
  docker-compose-v2
  docker.io
  earlyoom
  git
  git-lfs
  htop
  jq
  less
  python3
  python3-venv
  python3-yaml
  tmux
  unzip
  zip
)

# The same on Fedora, with dnf, under Fedora's names: gcc, gcc-c++ and make for
# build-essential; moby-engine and docker-cli for docker.io; python3 already
# has venv.
PACKAGES_FEDORA=(
  bubblewrap
  ca-certificates
  curl
  docker-buildx
  docker-cli
  docker-compose
  earlyoom
  gcc
  gcc-c++
  git
  git-lfs
  htop
  jq
  less
  make
  moby-engine
  python3
  python3-pyyaml
  tmux
  unzip
  zip
)

# Node.js major version, installed system-wide from NodeSource as on the EC2
# build (Ubuntu's own can lag current tooling). System-wide, not a per-shell
# version manager, so services that never read a shell's init find it too.
NODE_MAJOR=24

# The oldest releases this is meant for: on Ubuntu, the one the EC2 build runs.
MIN_UBUNTU="24.04"
MIN_FEDORA="43"

# Where the distro says what it is.
OS_RELEASE_FILE=/etc/os-release

# The Playwright MCP release registered with Claude, pinned as on the EC2
# workstations.
PLAYWRIGHT_MCP_VERSION="0.0.83"

# Orca: the release to install, and the port its server listens on (Orca's
# usual one). Without ORCA_VERSION in the environment, the latest release is
# installed, and an Orca that is already installed is left as it is; with it,
# that release is installed whatever is there. The Orca app on your Mac keeps
# itself up to date, so to move the VM along with it:
#   ORCA_VERSION=1.4.278 ./setup.sh
ORCA_VERSION="${ORCA_VERSION:-}"
ORCA_PORT=6768

# The sentinel proxy: Envoy in front of the model providers, with an
# inspect_sentinel sidecar running the secrets guard, which stops a request
# that carries a credential before it reaches the model. It is the Compose
# project in inspect_sentinel's examples, at an exact commit (a branch could
# move, and a later run would quietly start something else), the one the EC2
# workstations' shared proxy runs. To move to another commit:
#   SENTINEL_PROXY_COMMIT=<full sha> ./setup.sh
SENTINEL_PROXY_REPO="https://github.com/meridianlabs-ai/inspect_sentinel.git"
SENTINEL_PROXY_COMMIT="${SENTINEL_PROXY_COMMIT:-fca2f14ef9f03cef67ae144627778ede36541c8c}"
SENTINEL_PROXY_PATH="examples/secrets_guard_envoy"
SENTINEL_PROXY_DIR=/opt/sentinel-proxy
# Where the project's Envoy listens: this machine only.
SENTINEL_PROXY_URL="http://127.0.0.1:8080"

# 1 = run the sentinel proxy here and send model API traffic through it. Set
# by ask_questions.
WITH_SENTINEL_PROXY=0

# 1 = turn on the SSH server, so you can log in from your Mac's terminal or
# with VS Code's Remote-SSH. SSH_PUBLIC_KEY is the Mac's public key to let in,
# if you gave one. Both set by ask_questions.
WITH_SSH=0
SSH_PUBLIC_KEY=""

# Environment for every login (ENVIRONMENT_FILE) and for your systemd user
# services, such as Orca's agents (ENVIRONMENT_D). SYSTEM_ENV_CHANGED becomes 1
# when a run changes either: only new sessions, and after a reboot Orca, see it.
ENVIRONMENT_FILE=/etc/environment
ENVIRONMENT_D=/etc/environment.d
SYSTEM_ENV_CHANGED=0

# The optional tools, the two an EC2 workstation gets only when its "tools"
# setting lists them: 1 = install. Set by ask_questions.
WITH_PNPM=0
WITH_PLAYWRIGHT=0

# The folder under ~/ that holds your repos, which Codex may write in. Set by
# ask_questions.
REPOS_FOLDER=""

# The GitHub repos (owner/name) to clone into that folder, and one of your own
# whose setup.sh is run at the end, for whatever is personal to you (dotfiles,
# prompt, aliases). Set by ask_questions; either may be empty.
REPOS=()
PERSONAL_SETUP_REPO=""

# Your answers, kept so that a later run doesn't ask again: one key=value per
# line. Delete the file (or a line) to be asked again.
ANSWERS_FILE="$HOME/.config/workstation-vm-setup/answers"

# 1 once ask_questions has had to ask something.
ASKED=0

# Swap the VM should have in all, as on the EC2 build, and the free disk space
# that adding to it must leave.
SWAP_GB=16
SWAP_DISK_MARGIN_GB=10

# 1 = make Zsh your login shell, with oh-my-zsh. Set by ask_questions.
WITH_ZSH=0

# Your git identity, for the commits you and your agents make. Set by
# ask_questions; empty leaves git's as it is.
GIT_NAME=""
GIT_EMAIL=""

# Where your GitHub token is kept, readable only by you. git and gh read it
# from here each time, so replacing the file is all a new token takes.
GITHUB_TOKEN_FILE="$HOME/.config/github/token"

# Your shell's startup file, where add_shell_init writes. Set by
# configure_shell, from your login shell.
SHELL_RC="$HOME/.bashrc"

# --- helpers ----------------------------------------------------------------

# ACCENT/RESET: ANSI codes used to color banners and prompts (yellow, to signal
# "action needed"). Only populated when stderr is a terminal, so piped/logged
# output stays free of escape codes.
if [ -t 2 ]; then
  ACCENT=$'\033[33m'
  RESET=$'\033[0m'
else
  ACCENT=""
  RESET=""
fi

# log <message>: progress line on stderr, prefixed with [setup].
log() {
  printf '[setup] %s\n' "$*" >&2
}

# die <message>: report an error and stop.
die() {
  printf '[setup] error: %s\n' "$*" >&2
  STEP=""   # the message above says it all: on_exit adds nothing
  exit 1
}

# STEP is the step under way (banner sets it). on_exit runs whenever the script
# exits: it stops the sudo refresher started in preflight and, when a command
# failed, says in which step. `set -e` stops the script at a failed command but
# says nothing itself, which would leave you at a bare shell prompt.
STEP=""
SUDO_KEEPALIVE_PID=""
on_exit() {
  local status=$?
  [ -z "$SUDO_KEEPALIVE_PID" ] || kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
  if [ "$status" -ne 0 ] && [ -n "$STEP" ]; then
    printf '\n[setup] error: stopped during "%s" (exit status %s).\n' "$STEP" "$status" >&2
    printf '[setup] Once the cause is fixed, run this again: finished steps are skipped.\n' >&2
  fi
}
trap on_exit EXIT

# banner <title>: blank line + full-width rule + title, on stderr, in the accent
# color. Sets off each step so it's easy to spot in the scroll.
banner() {
  local width line
  STEP="$1"
  width=$(tput cols 2>/dev/null) || width=40
  [ -n "$width" ] || width=40
  line=$(printf '─%.0s' $(seq 1 "$width"))
  printf '\n' >&2
  printf '%s%s%s\n' "$ACCENT" "$line" "$RESET" >&2
  printf '%s%s%s\n' "$ACCENT" "$1" "$RESET" >&2
}

# boxed_notice <line>...: print the given lines inside a bold box on stderr,
# sized to the longest line. Used for the final reminder so it can't be missed.
boxed_notice() {
  local bold="" line width=0 rule pad
  if [ -t 2 ]; then bold=$'\033[1m'; fi
  for line in "$@"; do
    [ "${#line}" -gt "$width" ] && width=${#line}
  done
  rule=$(printf '═%.0s' $(seq 1 $((width + 2))))
  printf '\n' >&2
  printf '%s%s╔%s╗%s\n' "$bold" "$ACCENT" "$rule" "$RESET" >&2
  for line in "$@"; do
    pad=$((width - ${#line}))
    printf '%s%s║ %s%*s ║%s\n' "$bold" "$ACCENT" "$line" "$pad" "" "$RESET" >&2
  done
  printf '%s%s╚%s╝%s\n' "$bold" "$ACCENT" "$rule" "$RESET" >&2
  printf '\n' >&2
}

# have <command>: true if <command> is on PATH.
have() {
  command -v "$1" >/dev/null 2>&1
}

# pkg_installed <pkg>: true if the package is currently installed.
pkg_installed() {
  case "$DISTRO" in
    fedora) rpm -q "$1" >/dev/null 2>&1 ;;
    *) dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'ok installed' ;;
  esac
}

# pkg_version <pkg>: echo the installed package's version, without the distro's
# release suffix; nothing if it isn't installed.
pkg_version() {
  case "$DISTRO" in
    fedora) rpm -q --qf '%{VERSION}' "$1" 2>/dev/null || true ;;
    *) dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true ;;
  esac
}

# apt_get <args>...: apt-get as root, never stopping to ask a debconf question.
# The variable is passed through env because sudo drops the caller's environment.
# Ubuntu only.
apt_get() {
  sudo env DEBIAN_FRONTEND=noninteractive apt-get -q "$@"
}

# pkg_install <pkg or package file>...: install with the distro's package
# manager. Both leave alone whatever is already installed.
pkg_install() {
  case "$DISTRO" in
    fedora) sudo dnf install -y "$@" ;;
    *) apt_get install -y "$@" ;;
  esac
}

# firewall_allow <service or port/protocol>...: where firewalld is running
# (Fedora turns it on; Ubuntu doesn't ship it), let these in, now and after a
# reboot. Does nothing anywhere else. Adding what is already allowed is fine.
firewall_allow() {
  have firewall-cmd || return 0
  sudo firewall-cmd --state >/dev/null 2>&1 || return 0
  local item
  for item in "$@"; do
    case "$item" in
      */*) sudo firewall-cmd -q --permanent --add-port="$item" ;;
      *) sudo firewall-cmd -q --permanent --add-service="$item" ;;
    esac
  done
  sudo firewall-cmd -q --reload
}

# confirm <prompt>: ask a yes/no question, defaulting to Yes so ENTER proceeds.
# Only for what is optional (a tool not everyone wants); the baseline installs
# without asking. Reads the terminal (/dev/tty), not stdin, so it also works when this script
# is piped into bash. With no terminal at all, the answer is Yes.
confirm() {
  local prompt="$1" reply=""
  printf '%s%s [Y/n] %s' "$ACCENT" "$prompt" "$RESET" >&2
  if ! { read -r reply </dev/tty; } 2>/dev/null; then
    reply=""
    printf '\n' >&2   # no terminal, so no ENTER ended the prompt's line
  fi
  case "$reply" in
    [Nn] | [Nn][Oo]) return 1 ;;
    *) return 0 ;;
  esac
}

# ask_default <prompt> <varname> <default>: read a line from the terminal into
# the named variable; ENTER (or no terminal at all) takes <default>, which may
# be empty. This function's own variables are all named __ask_*: a local here
# with the caller's variable's name would take the answer and leave the
# caller's unset.
ask_default() {
  local __ask_prompt="$1" __ask_var="$2" __ask_default="$3" __ask_reply=""
  if [ -n "$__ask_default" ]; then
    printf '%s%s [%s]: %s' "$ACCENT" "$__ask_prompt" "$__ask_default" "$RESET" >&2
  else
    printf '%s%s: %s' "$ACCENT" "$__ask_prompt" "$RESET" >&2
  fi
  if ! { read -r __ask_reply </dev/tty; } 2>/dev/null; then
    __ask_reply=""
    printf '\n' >&2
  fi
  [ -n "$__ask_reply" ] || __ask_reply="$__ask_default"
  printf -v "$__ask_var" '%s' "$__ask_reply"
}

# ask_secret <prompt> <varname>: like ask_default with no default, but what is
# typed isn't shown. ENTER (or no terminal at all) gives an empty answer.
ask_secret() {
  local __ask_prompt="$1" __ask_var="$2" __ask_reply=""   # __ask_*: see ask_default
  printf '%s%s: %s' "$ACCENT" "$__ask_prompt" "$RESET" >&2
  { read -rs __ask_reply </dev/tty; } 2>/dev/null || __ask_reply=""
  printf '\n' >&2   # the ENTER wasn't echoed either
  printf -v "$__ask_var" '%s' "$__ask_reply"
}

# answer_get <key>: echo the answer an earlier run kept; false if there is none.
answer_get() {
  local line
  [ -f "$ANSWERS_FILE" ] || return 1
  line="$(grep -m1 "^$1=" "$ANSWERS_FILE")" || return 1
  printf '%s' "${line#*=}"
}

# answer_set <key> <value>: keep an answer for later runs, replacing any earlier one.
answer_set() {
  local key="$1" value="$2" tmp
  mkdir -p "$(dirname "$ANSWERS_FILE")"
  tmp="$(mktemp)"
  if [ -f "$ANSWERS_FILE" ]; then
    grep -v "^$key=" "$ANSWERS_FILE" >"$tmp" || true
  fi
  printf '%s=%s\n' "$key" "$value" >>"$tmp"
  mv "$tmp" "$ANSWERS_FILE"
}

# want <key> <prompt>: true if the answer to this yes/no question is yes. Asked
# only when no earlier run kept an answer; a No is kept too, and not asked again.
want() {
  local key="$1" prompt="$2" value
  if value="$(answer_get "$key")"; then
    [ "$value" = yes ]
    return
  fi
  ASKED=1
  if confirm "$prompt"; then
    answer_set "$key" yes
  else
    answer_set "$key" no
    return 1
  fi
}

# set_system_env <NAME> <value> <conf>: set NAME=value for every login and for
# your systemd user services, in a file of its own (<conf>) for the latter.
set_system_env() {
  local name="$1" value="$2" conf="$3" line tmp
  line="$name=$value"
  if ! grep -qxF "$line" "$ENVIRONMENT_FILE" 2>/dev/null; then
    tmp="$(mktemp)"
    grep -v "^$name=" "$ENVIRONMENT_FILE" >"$tmp" 2>/dev/null || true
    echo "$line" >>"$tmp"
    sudo install -m 0644 "$tmp" "$ENVIRONMENT_FILE"
    rm -f "$tmp"
    SYSTEM_ENV_CHANGED=1
  fi
  sudo install -d -m 0755 "$ENVIRONMENT_D"
  if [ "$(cat "$ENVIRONMENT_D/$conf" 2>/dev/null)" != "$line" ]; then
    echo "$line" | sudo tee "$ENVIRONMENT_D/$conf" >/dev/null
    SYSTEM_ENV_CHANGED=1
  fi
}

# unset_system_env <NAME> <conf>: undo set_system_env. <conf> is the sign that
# the setting is this script's: without it, a NAME you set yourself is left.
unset_system_env() {
  local name="$1" conf="$2" tmp
  [ -e "$ENVIRONMENT_D/$conf" ] || return 0
  if grep -q "^$name=" "$ENVIRONMENT_FILE" 2>/dev/null; then
    tmp="$(mktemp)"
    grep -v "^$name=" "$ENVIRONMENT_FILE" >"$tmp" || true
    sudo install -m 0644 "$tmp" "$ENVIRONMENT_FILE"
    rm -f "$tmp"
  fi
  sudo rm -f "$ENVIRONMENT_D/$conf"
  SYSTEM_ENV_CHANGED=1
}

# valid_public_key <text>: true if it has the shape of an SSH public key (the
# contents of a .pub file): a key type, the key, and perhaps a comment.
valid_public_key() {
  printf '%s' "$1" | grep -Eq \
    '^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) [A-Za-z0-9+/=]+( .*)?$'
}

# has_authorized_key: true if an SSH key is already let in to your account.
has_authorized_key() {
  grep -qE '^(ssh-|ecdsa-|sk-)' "$HOME/.ssh/authorized_keys" 2>/dev/null
}

# repo_slug <text>: echo the owner/name of a GitHub repo given as owner/name, an
# https://github.com/ URL or the git@github.com: form; false for anything else.
repo_slug() {
  local repo="$1"
  repo="${repo#https://github.com/}"
  repo="${repo#git@github.com:}"
  repo="${repo%/}"
  repo="${repo%.git}"
  printf '%s' "$repo" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$' || return 1
  printf '%s' "$repo"
}

# clone_repo <owner/name> <dest>: clone a GitHub repo over HTTPS (with your
# token, through git's credential helper), unless a checkout is already there.
# Never stops to ask for a username: without access, it fails.
clone_repo() {
  local slug="$1" dest="$2"
  if [ -d "$dest/.git" ]; then
    log "$slug already cloned at $dest; skipping."
    return 0
  fi
  if [ -e "$dest" ]; then
    log "WARNING: $dest exists but isn't a git checkout; not cloning $slug."
    return 0
  fi
  log "cloning $slug into $dest..."
  GIT_TERMINAL_PROMPT=0 git clone -q "https://github.com/$slug.git" "$dest"
}

# login_shell: echo your login shell's path, from the password database.
login_shell() {
  getent passwd "$(id -un)" | cut -d: -f7
}

# add_shell_init <tag> <line>...: append a marker-delimited block of lines to
# your shell's startup file ($SHELL_RC). Idempotent by <tag>, which also says
# what each block is for.
add_shell_init() {
  local tag="$1"; shift
  if [ -f "$SHELL_RC" ] && grep -qF "workstation-vm-setup: $tag" "$SHELL_RC"; then
    log "$tag already in $SHELL_RC; skipping."
    return 0
  fi
  log "adding $tag to $SHELL_RC..."
  {
    printf '\n# >>> workstation-vm-setup: %s >>>\n' "$tag"
    printf '%s\n' "$@"
    printf '# <<< workstation-vm-setup: %s <<<\n' "$tag"
  } >>"$SHELL_RC"
}

# github_login <token>: ask GitHub whose token this is, and echo that login.
# Returns 2 if GitHub rejects the token, 3 if it couldn't be asked (offline, no
# python3). python3, which every Ubuntu has, so this works before anything is
# installed; the token goes in the environment, not on a command line, where
# other processes could read it.
github_login() {
  have python3 || return 3
  GITHUB_TOKEN_TO_CHECK="$1" python3 - <<'PY'
import json, os, sys, urllib.error, urllib.request

request = urllib.request.Request(
    "https://api.github.com/user",
    headers={
        "Authorization": "Bearer " + os.environ["GITHUB_TOKEN_TO_CHECK"],
        "Accept": "application/vnd.github+json",
        "User-Agent": "workstation-vm-setup",
    },
)
try:
    with urllib.request.urlopen(request, timeout=15) as response:
        print(json.load(response)["login"])
except urllib.error.HTTPError as error:
    sys.exit(2 if error.code == 401 else 3)
except Exception:
    sys.exit(3)
PY
}

# valid_folder <name>: true for a single plain folder name (letters, digits,
# dot, dash, underscore; not hidden), the rule the EC2 build's layout uses.
valid_folder() {
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9_][A-Za-z0-9._-]*$'
}

# --- steps ------------------------------------------------------------------

# preflight: stop early on anything this script isn't written for, and get
# sudo's password prompt out of the way before the long steps.
preflight() {
  [ "$(uname -s)" = Linux ] || die "this sets up a Linux VM; run it inside the VM, not on your Mac."
  [ "$(id -u)" -ne 0 ] || die "run this as your own user, not root (it uses sudo where it needs to)."
  have sudo || die "sudo is not installed."

  local id="" version=""
  if [ -r "$OS_RELEASE_FILE" ]; then
    # In a subshell, so os-release's variables don't leak into this script.
    # shellcheck disable=SC1090
    id="$(. "$OS_RELEASE_FILE" && printf '%s' "${ID:-}")"
    # shellcheck disable=SC1090
    version="$(. "$OS_RELEASE_FILE" && printf '%s' "${VERSION_ID:-}")"
  fi
  local name min
  case "$id" in
    ubuntu) DISTRO=ubuntu name=Ubuntu min="$MIN_UBUNTU" ;;
    fedora) DISTRO=fedora name=Fedora min="$MIN_FEDORA" ;;
    *) die "this is written for Ubuntu and Fedora (found '${id:-unknown}')." ;;
  esac
  if [ "$(printf '%s\n' "$min" "$version" | sort -V | head -n1)" != "$min" ]; then
    die "$name $version is older than $min, the oldest release this supports."
  fi

  log "$name $version on $(uname -m), as $(id -un)."
  # Once an earlier run has set up passwordless sudo there is nothing to ask;
  # `sudo -v` would ask all the same.
  if ! sudo -n true 2>/dev/null; then
    log "some steps need root: sudo will ask for your password."
    sudo -v
  fi
  # sudo forgets the password after a few minutes, less than the installs take.
  # Refresh it in the background until this script exits, so nothing stops
  # halfway to ask again.
  ( while sudo -n -v 2>/dev/null; do sleep 60; done ) &
  SUDO_KEEPALIVE_PID=$!
}

# ask_questions: everything this script asks, in one place at the start, so the
# rest runs unattended. Only what is optional or personal is asked; the baseline
# installs without asking. Nothing is asked twice: answers are kept
# ($ANSWERS_FILE), and what is already installed or set needs no answer.
ask_questions() {
  banner "A Few Questions"
  local reply="" item slug list=""

  if have pnpm || want pnpm "Install pnpm (through Node's Corepack)?"; then
    WITH_PNPM=1
  fi

  if pkg_installed google-chrome-stable \
    || want playwright "Install Google Chrome and the Playwright MCP for Claude?"; then
    WITH_PLAYWRIGHT=1
  fi

  if [ "$(basename "$(login_shell)")" != zsh ] \
    && want zsh "Use Zsh with oh-my-zsh as your login shell? (Zsh is the Mac's default)"; then
    WITH_ZSH=1
  fi

  if want sentinel-proxy "Run a sentinel proxy here, and send Claude and OpenAI API traffic through it? (it stops requests that carry credentials)"; then
    WITH_SENTINEL_PROXY=1
  fi

  if want ssh "Turn on SSH, to log in from your Mac's terminal or VS Code?"; then
    WITH_SSH=1
    # Asked once, and only while no key is let in: the key itself is kept in
    # ~/.ssh/authorized_keys, the answers file only notes that you were asked.
    if ! has_authorized_key && ! answer_get ssh-key >/dev/null; then
      ASKED=1
      printf '\nSSH here takes keys, not passwords. On your Mac, copy your public key with\n' >&2
      printf '  %spbcopy < ~/.ssh/id_ed25519.pub%s\n' "$ACCENT" "$RESET" >&2
      printf '(if there is none, make one first with: ssh-keygen -t ed25519) and paste it here.\n' >&2
      while :; do
        ask_default "Your Mac's public SSH key (ENTER to add one later)" SSH_PUBLIC_KEY ""
        [ -z "$SSH_PUBLIC_KEY" ] && break
        valid_public_key "$SSH_PUBLIC_KEY" && break
        log "that isn't a public key: paste the one line of the .pub file (it starts ssh-ed25519 or ssh-rsa)."
      done
      if [ -n "$SSH_PUBLIC_KEY" ]; then answer_set ssh-key given; else answer_set ssh-key none; fi
    fi
  fi

  if ! REPOS_FOLDER="$(answer_get repos-folder)" || ! valid_folder "$REPOS_FOLDER"; then
    ASKED=1
    while :; do
      ask_default "Folder under ~/ for your repos" REPOS_FOLDER Work
      valid_folder "$REPOS_FOLDER" && break
      log "a single folder name, please (letters, digits, dot, dash, underscore)."
    done
    answer_set repos-folder "$REPOS_FOLDER"
  fi

  # Repos to clone. Asked once: after that, clone what you need yourself.
  if ! list="$(answer_get repos)"; then
    ASKED=1
    while :; do
      ask_default "GitHub repos to clone into ~/$REPOS_FOLDER (owner/name, spaces between; ENTER for none)" reply ""
      list=""
      # read -a, not word splitting, so a * in the answer is never expanded.
      local items=()
      read -ra items <<<"$reply"
      for item in "${items[@]}"; do
        if slug="$(repo_slug "$item")"; then
          list="${list:+$list }$slug"
        else
          log "not a GitHub repo: $item (give owner/name)."
          continue 2
        fi
      done
      break
    done
    answer_set repos "$list"
  fi
  read -ra REPOS <<<"$list"

  # A repo of your own to set up what is personal: cloned too, and its setup.sh
  # run at the end of every run.
  if ! PERSONAL_SETUP_REPO="$(answer_get personal-setup-repo)"; then
    ASKED=1
    while :; do
      ask_default "A repo of yours whose setup.sh to run at the end (owner/name; ENTER for none)" reply ""
      PERSONAL_SETUP_REPO=""
      [ -z "$reply" ] && break
      if PERSONAL_SETUP_REPO="$(repo_slug "$reply")"; then break; fi
      log "not a GitHub repo: $reply (give owner/name)."
    done
    answer_set personal-setup-repo "$PERSONAL_SETUP_REPO"
  fi

  # Your git identity, asked for only while git has none.
  local cur_name="" cur_email=""
  if have git; then
    cur_name="$(git config --global user.name || true)"
    cur_email="$(git config --global user.email || true)"
  fi
  if [ -z "$cur_name" ]; then
    ASKED=1
    ask_default "Your name, for git commits" GIT_NAME ""
  fi
  if [ -z "$cur_email" ]; then
    ASKED=1
    ask_default "Your email, for git commits" GIT_EMAIL ""
  fi

  # GitHub access is a fine-grained token, not an SSH key or a gh login: it
  # reaches only the repos you pick, so that is all an agent here can reach.
  if [ ! -s "$GITHUB_TOKEN_FILE" ]; then
    ASKED=1
    local token login status
    printf '\nGitHub access here is a fine-grained personal access token. Make one at\n' >&2
    printf '  %shttps://github.com/settings/personal-access-tokens/new%s\n' "$ACCENT" "$RESET" >&2
    printf 'for only the repositories you will work on in this VM, with read and write\n' >&2
    printf 'access to Contents and Pull requests. What you paste is not shown.\n' >&2
    while :; do
      ask_secret "Fine-grained GitHub token (ENTER to set it up later)" token
      if [ -z "$token" ]; then
        log "no token: GitHub access is left for later (run this again to add one)."
        break
      fi
      status=0
      login="$(github_login "$token")" || status=$?
      if [ "$status" -eq 2 ]; then
        log "GitHub rejected that token. Paste it again, or ENTER to set it up later."
        continue
      fi
      mkdir -p "$(dirname "$GITHUB_TOKEN_FILE")"
      chmod 700 "$(dirname "$GITHUB_TOKEN_FILE")"
      ( umask 077 && printf '%s\n' "$token" >"$GITHUB_TOKEN_FILE" )
      if [ "$status" -eq 0 ]; then
        log "that token works: it is $login's. Saved to $GITHUB_TOKEN_FILE."
      else
        log "couldn't reach GitHub to check the token; saved to $GITHUB_TOKEN_FILE as it is."
      fi
      break
    done
  fi

  if [ "$ASKED" = 1 ]; then
    log "that's everything: the rest runs without asking."
  else
    log "nothing to ask: it's all been answered by an earlier run."
  fi
}

# configure_sudo: passwordless sudo for you, as on the EC2 workstations. The
# docker group is root-equivalent already, so a password protected nothing and
# only stopped agents at a prompt nobody was there to answer. The rule is
# checked with visudo before it is installed: a bad file in sudoers.d would
# lock sudo itself.
configure_sudo() {
  banner "Configure sudo"
  local file=/etc/sudoers.d/90-workstation-owner tmp visudo
  if sudo test -f "$file"; then
    log "passwordless sudo already set up; skipping."
    return 0
  fi
  # Ubuntu 26.04's sudo is sudo-rs, whose checker may go by another name.
  visudo="$(PATH="$PATH:/usr/sbin:/sbin" command -v visudo visudo-rs visudo.ws 2>/dev/null | head -n1)" || true
  if [ -z "$visudo" ]; then
    log "WARNING: no visudo to check the rule with; leaving sudo as it is."
    return 0
  fi
  tmp="$(mktemp)"
  printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$(id -un)" >"$tmp"
  if sudo "$visudo" -c -f "$tmp" >/dev/null 2>&1; then
    sudo install -m 0440 -o root -g root "$tmp" "$file"
    log "passwordless sudo set up for $(id -un)."
  else
    log "WARNING: $visudo rejected the rule; leaving sudo as it is."
  fi
  rm -f "$tmp"
}

# refresh_packages: refresh the package index. On Ubuntu, first make apt wait
# for the dpkg lock rather than fail: unattended-upgrades and the desktop's
# updater take the lock on their own schedule, and an install that loses the
# race would stop this script. dnf waits for its lock by itself.
refresh_packages() {
  banner "Refresh Package Index"
  if [ "$DISTRO" = fedora ]; then
    log "refreshing the dnf package index..."
    sudo dnf makecache --refresh
    return 0
  fi
  echo 'DPkg::Lock::Timeout "600";' \
    | sudo tee /etc/apt/apt.conf.d/90workstation-lock-timeout >/dev/null
  log "refreshing the apt package index..."
  apt_get update
}

# upgrade_packages: start from a fully patched system, as the EC2 build does.
# Stays within the current release. On Ubuntu, unattended-upgrades keeps it
# patched afterwards; Fedora leaves updating to you.
upgrade_packages() {
  banner "Upgrade Packages"
  if [ "$DISTRO" = fedora ]; then
    log "upgrading packages (dnf upgrade)..."
    sudo dnf upgrade -y
    return 0
  fi
  log "upgrading packages (apt-get full-upgrade)..."
  # Keep any config file already on the machine over a package's new one.
  apt_get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade
}

# install_packages: the distro's package list. Both package managers leave
# alone whatever is already installed.
install_packages() {
  banner "Install Packages"
  if [ "$DISTRO" = fedora ]; then
    log "installing ${#PACKAGES_FEDORA[@]} packages..."
    sudo dnf install -y "${PACKAGES_FEDORA[@]}"
    # Ubuntu's docker.io starts Docker as it installs; Fedora's doesn't.
    sudo systemctl enable --now docker.service
  else
    log "installing ${#PACKAGES_UBUNTU[@]} packages..."
    apt_get install -y --no-install-recommends "${PACKAGES_UBUNTU[@]}"
  fi
  log "packages installed."
}

# swap_shortfall_gb <swap now, in kB>: echo how many whole GB of swap to add to
# reach SWAP_GB in all; 0 when there is enough already. A small shortfall (the
# kernel reports a little under a file's size) doesn't count.
swap_shortfall_gb() {
  local have_kb="$1" target_kb=$((SWAP_GB * 1024 * 1024)) slack_kb=$((512 * 1024))
  if [ "$have_kb" -ge $((target_kb - slack_kb)) ]; then
    echo 0
  else
    echo $(((target_kb - have_kb + 1024 * 1024 - 1) / (1024 * 1024)))
  fi
}

# configure_swap: bring swap up to SWAP_GB in all, so a memory spike is absorbed
# rather than fatal. Ubuntu's installer usually makes a small swap file of its
# own; /swapfile adds the difference. Skipped, with a warning, where a swap
# file can't safely be made: a root filesystem other than ext4, or a disk
# without the room.
configure_swap() {
  local have_kb add_gb fstype avail_kb
  if [ ! -f /swapfile ]; then
    have_kb="$(awk '/^SwapTotal:/ { print $2 }' /proc/meminfo)"
    add_gb="$(swap_shortfall_gb "$have_kb")"
    if [ "$add_gb" -eq 0 ]; then
      log "swap is already $((have_kb / 1024 / 1024)) GB; skipping."
      return 0
    fi
    fstype="$(findmnt -no FSTYPE /)"
    if [ "$fstype" != ext4 ] && [ "$fstype" != btrfs ]; then
      log "WARNING: / is $fstype, not ext4 or btrfs; not adding a swap file."
      return 0
    fi
    avail_kb="$(df --output=avail -k / | tail -n1 | tr -d ' ')"
    if [ "$avail_kb" -lt $(((add_gb + SWAP_DISK_MARGIN_GB) * 1024 * 1024)) ]; then
      log "WARNING: not enough free disk for $add_gb GB more swap; not adding a swap file."
      return 0
    fi
    log "adding a $add_gb GB swap file (/swapfile), for $SWAP_GB GB in all..."
    if [ "$fstype" = btrfs ]; then
      # Fedora's root. A swap file there must be made btrfs's own way (no
      # copy-on-write, no compression), or the kernel refuses it.
      if ! sudo btrfs filesystem mkswapfile --size "${add_gb}g" /swapfile; then
        log "WARNING: btrfs couldn't make a swap file; not adding one."
        return 0
      fi
    else
      sudo fallocate -l "${add_gb}G" /swapfile
      sudo chmod 600 /swapfile
      sudo mkswap /swapfile >/dev/null
    fi
    # Under SELinux (Fedora) the file needs its swap label to be used at boot.
    if have restorecon; then sudo restorecon /swapfile || true; fi
  fi
  grep -q '^/swapfile ' /etc/fstab \
    || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
  if swapon --show=NAME --noheadings | grep -qx /swapfile; then
    log "/swapfile already in use."
  else
    sudo swapon /swapfile
    log "/swapfile in use."
  fi
}

# configure_memory: running out of memory must not freeze the VM. Agents run in
# parallel, and a few memory-hungry ones can use all the RAM there is. The EC2
# build's layers, so that the biggest process dies and the rest carries on:
# 1. Swap absorbs spikes (configure_swap).
# 2. Your processes (agents, Orca, your desktop session) are throttled into
#    swap past 85% of RAM and OOM-killed inside their own slice past 92%,
#    leaving the rest for the system.
# 3. earlyoom kills the largest process before the whole machine thrashes, and
#    never the ways in: the desktop itself, and sshd. (systemd strips the outer
#    quotes and splits EARLYOOM_ARGS on whitespace: no spaces in the regex.)
# 4. Ubuntu Desktop's own killer, systemd-oomd, is turned off. It kills a whole
#    cgroup at a time, and the throttling in layer 2 is exactly the pressure it
#    acts on: it would take out a terminal with every agent in it, or all of
#    Orca, where earlyoom takes one process. The EC2 build's Ubuntu Server has
#    no systemd-oomd. Masked, not just disabled: the units it watches start it.
#    Undo with: sudo systemctl unmask --now systemd-oomd.service systemd-oomd.socket
# Not carried over: protecting the Session Manager agent, which a VM doesn't have.
configure_memory() {
  banner "Configure Memory Limits"
  configure_swap

  local dir
  dir="/etc/systemd/system/user-$(id -u).slice.d"
  sudo install -d "$dir"
  printf '%s\n' '[Slice]' 'MemoryHigh=85%' 'MemoryMax=92%' \
    | sudo tee "$dir/50-memory.conf" >/dev/null
  log "your processes are throttled past 85% of RAM and killed past 92%."

  # shellcheck disable=SC2016  # the regex's $ is meant literally
  echo 'EARLYOOM_ARGS="-r 3600 --avoid ^(sshd|gnome-shell|Xwayland)$"' \
    | sudo tee /etc/default/earlyoom >/dev/null

  # Ubuntu packages it on its own (Desktop has it, Server doesn't); on Fedora it
  # comes with systemd, so look for the unit.
  if [ -e /usr/lib/systemd/system/systemd-oomd.service ] \
    || { [ "$DISTRO" != fedora ] && pkg_installed systemd-oomd; }; then
    if sudo systemctl mask --now systemd-oomd.service systemd-oomd.socket >/dev/null 2>&1; then
      log "systemd-oomd turned off: earlyoom is the one out-of-memory killer."
    else
      log "WARNING: couldn't turn systemd-oomd off; it and earlyoom will both act."
    fi
  fi

  sudo systemctl daemon-reload
  sudo systemctl enable earlyoom
  sudo systemctl restart earlyoom
  log "earlyoom running."
}

# configure_git_guardrails: a repository's own git hooks don't run; hooks come
# only from a folder root manages. A cloned repo can't then run code on your
# commit, checkout or push. Git LFS still works: its hooks go in that folder.
configure_git_guardrails() {
  banner "Configure Git Guardrails"
  sudo install -d /etc/git/hooks
  sudo git config --system core.hooksPath /etc/git/hooks
  # The git-lfs package writes the lfs filter to /etc/gitconfig when apt
  # installs it. `git lfs install --system` adds the hooks (pre-push uploads LFS
  # files), but only when run inside a repo, and then into core.hooksPath: so
  # run it from an empty one. Root's own, or git would refuse it as someone
  # else's repo.
  local lfs_repo
  lfs_repo="$(sudo mktemp -d)"
  sudo git -C "$lfs_repo" init -q
  sudo git -C "$lfs_repo" lfs install --system >/dev/null
  sudo rm -rf "$lfs_repo"
  # Without this, pre-push asks GitHub's LFS lock API on every push, even in
  # repos without LFS, and refuses the push if that call fails. Nobody uses LFS
  # locks.
  sudo git config --system lfs.locksverify false
  log "git hooks run only from /etc/git/hooks."
}

# configure_claude_guardrails: Claude Code's managed settings, which no user or
# project setting overrides. Agents can't skip permission prompts, whatever
# flags they are launched with. They start in auto mode (a classifier reviews
# each action), so unattended work doesn't stall. Orca's orchestration commands
# are allowed outright.
configure_claude_guardrails() {
  banner "Configure Claude Code Guardrails"
  sudo install -d /etc/claude-code
  sudo tee /etc/claude-code/managed-settings.json >/dev/null <<'JSON'
{
  "skipAutoPermissionPrompt": true,
  "permissions": {
    "disableBypassPermissionsMode": "disable",
    "defaultMode": "auto",
    "allow": ["Bash(orca orchestration:*)", "Bash(orca-ide orchestration:*)"]
  }
}
JSON
  log "wrote /etc/claude-code/managed-settings.json."
}

# bwrap_works: true if bubblewrap can build a sandbox in its own user namespace
# here, which is what Codex's Linux sandbox does.
bwrap_works() {
  bwrap --unshare-user --unshare-pid --unshare-net --ro-bind / / --proc /proc --dev /dev \
    true >/dev/null 2>&1
}

# configure_codex: Codex runs unattended inside its workspace sandbox, never
# with full access.
# - The sandbox runs on bubblewrap. Ubuntu restricts unprivileged user
#   namespaces, so bwrap needs an AppArmor profile that allows them, or every
#   sandboxed command fails with "setting up uid map: Permission denied".
#   Ubuntu 26.04 ships one (bwrap-userns-restrict); on 24.04 this writes the
#   EC2 build's. Both are named "bwrap", so never write ours next to Ubuntu's.
# - /etc/codex/requirements.toml refuses danger-full-access, whatever asks.
# - ~/.codex/config.toml: no approval prompts; the repos folder and tool caches
#   are writable; network is on, for git and gh. Written only when there isn't
#   one: Codex keeps its own state in that file (folders you've trusted).
# Must run after install_packages (bubblewrap).
configure_codex() {
  banner "Configure Codex"

  if bwrap_works; then
    log "bubblewrap can make sandboxes; no AppArmor change needed."
  elif [ -e /etc/apparmor.d/bwrap-userns-restrict ]; then
    log "WARNING: bubblewrap can't make a sandbox, even under Ubuntu's AppArmor profile"
    log "         for it: Codex's sandboxed commands may fail."
  elif [ ! -d /etc/apparmor.d ]; then
    # Fedora: no AppArmor, and SELinux lets bubblewrap do this as it comes.
    log "WARNING: bubblewrap can't make a sandbox here: Codex's sandboxed commands may fail."
  else
    sudo tee /etc/apparmor.d/bwrap >/dev/null <<'APPARMOR'
abi <abi/4.0>,
include <tunables/global>

profile bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,

  include if exists <local/bwrap>
}
APPARMOR
    sudo apparmor_parser -r /etc/apparmor.d/bwrap
    if bwrap_works; then
      log "wrote an AppArmor profile that lets bubblewrap make sandboxes."
    else
      log "WARNING: bubblewrap still can't make a sandbox: Codex's sandboxed commands may fail."
    fi
  fi

  sudo install -d /etc/codex
  echo 'allowed_sandbox_modes = ["read-only", "workspace-write"]' \
    | sudo tee /etc/codex/requirements.toml >/dev/null
  log "wrote /etc/codex/requirements.toml."

  local config="$HOME/.codex/config.toml" repos
  if [ -e "$config" ]; then
    log "$config exists; leaving it as it is."
    return 0
  fi
  repos="$HOME/${REPOS_FOLDER:?ask_questions sets the repos folder}"
  mkdir -p "$repos" "$HOME/.codex" "$HOME/.cache" "$HOME/.local/share/uv" "$HOME/.npm"
  cat >"$config" <<TOML
approval_policy = "never"
sandbox_mode = "workspace-write"

[sandbox_workspace_write]
network_access = true
writable_roots = ["$repos", "$HOME/.cache", "$HOME/.local/share/uv", "$HOME/.npm"]
TOML
  log "wrote $config (Codex may write in $repos)."
}

# configure_shell: Zsh as your login shell, with oh-my-zsh, if you asked for it
# (ask_questions), and ~/.local/bin on PATH in whichever shell you use. Runs
# before the tools are installed: oh-my-zsh's installer writes a fresh ~/.zshrc
# (an existing one is kept as ~/.zshrc.pre-oh-my-zsh), and everything added to
# the startup file after that stays.
configure_shell() {
  banner "Configure Shell"
  if [ "$WITH_ZSH" = 1 ]; then
    pkg_install zsh
    local zsh_path
    zsh_path="$(command -v zsh)"
    if [ "$(login_shell)" != "$zsh_path" ]; then
      log "making $zsh_path your login shell..."
      # chsh isn't installed on every Fedora; usermod does the same.
      if have chsh; then
        sudo chsh -s "$zsh_path" "$(id -un)"
      else
        sudo usermod -s "$zsh_path" "$(id -un)"
      fi
    fi
    if [ -d "$HOME/.oh-my-zsh" ]; then
      log "oh-my-zsh already installed; skipping."
    else
      log "installing oh-my-zsh..."
      # --unattended: don't change the login shell (done above), don't start a
      # zsh at the end (it would take over this script), and don't ask.
      sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended
    fi
  fi

  case "$(basename "$(login_shell)")" in
    zsh) SHELL_RC="$HOME/.zshrc" ;;
    *) SHELL_RC="$HOME/.bashrc" ;;
  esac
  # uv, claude and codex live in ~/.local/bin. bash gets it from Ubuntu's
  # ~/.profile at login; zsh reads no such file. Guarded, so PATH isn't
  # lengthened by every nested shell.
  # shellcheck disable=SC2016  # these lines are for the startup file, verbatim
  add_shell_init "PATH for ~/.local/bin" \
    'case ":$PATH:" in' \
    '  *":$HOME/.local/bin:"*) ;;' \
    '  *) export PATH="$HOME/.local/bin:$PATH" ;;' \
    'esac'
}

# configure_git_identity: who authors the commits you and your agents make
# here, from ask_questions. An identity git already has is never replaced.
configure_git_identity() {
  banner "Configure Git Identity"
  if [ -n "$GIT_NAME" ]; then git config --global user.name "$GIT_NAME"; fi
  if [ -n "$GIT_EMAIL" ]; then git config --global user.email "$GIT_EMAIL"; fi
  local name email
  name="$(git config --global user.name || true)"
  email="$(git config --global user.email || true)"
  if [ -n "$name" ] && [ -n "$email" ]; then
    log "git identity: $name <$email>."
  else
    log "WARNING: git has no full identity yet; set user.name and user.email before you commit."
  fi
}

# configure_github: git and gh reach GitHub over HTTPS with your token
# (ask_questions saved it). There is no SSH key for GitHub on this machine.
# - git asks a credential helper that reads the token from its file each time,
#   so a new token needs only the file replaced.
# - SSH-style GitHub remotes (git@github.com:...) go over HTTPS too.
# - gh takes the token from GH_TOKEN, set by each new shell from the same file.
#   It keeps no login of its own: a stored copy would go stale.
# Each run asks GitHub about the token again, so an expired one is reported.
configure_github() {
  banner "Configure GitHub Access"
  if [ ! -s "$GITHUB_TOKEN_FILE" ]; then
    log "no GitHub token; skipping. Run this again to add one."
    return 0
  fi

  local login status=0 helper
  login="$(github_login "$(cat "$GITHUB_TOKEN_FILE")")" || status=$?
  helper="$(git config --global credential.https://github.com.helper || true)"
  if [ "$status" -eq 2 ]; then
    log "WARNING: GitHub rejects the token in $GITHUB_TOKEN_FILE; it may have expired."
    log "         Make a new one and put it in that file, or delete the file and run this again."
    return 0
  elif [ "$status" -ne 0 ]; then
    log "couldn't reach GitHub to check the token."
    # GitHub goes by the token, whatever the username: this is its usual stand-in.
    login="x-access-token"
  fi
  if [ "$status" -eq 0 ] || [ -z "$helper" ]; then
    git config --global credential.https://github.com.helper \
      "!f() { echo username=$login; echo \"password=\$(cat ~/.config/github/token)\"; }; f"
    log "git uses the token for GitHub over HTTPS (as $login)."
  fi
  git config --global url."https://github.com/".insteadOf "git@github.com:"

  # shellcheck disable=SC2016  # these lines are for the startup file, verbatim
  add_shell_init "GitHub token for gh" \
    'if [ -r "$HOME/.config/github/token" ]; then' \
    '  GH_TOKEN="$(cat "$HOME/.config/github/token")"' \
    '  export GH_TOKEN' \
    'fi'
}

# install_github_cli: gh. On Ubuntu, from GitHub's own apt repository, which
# stays current where Ubuntu's doesn't; apt then keeps it updated with
# everything else. Fedora's own package is current.
install_github_cli() {
  banner "Install GitHub CLI"
  if pkg_installed gh; then
    log "gh already installed ($(gh --version | head -n1)); skipping."
    return 0
  fi
  if [ "$DISTRO" = fedora ]; then
    pkg_install gh
    log "gh installed."
    return 0
  fi
  local keyring=/etc/apt/keyrings/githubcli-archive-keyring.gpg
  sudo install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    | sudo tee "$keyring" >/dev/null
  sudo chmod 0644 "$keyring"
  echo "deb [arch=$(dpkg --print-architecture) signed-by=$keyring] https://cli.github.com/packages stable main" \
    | sudo tee /etc/apt/sources.list.d/github-cli.list >/dev/null
  apt_get update
  apt_get install -y gh
  log "gh installed."
}

# install_aws_cli: AWS CLI v2, from AWS's installer for this machine's
# architecture (Ubuntu has no package for v2).
install_aws_cli() {
  banner "Install AWS CLI"
  if have aws; then
    log "aws already installed ($(aws --version 2>&1)); skipping."
    return 0
  fi
  local tmp
  tmp="$(mktemp -d)"
  log "downloading AWS CLI v2 ($(uname -m))..."
  curl -fsSL -o "$tmp/awscli.zip" "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip"
  unzip -q "$tmp/awscli.zip" -d "$tmp"
  sudo "$tmp/aws/install" --update
  rm -rf "$tmp"
  log "aws installed."
}

# install_node: Node.js $NODE_MAJOR from NodeSource's repository for the
# distro's package manager, the same build on both.
install_node() {
  banner "Install Node.js"
  if have node && [ "$(node --version | sed 's/^v//; s/\..*//')" = "$NODE_MAJOR" ]; then
    log "Node.js $(node --version) already installed; skipping."
    return 0
  fi
  log "adding NodeSource's repository for Node.js $NODE_MAJOR..."
  if [ "$DISTRO" = fedora ]; then
    curl -fsSL "https://rpm.nodesource.com/setup_${NODE_MAJOR}.x" | sudo -E bash -
  else
    curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | sudo -E bash -
  fi
  pkg_install nodejs
  log "Node.js $(node --version) installed."
}

# install_pnpm: pnpm through Corepack, which comes with Node 24. In a repo, the
# pnpm on PATH runs the version in package.json's "packageManager" field,
# checked against its pinned hash if it has one, otherwise against npm's signing
# keys. Outside one, it runs Corepack's built-in default version, not npm's
# latest (which would skip a minimum release age set for npm or pnpm). Corepack
# fetches each version on first use, without asking first. The settings go in
# /etc/environment (logins) and /etc/environment.d (systemd user services).
install_pnpm() {
  [ "$WITH_PNPM" = 1 ] || return 0
  banner "Install pnpm"
  local line settings=(COREPACK_DEFAULT_TO_LATEST=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0)
  sudo corepack enable pnpm
  for line in "${settings[@]}"; do
    grep -qxF "$line" /etc/environment 2>/dev/null \
      || echo "$line" | sudo tee -a /etc/environment >/dev/null
  done
  sudo install -d -m 0755 /etc/environment.d
  printf '%s\n' "${settings[@]}" | sudo tee /etc/environment.d/50-corepack.conf >/dev/null
  log "pnpm enabled through Corepack."
}

# install_uv: Astral's uv, for Python versions and environments, into
# ~/.local/bin. Its installer also adds that folder to your shell's PATH.
install_uv() {
  banner "Install uv"
  if have uv; then
    log "uv already installed ($(uv --version)); skipping."
    return 0
  fi
  curl -LsSf https://astral.sh/uv/install.sh | sh
  log "uv installed."
}

# install_claude: Claude Code, from Anthropic's installer, into ~/.local/bin.
# It keeps itself up to date. Logging in is yours to do afterwards.
install_claude() {
  banner "Install Claude Code"
  if have claude; then
    log "claude already installed ($(claude --version 2>/dev/null | head -n1)); skipping."
    return 0
  fi
  curl -fsSL https://claude.ai/install.sh | bash
  log "claude installed."
}

# install_codex: OpenAI's Codex CLI, from its installer, into ~/.local/bin.
# Logging in is yours to do afterwards. CODEX_NON_INTERACTIVE keeps the
# installer from asking, on the terminal, whether to start Codex now: this run
# is unattended from here, and a Codex started with the installer's pipe as its
# stdin fails ("stdin is not a terminal"), which stopped the whole setup.
install_codex() {
  banner "Install Codex"
  if have codex; then
    log "codex already installed ($(codex --version 2>/dev/null | head -n1)); skipping."
    return 0
  fi
  curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh
  log "codex installed."
}

# install_playwright: Google Chrome from Google's apt repository, and the
# Playwright MCP registered with Claude for your user. The MCP launches the
# installed Chrome (/opt/google/chrome/chrome); Chrome's package brings the
# libraries headless Chrome needs. Playwright itself runs through npx. Must run
# after install_claude and install_node.
install_playwright() {
  [ "$WITH_PLAYWRIGHT" = 1 ] || return 0
  banner "Install Chrome and the Playwright MCP"

  if pkg_installed google-chrome-stable; then
    log "Google Chrome already installed; skipping."
  elif [ "$DISTRO" = fedora ]; then
    # Chrome's own install rewrites this file; dnf then keeps Chrome updated.
    # \$basearch is for dnf to fill in.
    sudo tee /etc/yum.repos.d/google-chrome.repo >/dev/null <<'REPO'
[google-chrome]
name=google-chrome
baseurl=https://dl.google.com/linux/chrome/rpm/stable/$basearch
enabled=1
gpgcheck=1
gpgkey=https://dl.google.com/linux/linux_signing_key.pub
REPO
    pkg_install google-chrome-stable
    log "Google Chrome installed."
  else
    local key=/etc/apt/keyrings/google-chrome.asc
    sudo install -d -m 0755 /etc/apt/keyrings
    curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | sudo tee "$key" >/dev/null
    sudo chmod 0644 "$key"
    # Chrome's install swaps this list for its own google-chrome.sources.
    echo "deb [arch=$(dpkg --print-architecture) signed-by=$key] https://dl.google.com/linux/chrome/deb/ stable main" \
      | sudo tee /etc/apt/sources.list.d/google-chrome.list >/dev/null
    apt_get update
    apt_get install -y google-chrome-stable
    log "Google Chrome installed."
  fi
  # unattended-upgrades patches Ubuntu's origins only unless told to add Google's.
  if [ "$DISTRO" != fedora ]; then
    echo 'Unattended-Upgrade::Origins-Pattern { "origin=Google LLC"; };' \
      | sudo tee /etc/apt/apt.conf.d/51workstation-google-chrome >/dev/null
  fi

  # User-scope MCP servers are kept in ~/.claude.json.
  if jq -e '.mcpServers.playwright' "$HOME/.claude.json" >/dev/null 2>&1; then
    log "Playwright MCP already registered with Claude; skipping."
  else
    log "registering the Playwright MCP with Claude..."
    claude mcp add --scope user playwright -- npx "@playwright/mcp@$PLAYWRIGHT_MCP_VERSION" --headless
  fi
}

# configure_ssh: if you asked for it (ask_questions), the SSH server, so you
# can log in from your Mac: `ssh <hostname>.local`, or VS Code's Remote-SSH.
# - Keys only, as on the EC2 workstations, once a key is let in: the one you
#   pasted, or any already in ~/.ssh/authorized_keys. Our settings go in a file
#   of their own that sorts first in sshd_config.d: sshd keeps the first value
#   it reads for each setting.
# - With no key yet, password login stays on, or SSH would let nobody in. That
#   is also the easy way to add a key: `ssh-copy-id` from the Mac; the next run
#   then makes it keys only.
configure_ssh() {
  [ "$WITH_SSH" = 1 ] || return 0
  banner "Configure SSH"
  local keys="$HOME/.ssh/authorized_keys" conf=/etc/ssh/sshd_config.d/10-workstation.conf
  local unit=ssh
  # The service is ssh on Ubuntu, sshd on Fedora.
  if [ "$DISTRO" = fedora ]; then unit=sshd; fi
  pkg_install openssh-server

  if [ -n "$SSH_PUBLIC_KEY" ]; then
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
    touch "$keys"
    chmod 600 "$keys"
    if grep -qxF "$SSH_PUBLIC_KEY" "$keys"; then
      log "your key is already let in."
    else
      printf '%s\n' "$SSH_PUBLIC_KEY" >>"$keys"
      log "your key is let in ($keys)."
    fi
  fi

  if has_authorized_key; then
    printf '%s\n' '# Written by workstation-vm-setup: keys only.' \
      'PasswordAuthentication no' 'KbdInteractiveAuthentication no' \
      | sudo tee "$conf" >/dev/null
  else
    sudo rm -f "$conf"
  fi
  # Never leave sshd with settings it can't read: it would let nobody in.
  if ! sudo sshd -t; then
    sudo rm -f "$conf"
    log "WARNING: sshd rejected the keys-only settings; they are removed again."
  fi

  # Ubuntu runs sshd from a socket or as a service, by release, and Fedora
  # installs it switched off: start it if neither is running, and have a
  # running one re-read its settings.
  if ! systemctl is-active --quiet "$unit.socket" && ! systemctl is-active --quiet "$unit.service"; then
    sudo systemctl enable --now "$unit.service"
  fi
  sudo systemctl try-reload-or-restart "$unit.service" || true
  firewall_allow ssh

  if sudo test -f "$conf"; then
    log "SSH is on, with keys only: ssh $(id -un)@$(hostname).local"
  elif has_authorized_key; then
    log "SSH is on. It takes your key, and (see the warning above) passwords too."
  else
    log "WARNING: SSH is on, but no key is let in yet, so it takes your password."
    log "         From your Mac: ssh-copy-id $(id -un)@$(hostname).local, then run this again"
    log "         to make it keys only."
  fi
}

# sentinel_compose <args>...: docker compose for the sentinel proxy's project.
# As root: you aren't in the docker group until your next login.
sentinel_compose() {
  sudo docker compose -p sentinel-proxy \
    -f "$SENTINEL_PROXY_DIR/src/$SENTINEL_PROXY_PATH/compose.yaml" \
    -f "$SENTINEL_PROXY_DIR/compose.override.yaml" "$@"
}

# sentinel_proxy_healthy: true once Envoy answers through to the sidecar (its
# /sentinel/ route): the sidecar's info, a 200. A port that only accepts
# connections isn't enough. Tries for half a minute.
sentinel_proxy_healthy() {
  local _
  for _ in $(seq 1 15); do
    if curl -fsS -o /dev/null --max-time 5 "$SENTINEL_PROXY_URL/sentinel/info" 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# configure_sentinel_proxy: if you asked for it (ask_questions), run the
# sentinel proxy on this VM and send model API traffic through it; if you
# didn't, undo an earlier run's.
# - The project is built and run from $SENTINEL_PROXY_DIR, root's, at exactly
#   SENTINEL_PROXY_COMMIT. Its Envoy listens on this machine only (the
#   project's own 127.0.0.1:8080). Our override adds only that the containers
#   come back after a reboot, and a cap on their logs, which may hold prompts.
# - ANTHROPIC_BASE_URL and OPENAI_BASE_URL point at it, for every login and for
#   your user services: Claude Code, Inspect evals and anything else on the
#   official SDKs then goes through it. Your own login or key passes through
#   unchanged. They are set only once the proxy answers: calls through a proxy
#   that is down fail, they don't skip it.
# Must run after install_packages (Docker, git, curl).
configure_sentinel_proxy() {
  if [ "$WITH_SENTINEL_PROXY" != 1 ]; then
    remove_sentinel_proxy
    return 0
  fi
  banner "Configure Sentinel Proxy"
  local src="$SENTINEL_PROXY_DIR/src"

  if [ "$(sudo git -C "$src" rev-parse HEAD 2>/dev/null)" = "$SENTINEL_PROXY_COMMIT" ]; then
    log "inspect_sentinel already at ${SENTINEL_PROXY_COMMIT:0:12}."
  else
    log "fetching inspect_sentinel at ${SENTINEL_PROXY_COMMIT:0:12}..."
    sudo install -d "$src"
    sudo git -C "$src" init -q
    sudo git -C "$src" remote remove origin 2>/dev/null || true
    sudo git -C "$src" remote add origin "$SENTINEL_PROXY_REPO"
    sudo git -C "$src" fetch -q --depth 1 origin "$SENTINEL_PROXY_COMMIT"
    sudo git -C "$src" -c advice.detachedHead=false checkout -q FETCH_HEAD
    [ "$(sudo git -C "$src" rev-parse HEAD)" = "$SENTINEL_PROXY_COMMIT" ] \
      || die "inspect_sentinel isn't at $SENTINEL_PROXY_COMMIT after fetching it."
  fi

  # Under SELinux (Fedora), a container may read a file mounted from the host
  # only if the mount is labelled for containers: the :z on the project's two
  # mounts, which are otherwise as the project has them.
  local selinux_envoy="" selinux_sidecar=""
  if have getenforce && [ "$(getenforce)" = Enforcing ]; then
    selinux_envoy=$'\n    volumes:\n      - ./envoy.yaml:/config/envoy.yaml:ro,z'
    selinux_sidecar=$'\n    volumes:\n      - ./sentinel.yaml:/sentinel/sentinel.yaml:ro,z'
  fi
  sudo tee "$SENTINEL_PROXY_DIR/compose.override.yaml" >/dev/null <<YAML
# Written by workstation-vm-setup: its changes to the project's compose.yaml,
# which is used as it is. Compose merges this file over it.
x-service: &service
  restart: unless-stopped
  logging:
    driver: json-file
    options:
      max-size: 10m
      max-file: "5"
services:
  envoy:
    <<: *service$selinux_envoy
  sidecar:
    <<: *service$selinux_sidecar
YAML

  log "building and starting the proxy (the first time takes a few minutes)..."
  sentinel_compose up -d --build --wait

  if ! sentinel_proxy_healthy; then
    log "WARNING: the sentinel proxy isn't answering at $SENTINEL_PROXY_URL; nothing is sent"
    log "         through it that wasn't already. See: sudo docker compose -p sentinel-proxy logs"
    return 0
  fi
  log "the sentinel proxy answers at $SENTINEL_PROXY_URL."
  set_system_env ANTHROPIC_BASE_URL "$SENTINEL_PROXY_URL" 60-sentinel-proxy.conf
  set_system_env OPENAI_BASE_URL "$SENTINEL_PROXY_URL/v1" 61-sentinel-proxy-openai.conf
  log "ANTHROPIC_BASE_URL and OPENAI_BASE_URL point at it."
}

# remove_sentinel_proxy: stop sending traffic through the proxy, then stop and
# remove it. Does nothing, quietly, where there is no proxy of ours.
remove_sentinel_proxy() {
  [ -e "$ENVIRONMENT_D/60-sentinel-proxy.conf" ] \
    || [ -e "$ENVIRONMENT_D/61-sentinel-proxy-openai.conf" ] \
    || [ -d "$SENTINEL_PROXY_DIR" ] || return 0
  banner "Remove Sentinel Proxy"
  unset_system_env ANTHROPIC_BASE_URL 60-sentinel-proxy.conf
  unset_system_env OPENAI_BASE_URL 61-sentinel-proxy-openai.conf
  if [ -f "$SENTINEL_PROXY_DIR/compose.override.yaml" ]; then
    sentinel_compose down || log "WARNING: couldn't stop the proxy's containers."
  fi
  sudo rm -rf "${SENTINEL_PROXY_DIR:?}"
  log "the sentinel proxy is removed; model API traffic goes straight to the providers."
}

# install_orca: Orca (its headless server and CLI) from the package on its
# GitHub releases, and the name its skills and scripts call it by (install_orca_command).
install_orca() {
  banner "Install Orca"
  local have_version="" want="$ORCA_VERSION" tmp file
  if pkg_installed orca-ide; then
    have_version="$(pkg_version orca-ide)"
  fi
  if [ -n "$have_version" ] && { [ -z "$want" ] || [ "$want" = "$have_version" ]; }; then
    log "Orca $have_version already installed; skipping."
  else
    if [ -z "$want" ]; then
      want="$(curl -fsSL https://api.github.com/repos/stablyai/orca/releases/latest | jq -r '.tag_name // empty')" \
        || want=""
      want="${want#v}"
      [ -n "$want" ] || die "couldn't find Orca's latest release on GitHub; name one: ORCA_VERSION=x.y.z"
    fi
    # The release has a .deb and an .rpm for each architecture, named each
    # format's own way: orca-ide_1.2.3_arm64.deb, orca-ide-1.2.3.aarch64.rpm.
    if [ "$DISTRO" = fedora ]; then
      file="orca-ide-${want}.$(uname -m).rpm"
    else
      file="orca-ide_${want}_$(dpkg --print-architecture).deb"
    fi
    tmp="$(mktemp -d)"
    chmod 755 "$tmp"   # apt's own download user reads the file
    log "downloading Orca $want..."
    curl -fsSL -o "$tmp/$file" "https://github.com/stablyai/orca/releases/download/v${want}/$file"
    pkg_install "$tmp/$file"
    rm -rf "$tmp"
    log "Orca $want installed."
  fi
  install_orca_command
}

# install_orca_command: `orca`, the name Orca's skills and scripts call its CLI
# by. On Linux the CLI itself is orca-ide, because Ubuntu Desktop already has an
# orca: GNOME's screen reader (/usr/bin/orca). /usr/local/bin comes first on
# PATH, so a plain link there takes the screen reader's name from the whole
# system: turning the screen reader on would start Orca the IDE instead. So
# `orca` here is a dispatcher. Orca's CLI is always given a command word first
# (orca pair, orca orchestration ...); the screen reader only options, or
# nothing (orca, orca --replace). Where there is no screen reader, everything
# goes to Orca's CLI.
install_orca_command() {
  local tmp
  tmp="$(mktemp)"
  cat >"$tmp" <<'SH'
#!/bin/sh
# Written by workstation-vm-setup: "orca" is two programs on Ubuntu Desktop.
# A command word first means Orca the IDE's CLI (orca-ide); options only, or
# nothing, means GNOME's Orca screen reader, where it is installed.
case "${1:-}" in
  "" | -*) [ -x /usr/bin/orca ] && exec /usr/bin/orca "$@" ;;
esac
exec /usr/bin/orca-ide "$@"
SH
  # Remove what is there first: an earlier run left a link to orca-ide, and
  # writing through a link would overwrite Orca's own launcher.
  sudo rm -f /usr/local/bin/orca
  sudo install -m 0755 "$tmp" /usr/local/bin/orca
  rm -f "$tmp"
}

# configure_orca_server: Orca's server as a service of yours, for the Orca app
# on your Mac to connect to.
# - On a desktop VM it starts when you log in to the desktop, once the desktop
#   is up, and runs until you log out. Not at boot: Orca runs a browser of its
#   own, which asks for the desktop's portal service as it starts. Started at
#   boot (with lingering, as on EC2), it asked before there was a desktop: the
#   portal hung, and every app launched in the first two minutes after login
#   waited on it. An earlier version of this script did that; this undoes it.
# - On a VM with no desktop it starts at boot and runs while you're logged out
#   (lingering), as on the EC2 workstations.
# - The Mac connects to it directly, over the private network the Mac and its
#   VMs share. (The EC2 workstations listen on loopback only, behind an SSH
#   tunnel: there, the network between is not yours.) --bind 0.0.0.0 listens on
#   that network; --refuse-public keeps to local addresses whatever is paired.
# - A client needs a link from `orca pair` on this machine to get in.
#   workstation-pair, as on EC2, prints one that names this VM as
#   <hostname>.local, which the Mac finds by mDNS (avahi) whatever address the
#   VM is given.
# - --supervise lets Orca restart its own server, and wait out its updates.
# A running server is restarted only when its unit changes: a restart
# interrupts what's connected.
configure_orca_server() {
  banner "Configure Orca Server"
  local user unit=/etc/systemd/user/orca-serve.service tmp changed=0
  local after="" wanted_by=default.target
  user="$(id -un)"

  # avahi answers for <hostname>.local. Fedora names the package differently,
  # doesn't always start it, and has a firewall to open for it and for Orca.
  if [ "$DISTRO" = fedora ]; then
    pkg_install avahi nss-mdns
    sudo systemctl enable --now avahi-daemon.service
  else
    pkg_install avahi-daemon
  fi
  firewall_allow "$ORCA_PORT/tcp" mdns

  if [ "$(systemctl get-default 2>/dev/null)" = graphical.target ]; then
    after="After=graphical-session.target"
    wanted_by=graphical-session.target
    # The earlier version's unit, which started at boot: so it was this script
    # that turned lingering on. Turn it off again (once: the unit is replaced
    # below), or your services keep starting before the desktop does.
    if sudo grep -qx 'WantedBy=default.target' "$unit" 2>/dev/null; then
      sudo loginctl disable-linger "$user"
      log "your services no longer start at boot, before the desktop."
    fi
  else
    sudo loginctl enable-linger "$user"
  fi

  tmp="$(mktemp)"
  {
    printf '%s\n' '[Unit]' 'Description=Orca headless runtime'
    [ -z "$after" ] || printf '%s\n' "$after"
    printf '%s\n' '[Service]' \
      "ExecStart=/usr/bin/orca-ide serve --supervise --bind 0.0.0.0 --port $ORCA_PORT --refuse-public" \
      'Restart=on-failure' '[Install]' "WantedBy=$wanted_by"
  } >"$tmp"
  if ! sudo cmp -s "$tmp" "$unit"; then
    # Take the old unit's place in the targets that started it, before the new
    # one says where it belongs.
    if sudo test -f "$unit"; then
      sudo systemctl --global disable orca-serve.service >/dev/null 2>&1 || true
    fi
    sudo install -m 0644 "$tmp" "$unit"
    changed=1
  fi
  rm -f "$tmp"

  sudo tee /usr/local/bin/workstation-pair >/dev/null <<'SH'
#!/bin/bash
# Print a link that pairs the Orca app on your Mac with this VM's Orca server.
# Needed once: Orca remembers the pairing. Nothing restarts.
#   workstation-pair            the link names this VM as <hostname>.local
#   workstation-pair <address>  ... or as the host or IP you give (see `hostname -I`)
set -uo pipefail
address="${1:-$(hostname).local}"
orca-ide pair --address "$address" || exit
mkdir -p "$HOME/.config/orca" && touch "$HOME/.config/orca/.workstation-paired"   # quiets the setup's reminder
cat <<EOF

In the Orca app on your Mac: Settings -> Remote Orca Servers -> Add Server,
and paste the link above. Don't paste it anywhere else: it lets a device pair
with this VM. If the Mac can't find $address, run: workstation-pair <the VM's IP>
EOF
SH
  sudo chmod 755 /usr/local/bin/workstation-pair

  sudo systemctl --global enable orca-serve.service >/dev/null 2>&1 \
    || log "WARNING: couldn't enable orca-serve for logins."
  if ! systemctl --user daemon-reload 2>/dev/null; then
    log "WARNING: no user session to start Orca's server in; it starts at your next login."
    return 0
  fi
  if ! systemctl --user is-active --quiet orca-serve.service; then
    systemctl --user start orca-serve.service
    log "Orca's server started (port $ORCA_PORT)."
  elif [ "$changed" = 1 ]; then
    systemctl --user restart orca-serve.service
    log "Orca's server restarted with its new settings (port $ORCA_PORT)."
  else
    log "Orca's server already running (port $ORCA_PORT)."
  fi
}

# clone_repos: the repos you named (ask_questions), into your repos folder. One
# that can't be cloned (your token doesn't cover it, a typo) is reported, not
# fatal. Must run after configure_github.
clone_repos() {
  banner "Clone Repos"
  local dir="$HOME/$REPOS_FOLDER" slug
  mkdir -p "$dir"
  if [ "${#REPOS[@]}" -eq 0 ]; then
    log "no repos to clone."
    return 0
  fi
  for slug in "${REPOS[@]}"; do
    clone_repo "$slug" "$dir/${slug#*/}" \
      || log "WARNING: couldn't clone $slug: does your GitHub token cover it?"
  done
}

# run_personal_setup: clone (or update) the repo of your own you named, and run
# its setup.sh: the place for what is personal to you, as postSetup is for an
# EC2 workstation. Run on every run, so write it to be re-run. Last of all: it
# may replace what the steps before it wrote (a ~/.zshrc of your own, say). A
# failure is reported, not fatal: the workstation is set up either way.
run_personal_setup() {
  [ -n "$PERSONAL_SETUP_REPO" ] || return 0
  banner "Run Your Personal Setup"
  local dest="$HOME/$REPOS_FOLDER/${PERSONAL_SETUP_REPO#*/}" status=0
  if [ -d "$dest/.git" ]; then
    GIT_TERMINAL_PROMPT=0 git -C "$dest" pull -q --ff-only \
      || log "WARNING: couldn't update $dest; running it as it is."
  elif ! clone_repo "$PERSONAL_SETUP_REPO" "$dest"; then
    log "WARNING: couldn't clone $PERSONAL_SETUP_REPO: does your GitHub token cover it?"
    return 0
  fi
  if [ ! -f "$dest/setup.sh" ]; then
    log "WARNING: no setup.sh in $dest; nothing to run."
    return 0
  fi
  log "running $dest/setup.sh..."
  bash "$dest/setup.sh" || status=$?
  if [ "$status" -eq 0 ]; then
    log "your personal setup finished."
  else
    log "WARNING: $dest/setup.sh failed (exit status $status)."
  fi
}

# configure_groups: let you run Docker without sudo, and use /dev/kvm where the
# VM has it. Group changes apply from your next login.
configure_groups() {
  banner "Configure Groups"
  local user group
  user="$(id -un)"
  for group in docker kvm; do
    getent group "$group" >/dev/null || continue
    if id -nG "$user" | tr ' ' '\n' | grep -qx "$group"; then
      log "already in the $group group; skipping."
    else
      log "adding $user to the $group group..."
      sudo usermod -aG "$group" "$user"
    fi
  done
}

# final_notice: the last thing main() does: a boxed list of what's left for you
# to do, starting with logging out and back in so the new login shell, group
# memberships and PATH take effect.
final_notice() {
  local lines=(
    "Setup complete!"
    ""
    "- Log out and log back in (or reboot) so that your login"
    "  shell, group memberships and PATH take effect."
    "- Log in to Claude: run 'claude', then /login."
    "- Log in to Codex: run 'codex login'."
  )
  if [ "$SYSTEM_ENV_CHANGED" = 1 ]; then
    lines+=("- Reboot the VM: the sentinel proxy change reaches Orca's"
      "  agents only after a reboot.")
  fi
  if [ ! -s "$GITHUB_TOKEN_FILE" ]; then
    lines+=("- GitHub: no token yet. Run this again to add one.")
  fi
  if [ ! -f "$HOME/.config/orca/.workstation-paired" ]; then
    lines+=("- Orca, once: run 'workstation-pair' and paste the link"
      "  into the Orca app on your Mac.")
  fi
  boxed_notice "${lines[@]}"
}

# --- main -------------------------------------------------------------------

main() {
  banner "Meridian Workstation Setup"
  preflight
  ask_questions
  configure_sudo
  refresh_packages
  upgrade_packages
  install_packages
  configure_memory
  configure_git_guardrails
  configure_shell
  configure_git_identity
  configure_github
  install_github_cli
  install_aws_cli
  install_node
  install_pnpm
  install_uv
  # Each agent's guardrails go in before the agent does.
  configure_claude_guardrails
  install_claude
  configure_codex
  install_codex
  install_playwright
  configure_ssh
  configure_sentinel_proxy
  install_orca
  configure_orca_server
  configure_groups
  clone_repos
  run_personal_setup
  final_notice
}

case "${1:-}" in
  "" | --setup) main ;;
  -h | --help) printf 'usage: setup.sh\n' ;;
  *) printf 'unknown option: %s\nusage: setup.sh\n' "$1" >&2; exit 2 ;;
esac
