#!/usr/bin/env bash
# The front door. Typed from memory on a bare Mac:
#
#   curl -fsSL https://raw.githubusercontent.com/oldmanlo/bootstrap/main/mac.sh | MACHINE=<name> bash
#
# MACHINE names this Mac. The harness picks a machine's profile by hostname
# (vms/<name>.sh, Brewfile.<name>), and a freshly installed Mac is called
# something like "Rons-Mac-mini", so without it the host profile is silently
# skipped and only the base Brewfile applies. Omit it to keep the current name.
#
# A fresh Mac has no SSH key and oldmanlo/.claude is private, so nothing in the
# real harness is reachable yet. This script exists only to walk the chain of
# trust far enough to clone it:
#
#   xcode-select --install -> Homebrew -> 1Password + CLI -> (sign in, enable the
#   SSH agent; it waits) -> point ssh at that agent -> GitHub accepts it -> git clone -> name the Mac
#   -> init (env: Brewfile, shell, dotfiles; then claude-setup init)
#
# It holds NO secrets and must stay that way: it lives in a PUBLIC repo. The root
# of trust is 1Password, which holds the age key that decrypts
# dotfiles/.env.secrets.sops. Everything sensitive comes from there, after a human
# signs in.
#
# Idempotent: every step checks before acting, so re-running is safe.
set -euo pipefail

REPO_SSH="${REPO_SSH:-git@github.com:oldmanlo/.claude}"
CLAUDE_DIR="${CLAUDE_DIR:-$HOME/.claude}"
MACHINE="${MACHINE:-}"
OP_AGENT_SOCK="$HOME/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"

# Driven from another Mac (claude-fwg14): that Mac's signed-in 1Password does both
# 1Password jobs, so this Mac's copy is installed but never needs a sign-in here.
#   GitHub  - run over `ssh -A`; a forwarded agent is used instead of this Mac's.
#   age key - BOOTSTRAP_AGE_KEY_STDIN=1 reads it from stdin, e.g.
#               env-secrets key-send | ssh -A <mac> 'BOOTSTRAP_AGE_KEY_STDIN=1 bash ~/mac.sh'
#             Read FIRST, before anything here can consume stdin (ssh does), kept in
#             an unexported variable, and handed only to the one decrypt command.
# BOOTSTRAP_AGENT=local forces this Mac's own 1Password agent even when one is forwarded.
_age_key=""
if [ "${BOOTSTRAP_AGE_KEY_STDIN:-}" = 1 ]; then
  IFS= read -r _age_key || true
  case "$_age_key" in
    AGE-SECRET-KEY-1*) ;;
    *) printf 'error: BOOTSTRAP_AGE_KEY_STDIN=1 but stdin held no age key\n' >&2; exit 1 ;;
  esac
  exec </dev/null
fi

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf '\n\033[31merror: %s\033[0m\n' "$*" >&2; exit 1; }

# How long to wait for a step a human finishes on screen (signing in to 1Password,
# approving its SSH prompt) before giving up. Run over SSH, nobody may be at the
# Mac, so every wait has a deadline (claude-smhhb).
WAIT_SECS="${BOOTSTRAP_WAIT_SECS:-900}"
# Run a command with a deadline: TERM it after <secs>, then KILL it 3s later in
# case it ignores TERM. Not `timeout`, which older macOS lacks.
deadline() {
  local secs="$1" pid watcher rc=0; shift
  "$@" & pid=$!
  ( sleep "$secs"; kill -TERM "$pid" 2>/dev/null; sleep 3; kill -KILL "$pid" 2>/dev/null ) >/dev/null 2>&1 & watcher=$!
  wait "$pid" || rc=$?
  kill "$watcher" 2>/dev/null || true
  return "$rc"
}
# wait_until <description> <command...>: poll every 5s until it succeeds or WAIT_SECS pass.
wait_until() {
  local what="$1"; shift
  local end=$(( $(date +%s) + WAIT_SECS ))
  "$@" && return 0
  info "waiting up to ${WAIT_SECS}s for: $what"
  while [ "$(date +%s)" -lt "$end" ]; do
    sleep 5
    "$@" && return 0
  done
  return 1
}

[ "$(uname -s)" = "Darwin" ] || die "this bootstrap is for macOS"

# Keep the Mac awake for as long as this script (and init, which it execs into,
# keeping the pid) runs. A laptop with its lid closed sleeps after its idle timer,
# and a sleeping Mac freezes every process and timer: measured on dimsum
# 2026-12-12, a `sleep 20` inside a deadline was still sleeping 3 minutes later
# once the SSH session that started the run went quiet.
caffeinate -dimsu -w $$ >/dev/null 2>&1 &

