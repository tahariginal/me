#!/usr/bin/env bash
# laptop-ssh.sh — let the Oracle VM ("sonic") SSH into this laptop over Tailscale. One run, then reboots are fine.
#
#   ./laptop-ssh.sh           set everything up, then test a login from the VM
#   ./laptop-ssh.sh remove    take the VM's key out of ~/.ssh/authorized_keys
#
# Run it on the laptop as yourself, without sudo: it asks for your password when it needs it.
# It installs the SSH server if needed, allows keys only (no password logins), and accepts the
# VM's key only from the VM's Tailscale address. Safe to run again.
# Settings via env: VM_NAME (the VM in Tailscale, default sonic), VM_HOST (how you ssh to it, default sonic).

set -uo pipefail

VM_NAME="${VM_NAME:-sonic}"
VM_HOST="${VM_HOST:-sonic}"
# The VM's public key. Public keys are safe to publish: only the VM holds the private half.
VM_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBj6Z7DUn9xRftoFLn1iaf1tSv0bJ93ATgXrGIAHwe+K"
AUTH="$HOME/.ssh/authorized_keys"
CONF=/etc/ssh/sshd_config.d/00-keys-only.conf
ME="$(id -un)"

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31mError: %s\033[0m\n' "$*" >&2; exit 1; }

drop_key() {   # remove every authorized_keys line that holds the VM's key
  [ -f "$AUTH" ] || return 0
  local tmp; tmp="$(mktemp)" || die "mktemp failed"
  grep -vF "${VM_KEY#* }" "$AUTH" >"$tmp"
  [ $? -le 1 ] || { rm -f "$tmp"; die "could not read $AUTH"; }
  cat "$tmp" >"$AUTH" || die "could not write $AUTH (your keys are saved in $tmp)"
  rm -f "$tmp"
}

find_vm() {
  command -v tailscale >/dev/null || die "Tailscale is not installed here: https://tailscale.com/download"
  VM_IP="$(tailscale ip -4 "$VM_NAME" 2>/dev/null | head -1)"
  [ -n "$VM_IP" ] || die "Tailscale can't find '$VM_NAME'. Is it up? Try: sudo tailscale up"
  if grep -qxF "$VM_IP" <<<"$(tailscale ip -4 2>/dev/null)"; then
    die "this is the VM itself. Run the script on the laptop."
  fi
}

add_key() {
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh" || die "could not prepare ~/.ssh"
  touch "$AUTH" && chmod 600 "$AUTH" || die "could not prepare $AUTH"
  drop_key   # also replaces a copy added by hand earlier, or one with an old address
  [ -z "$(tail -c1 "$AUTH")" ] || echo >>"$AUTH"   # last line had no newline
  printf 'from="%s" %s vm-sonic\n' "$VM_IP" "$VM_KEY" >>"$AUTH" || die "could not write $AUTH"
  say "The VM's key is in $AUTH (accepted only from the VM)"
}

find_sshd() { command -v sshd || { [ -x /usr/sbin/sshd ] && echo /usr/sbin/sshd; }; }

setup_server() {
  say "SSH server (your laptop password may be asked)"
  sudo -v || die "sudo is needed to install and start the SSH server"
  # Written before the install, so the server never runs with password logins on
  sudo mkdir -p /etc/ssh/sshd_config.d || die "could not create /etc/ssh/sshd_config.d"
  printf '# Added by laptop-ssh.sh\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' \
    | sudo tee "$CONF" >/dev/null || die "could not write $CONF"

  if ! find_sshd >/dev/null; then
    if command -v apt-get >/dev/null; then
      sudo apt-get update -q || say "apt update had errors, trying the install anyway"
      sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends openssh-server
    elif command -v dnf >/dev/null; then sudo dnf install -y openssh-server
    elif command -v pacman >/dev/null; then sudo pacman -S --needed --noconfirm openssh
    else die "unknown package manager: install the OpenSSH server by hand, then run this again"
    fi || die "installing the SSH server failed (see above)"
  fi

  local sshd unit; sshd="$(find_sshd)" || die "sshd is still missing after the install"
  sudo mkdir -p /run/sshd   # sshd's own config check needs it on Debian/Ubuntu
  sudo "$sshd" -t || die "the SSH server config has an error (see above)"
  # Not a pipe: grep -q leaves at the first match, and pipefail would then report a failure
  grep -qx 'passwordauthentication no' <<<"$(sudo "$sshd" -T 2>/dev/null)" \
    || die "password logins are still on: /etc/ssh/sshd_config does not read $CONF. Until that is fixed, stop the server: sudo systemctl stop ssh"

  if systemctl cat ssh.service >/dev/null 2>&1; then unit=ssh; else unit=sshd; fi
  sudo systemctl enable "$unit" && sudo systemctl restart "$unit" || die "could not start $unit: systemctl status $unit"
  for _ in 1 2 3 4 5; do
    (exec 3<>/dev/tcp/127.0.0.1/22) 2>/dev/null && { say "SSH server is running, and starts by itself at boot"; return 0; }
    sleep 1
  done
  die "$unit started, but nothing answers on port 22: systemctl status $unit"
}

check() {   # tell the VM our username; it then logs in back to here
  say "Testing a login from the VM"
  local out
  # shellcheck disable=SC2088  # the VM expands the ~
  out="$(ssh -o ConnectTimeout=15 "$VM_HOST" "~/.local/bin/hop user laptop $ME" </dev/null 2>&1)"
  printf '%s\n' "$out" | tail -3
  grep -q 'hop laptop' <<<"$out"
}

[ "$(id -u)" -ne 0 ] || die "run it as yourself, without sudo"
case "${1:-up}" in
  up)
    find_vm; add_key; setup_server
    if check; then
      say "Done. On the VM:  hop laptop"
    else
      printf '\n\033[33mThis laptop is ready, but the test from here did not go through.\033[0m\n'
      echo "On the VM, run:  hop user laptop $ME"
      exit 1
    fi ;;
  remove)
    drop_key; say "The VM's key is out of $AUTH"
    echo "    To stop the SSH server too:  sudo systemctl disable --now ssh.socket ssh   (sshd on Fedora/Arch)" ;;
  -h|--help) sed -n '2,11p' "$0" ;;
  *) die "unknown option: $1 (use --help)" ;;
esac