say "Protected folders are readable from this SSH session"
# Driven over SSH, the run reads Google Drive's Mac Setup folder, the App Store
# account and Chrome's profile, and macOS refuses all three to a remote login
# ("Operation not permitted") unless Remote Login's full-disk-access option is on.
# Dimsum run 25 (2026-12-15) ended with 5 failures from exactly this. Only the
# System Settings switch grants it, so stop here, before anything is installed.
# TCC.db is readable only with full disk access, on every Mac.
if [ -n "${SSH_CONNECTION:-}" ]; then
  if head -c1 "/Library/Application Support/com.apple.TCC/TCC.db" >/dev/null 2>&1; then
    info "this SSH session has full disk access"
  else
    die "this SSH session cannot read protected folders. On this Mac: System Settings -> General -> Sharing -> (i) beside Remote Login -> turn on 'Allow full disk access for remote users', then run this again"
  fi
fi

say "Screen Sharing for the approvals on this Mac's screen"
# Steps below can stop on a prompt only this Mac's screen shows (1Password, macOS
# permission dialogs). Making Screen Sharing work FIRST lets that prompt be answered
# from another Mac (Ron, 2026-12-13, claude-fwg14). Two parts:
#   - the Screen Sharing service is on;
#   - when Remote Management is on, it alone decides who may connect, and a fresh
#     install grants nobody: every login is refused as a bad password
#     ("Authentication: FAILED ... Type: RSA-SRP" in screensharingd's log) even when
#     the same password works over SSH. Measured on dimsum after a wipe, 2026-12-13.
# Best effort: a failure here is reported and setup goes on.
me="$(id -un)"
if nc -z -G2 127.0.0.1 5900 >/dev/null 2>&1; then
  info "Screen Sharing is on"
else
  if sudo launchctl enable system/com.apple.screensharing \
     && sudo launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist 2>/dev/null; then
    info "turned Screen Sharing on"
  else
    info "could not turn Screen Sharing on: System Settings -> General -> Sharing -> Screen Sharing"
  fi
fi
RM_FLAG="/Library/Application Support/Apple/Remote Desktop/RemoteManagement.launchd"
KICKSTART=/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/Resources/kickstart
if [ "$(cat "$RM_FLAG" 2>/dev/null)" = enabled ]; then
  privs="$(dscl . -read "/Users/$me" naprivs 2>/dev/null | awk '{print $NF}')"
  all="$(defaults read /Library/Preferences/com.apple.RemoteManagement ARD_AllLocalUsers 2>/dev/null || true)"
  # naprivs is a signed 32-bit mask whose top bit means "access on"; revoking access
  # clears only that bit and leaves the rest (0x400000FF), so test the sign, not != 0.
  if [ "$all" = 1 ] || { [ -n "$privs" ] && [ "$privs" -lt 0 ] 2>/dev/null; }; then
    info "Remote Management already lets $me connect"
  elif sudo "$KICKSTART" -configure -allowAccessFor -specifiedUsers >/dev/null \
       && sudo "$KICKSTART" -configure -access -on -users "$me" -privs -all >/dev/null \
       && sudo "$KICKSTART" -restart -agent >/dev/null; then
    info "Remote Management now lets $me connect (it granted nobody)"
  else
    info "could not grant $me Remote Management access: Sharing -> Remote Management -> Options"
  fi
fi

say "1/6  Xcode command line tools"
if xcode-select -p >/dev/null 2>&1; then
  info "already installed"
else
  # Headless first (claude-fwg14): `xcode-select --install` only raises an on-screen
  # dialog, so a run driven over SSH stopped here on every fresh Mac until someone
  # clicked it and re-ran. This marker file makes Software Update list the tools as
  # an installable item, which `softwareupdate -i` then installs with no prompt.
  clt_marker=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
  touch "$clt_marker"
  clt_label="$(deadline 300 softwareupdate -l 2>/dev/null \
    | sed -n 's/^[[:space:]]*\* Label: \(Command Line Tools.*\)$/\1/p' | sort -V | tail -1)"
  if [ -n "$clt_label" ]; then
    info "installing $clt_label from Software Update (no on-screen prompt)"
    deadline 3000 sudo softwareupdate -i "$clt_label" || info "softwareupdate did not finish the install"
  else
    info "Software Update lists no Command Line Tools item"
  fi
  rm -f "$clt_marker"
  if xcode-select -p >/dev/null 2>&1; then
    info "installed"
  else
    info "requesting install — accept the on-screen prompt, then re-run this script"
    xcode-select --install || true
    die "waiting on the Xcode CLI tools install"
  fi
fi

say "2/6  Homebrew"
# Apple silicon and Intel put brew in different places, and a shell that sourced no
# profile (a non-interactive ssh session, a curl | bash) does not have it on PATH
# even when it is installed — so look there before deciding to install it.
for p in /opt/homebrew/bin/brew /usr/local/bin/brew; do
  [ -x "$p" ] && eval "$("$p" shellenv)" && break
done
if command -v brew >/dev/null 2>&1; then
  info "already installed"
else
  # NONINTERACTIVE makes the installer resolve sudo as `sudo -n -l mkdir`
  # (install.sh, have_sudo_access). A fresh administrator account has no cached
  # sudo timestamp, so that returns non-zero and the installer aborts with
  # "Need sudo access on macOS" before it downloads anything. Prime the timestamp
  # here — this is the one password prompt the bootstrap needs.
  #
  # Try `sudo -n -l mkdir` first, the installer's own test: a NOPASSWD grant
  # passes it with no prompt. `sudo -v` cannot stand in for it — sudo's default
  # verifypw=all makes -v ask for a password unless EVERY rule for the user is
  # NOPASSWD, and macOS's own `%admin ALL=(ALL) ALL` never is.
  if ! sudo -n -l mkdir >/dev/null 2>&1; then
    info "Homebrew needs administrator rights; macOS will ask for your password"
    sudo -v || die "sudo is required to install Homebrew"
  fi
  NONINTERACTIVE=1 /bin/bash -c \
    "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi
# Again after a fresh install, which put brew where this shell cannot see it yet.
for p in /opt/homebrew/bin/brew /usr/local/bin/brew; do
  [ -x "$p" ] && eval "$("$p" shellenv)" && break
done
command -v brew >/dev/null 2>&1 || die "brew is still not on PATH"
# Once Xcode.app is installed it is the active developer directory, and until its
# license is accepted brew refuses every command ("You have not agreed to the Xcode
# license"). A re-run on a Mac whose first run installed Xcode stopped right here,
# at step 3 (claude-smhhb, 2026-12-13). A fresh Mac has no Xcode yet, so this is a no-op.
if [ -d /Applications/Xcode.app ] && ! xcodebuild -license check >/dev/null 2>&1; then
  info "accepting the Xcode license (brew will not run until it is)"
  sudo xcodebuild -license accept || die "could not accept the Xcode license: run  sudo xcodebuild -license accept"
fi

say "3/6  1Password and its CLI"
for c in 1password 1password-cli; do
  if brew list --cask "$c" >/dev/null 2>&1; then
    info "$c already installed"
  else
    brew install --cask "$c"
  fi
done

say "4/6  SSH agent for GitHub"
FORWARDED=0
if [ "${BOOTSTRAP_AGENT:-auto}" != local ] && [ -n "${SSH_CONNECTION:-}" ] \
   && [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "$SSH_AUTH_SOCK" ] && [ "$SSH_AUTH_SOCK" != "$OP_AGENT_SOCK" ]; then
  FORWARDED=1
  info "using the agent forwarded from the Mac you connected from; 1Password here is not needed yet"
fi
# Two interactive moments are unavoidable by nature: signing in to 1Password and
# turning on its SSH agent. Neither can be done without a human, so the script
# opens 1Password, says what to click, and waits (claude-smhhb: Ron chose
# "1Password agent + wait"; no private key is ever written to disk).
if [ "$FORWARDED" = 1 ]; then
  :
elif [ -S "$OP_AGENT_SOCK" ]; then
  info "agent socket is live"
else
  open -a 1Password 2>/dev/null || true
  cat <<'MANUAL'
   In the 1Password window that just opened:
     1. Sign in.
     2. Settings -> Developer -> "Use the SSH agent".
     3. Make sure the key that can read the private repo is in your vault.
MANUAL
  wait_until "the 1Password SSH agent" test -S "$OP_AGENT_SOCK" \
    || die "1Password SSH agent is not running yet — finish the steps above and re-run"
  info "agent socket is live"
fi

# Enabling the agent creates its socket; it does NOT point ssh at it. On a bare
# Mac there is no ~/.ssh/config yet either. Without this, git uses the default
# (empty) macOS agent and the clone dies with "Permission denied (publickey)".
if [ "$FORWARDED" = 0 ]; then
  export SSH_AUTH_SOCK="$OP_AGENT_SOCK"
  info "SSH_AUTH_SOCK -> 1Password agent"
fi
SSH_DIR="$HOME/.ssh"
mkdir -p "$SSH_DIR" && chmod 700 "$SSH_DIR"
# Make it permanent with 1Password's documented ssh config line. It is added only
# when no IdentityAgent is configured, at the top so it wins, and an existing
# config is otherwise kept as it is.
if ! grep -qi '^[[:space:]]*IdentityAgent' "$SSH_DIR/config" 2>/dev/null; then
  tmp="$SSH_DIR/config.bootstrap.$$"
  {
    # The forwarded-agent rule scripts/env/dotfiles.sh installs later: inside an SSH
    # login that carries an agent, use it. Without it the IdentityAgent below outranks
    # a forwarded agent, and a driven run's clone would ask a 1Password nobody signed in to.
    # shellcheck disable=SC2016  # expanded by the shell ssh runs
    printf '%s\n  IdentityAgent SSH_AUTH_SOCK\n' 'Match host * exec "[ -S ${SSH_AUTH_SOCK:-/nonexistent} ] && [ x${SSH_CONNECTION:+yes} = xyes ]"'
    printf 'Host *\n  IdentityAgent "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"\n\n'
    [ -f "$SSH_DIR/config" ] && cat "$SSH_DIR/config"
  } > "$tmp"
  mv "$tmp" "$SSH_DIR/config" && chmod 600 "$SSH_DIR/config"
  info "~/.ssh/config -> IdentityAgent is the 1Password agent"
fi
# GitHub's published ed25519 host key (api.github.com/meta, "ssh_keys"). Pinned so
# the first clone neither prompts nor trusts whatever answers on first use.
GITHUB_HOSTKEY='github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'
grep -qxF "$GITHUB_HOSTKEY" "$SSH_DIR/known_hosts" 2>/dev/null \
  || { printf '%s\n' "$GITHUB_HOSTKEY" >> "$SSH_DIR/known_hosts"; info "pinned github.com host key"; }

# The agent asks for approval before it signs. Over SSH that prompt appears on this
# Mac's screen and ssh just waits, and an approval given in one SSH login did not
# carry to the next (measured on a fresh Mac, 2026-12-13). Each attempt therefore
# holds its one prompt open for GITHUB_HOLD_SECS: killing it sooner withdraws the
# prompt before anyone can reach it, and the next attempt raises a fresh one. That
# is how a 20s attempt failed a whole 900s wait while its prompts were being approved.
GITHUB_HOLD_SECS="${BOOTSTRAP_GITHUB_HOLD_SECS:-180}"
# `ssh -T git@github.com` exits 1 even when GitHub accepts the key (it offers no shell),
# so under this script's `pipefail` a `ssh ... | grep -q` pipeline is ALWAYS false. Read
# the greeting instead of the exit status. That pipeline failed every dimsum run on
# 2026-12-13 while GitHub was answering "successfully authenticated" (claude-smhhb).
github_ok() {
  local out
  out="$(deadline "$GITHUB_HOLD_SECS" ssh -T -o BatchMode=yes -o ConnectTimeout=10 git@github.com 2>&1 || true)"
  case "$out" in *"successfully authenticated"*) return 0 ;; *) return 1 ;; esac
}
if [ "$FORWARDED" = 1 ]; then
  info "testing GitHub through the forwarded agent. A 1Password prompt, if any, appears on"
  info "the Mac you connected from; each one stays up ${GITHUB_HOLD_SECS}s."
else
  info "testing GitHub through the 1Password agent. If a 1Password prompt appears on"
  info "this Mac, approve it (allow it for all applications); each one stays up ${GITHUB_HOLD_SECS}s."
fi
wait_until "GitHub to accept the key" github_ok \
  || die "GitHub still refuses the key (BOOTSTRAP_AGENT=local uses this Mac's own 1Password)"
info "GitHub accepts the key"

say "5/6  Clone the harness"
if [ -d "$CLAUDE_DIR/.git" ]; then
  info "$CLAUDE_DIR already cloned — fast-forwarding"
  deadline 600 git -C "$CLAUDE_DIR" pull -q --ff-only || info "could not fast-forward; using the checkout as it is"
elif [ -e "$CLAUDE_DIR" ]; then
  # Installing or launching Claude Code creates ~/.claude before the harness is
  # cloned, and `git clone` refuses a non-empty destination — so the script died
  # here and init never ran (claude-5dbn0). Back the folder up, then turn it into
  # the checkout in place: tracked paths take the repo's version, and untracked
  # local state (sessions, credentials, caches) stays where it is.
  backup="$CLAUDE_DIR.pre-bootstrap.$(date +%Y%m%d-%H%M%S)"
  info "$CLAUDE_DIR exists but is not a clone — backing it up to $backup"
  cp -a "$CLAUDE_DIR" "$backup"
  git -C "$CLAUDE_DIR" init -q
  git -C "$CLAUDE_DIR" remote add origin "$REPO_SSH" 2>/dev/null \
    || git -C "$CLAUDE_DIR" remote set-url origin "$REPO_SSH"
  deadline 600 git -C "$CLAUDE_DIR" fetch -q origin || die "git fetch did not finish"
  git -C "$CLAUDE_DIR" checkout -q -f -B main origin/main
  git -C "$CLAUDE_DIR" branch -q --set-upstream-to=origin/main main
  info "checked out origin/main into the existing $CLAUDE_DIR"
else
  deadline 600 git clone "$REPO_SSH" "$CLAUDE_DIR" || die "git clone did not finish"
fi

# A driven run brought the age key: decrypt the bootstrap secrets now, so init finds
# them in place and never asks this Mac's 1Password for the key.
if [ -n "$_age_key" ]; then
  if [ -f "$CLAUDE_DIR/dotfiles/.env.secrets" ]; then
    info "bootstrap secrets already decrypted"
  else
    for f in sops age jq; do command -v "$f" >/dev/null 2>&1 || brew install "$f"; done
    SOPS_AGE_KEY="$_age_key" "$CLAUDE_DIR/skills/sync-env-secrets/bin/env-secrets" decrypt \
      || die "could not decrypt the bootstrap secrets with the key from stdin"
  fi
fi
_age_key=""

say "6/6  Name this Mac and hand off"
if [ -n "$MACHINE" ]; then
  case "$MACHINE" in
    *[!a-zA-Z0-9-]*) die "MACHINE must be letters, digits and dashes: $MACHINE" ;;
  esac
  if [ ! -f "$CLAUDE_DIR/vms/$MACHINE.sh" ]; then
    info "no profile vms/$MACHINE.sh — this Mac gets the base setup only"
    info "profiles that exist: $(cd "$CLAUDE_DIR/vms" && ls ./*.sh | sed 's|^\./||; s|\.sh$||' | tr '\n' ' ')"
  fi
  for k in ComputerName HostName LocalHostName; do
    if [ "$(scutil --get "$k" 2>/dev/null || true)" = "$MACHINE" ]; then
      info "$k already $MACHINE"
    else
      sudo scutil --set "$k" "$MACHINE" && info "$k -> $MACHINE"
    fi
  done
  export HOSTNAME_SHORT="$MACHINE"
else
  _h="$(hostname -s)"
  if [ -f "$CLAUDE_DIR/vms/$_h.sh" ]; then
    info "hostname $_h has a profile"
  else
    info "hostname $_h has no vms/$_h.sh profile — base setup only."
    info "To get a machine's setup instead, re-run with MACHINE=<name>."
  fi
fi

# init runs both halves: `init env` (Brewfile.<host>, shell, dotfiles, docker)
# and then `claude-setup init`. Handing off to claude-setup alone skipped the
# env half entirely, so a fresh Mac never got its Brewfile (claude-9k42z).
info "handing off to init (env, then claude-setup)"
init_rc=0; "$CLAUDE_DIR/init" --yes || init_rc=$?

# One pass, at the end, for what only a person at this Mac can do: system
# extensions, the default browser, and the Tailscale, Google Drive and Chrome
# sign-ins. Apple lets only MDM pre-approve them (claude-42cma). The steps that
# needed a sign-in failed the first time, so init runs once more after it.
say "Approvals"
appr_rc=0; bash "$CLAUDE_DIR/scripts/env/approvals.sh" run || appr_rc=$?
# 10/11 = something got done (11: some still pending), so a sign-in-dependent
# step that failed the first time can now succeed.
if [ "$init_rc" -ne 0 ] && { [ "$appr_rc" -eq 10 ] || [ "$appr_rc" -eq 11 ]; }; then
  info "running init again now that the sign-ins are done"
  init_rc=0; "$CLAUDE_DIR/init" --yes || init_rc=$?
fi
exit "$init_rc"
