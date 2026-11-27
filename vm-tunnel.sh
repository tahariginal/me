#!/usr/bin/env bash
# vm-tunnel.sh — let the Oracle VM ("sonic") SSH into this 1337 session. No sudo needed.
#
#   ./vm-tunnel.sh           set up and open the tunnel (it keeps running in the background)
#   ./vm-tunnel.sh status    show whether the private sshd and the tunnel are running
#   ./vm-tunnel.sh stop      close the tunnel and stop the private sshd
#   ./vm-tunnel.sh remove    stop, then take the VM's key out of ~/.ssh/authorized_keys
#
# The VM can't reach this machine (school NAT), so this machine calls the VM and keeps the
# line open (ssh -R). Then, on the VM:  ssh -p 2222 <your 1337 login>@localhost
# Settings via env: VM_HOST (default sonic), PORT (default 2222).

set -uo pipefail

VM="${VM_HOST:-sonic}"
PORT="${PORT:-2222}"
STATE="$HOME/.config/vm-tunnel"
HOSTKEY="$STATE/host_ed25519"
SSHD_PID="$STATE/sshd.pid"
LOOP_PID="$STATE/tunnel.pid"
VM_KEY="$STATE/vm_key.pub"
PORTABLE="$STATE/openssh"            # Ubuntu's sshd unpacked here when the machine has none
AUTH="$HOME/.ssh/authorized_keys"
ME="$(id -un)"

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31mError: %s\033[0m\n' "$*" >&2; exit 1; }
alive() { [ -f "$1" ] && kill -0 "$(cat "$1")" 2>/dev/null; }
port_busy() { ss -Hltn "sport = :$PORT" 2>/dev/null | grep -q .; }

# ---- the VM's key ------------------------------------------------------------------------

drop_key() {   # remove every authorized_keys line that holds the VM's key
  [ -f "$VM_KEY" ] && [ -f "$AUTH" ] || return 0
  local blob; blob="$(awk '{print $2}' "$VM_KEY")"
  [ -n "$blob" ] || return 0
  grep -vF "$blob" "$AUTH" >"$AUTH.tmp"
  cat "$AUTH.tmp" >"$AUTH"; rm -f "$AUTH.tmp"
}

add_key() {
  say "Reading the VM's public key (ssh $VM)"
  if ! ssh -o ConnectTimeout=15 "$VM" 'cat ~/.ssh/id_ed25519.pub' >"$VM_KEY.new" \
     || ! grep -q '^ssh-ed25519 ' "$VM_KEY.new"; then
    rm -f "$VM_KEY.new"; die "could not read the key: check that 'ssh $VM' works from here"
  fi
  mv "$VM_KEY.new" "$VM_KEY"
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
  touch "$AUTH" && chmod 600 "$AUTH"
  drop_key   # also replaces a copy added by hand earlier
  printf 'from="127.0.0.1,::1" %s\n' "$(cat "$VM_KEY")" >>"$AUTH"
  say "VM key added to $AUTH (accepted only through the tunnel)"
}

# ---- a private sshd, run as you, on 127.0.0.1 only ---------------------------------------

find_sshd() {
  local c
  for c in /usr/sbin/sshd "$PORTABLE/usr/sbin/sshd"; do
    [ -x "$c" ] && { echo "$c"; return 0; }
  done
  return 1
}

fetch_sshd() {
  say "No sshd on this machine: unpacking Ubuntu's openssh-server into $PORTABLE (nothing is installed)"
  command -v apt-get >/dev/null && command -v dpkg-deb >/dev/null \
    || die "apt-get and dpkg-deb are needed to get an sshd without sudo"
  local tmp; tmp="$(mktemp -d)"
  if ! (cd "$tmp" && apt-get download -q openssh-server); then
    rm -rf "$tmp"; die "apt-get download openssh-server failed"
  fi
  mkdir -p "$PORTABLE" && dpkg-deb -x "$tmp"/openssh-server_*.deb "$PORTABLE"
  # Ubuntu's sshd links libwrap, which desktops often lack
  if ldd "$PORTABLE/usr/sbin/sshd" | grep -q 'libwrap.so.0 => not found'; then
    (cd "$tmp" && apt-get download -q libwrap0) && dpkg-deb -x "$tmp"/libwrap0_*.deb "$PORTABLE"
  fi
  rm -rf "$tmp"
}

lib_dirs() {   # library folders inside the unpacked package, for LD_LIBRARY_PATH
  [ -d "$PORTABLE" ] || return 0
  find "$PORTABLE" -name 'lib*.so*' -printf '%h\n' 2>/dev/null | sort -u | paste -sd: -
}

start_sshd() {
  if alive "$SSHD_PID"; then say "Private sshd already running (pid $(cat "$SSHD_PID"))"; return; fi
  if alive "$HOME/.sshd/sshd.pid"; then   # the one started by hand earlier: free its port
    kill "$(cat "$HOME/.sshd/sshd.pid")"; sleep 1
    say "Stopped the sshd from ~/.sshd (started by hand earlier; that folder can be deleted)"
  fi
  port_busy && die "port $PORT is already in use here; try: PORT=2223 $0"

  local sshd libs missing
  sshd="$(find_sshd)" || { fetch_sshd; sshd="$(find_sshd)" || die "could not get an sshd"; }
  libs="$(lib_dirs)"
  missing="$(LD_LIBRARY_PATH="$libs" ldd "$sshd" | awk '/not found/{print $1}')"
  [ -z "$missing" ] || die "sshd needs libraries this machine lacks: $missing"

  [ -f "$HOSTKEY" ] || ssh-keygen -q -t ed25519 -N '' -C "vm-tunnel@$(hostname)" -f "$HOSTKEY"
  local opts=(
    -f /dev/null -h "$HOSTKEY" -E "$STATE/sshd.log"
    -o "ListenAddress 127.0.0.1:$PORT"
    -o "PasswordAuthentication no"
    -o "PubkeyAuthentication yes"
    -o "AuthorizedKeysFile .ssh/authorized_keys"
    -o "Subsystem sftp internal-sftp"
    -o "PidFile $SSHD_PID"
  )
  # OpenSSH 9.8+ splits sshd into helpers: point an unpacked sshd at its own copies
  [ "$sshd" != /usr/sbin/sshd ] && [ -x "$PORTABLE/usr/lib/openssh/sshd-session" ] \
    && opts+=(-o "SshdSessionPath $PORTABLE/usr/lib/openssh/sshd-session")
  [ "$sshd" != /usr/sbin/sshd ] && [ -x "$PORTABLE/usr/lib/openssh/sshd-auth" ] \
    && opts+=(-o "SshdAuthPath $PORTABLE/usr/lib/openssh/sshd-auth")

  if [ -n "$libs" ]; then LD_LIBRARY_PATH="$libs" "$sshd" "${opts[@]}"; else "$sshd" "${opts[@]}"; fi \
    || die "sshd did not start: $(tail -3 "$STATE/sshd.log" 2>/dev/null)"
  local i; for i in 1 2 3 4 5; do alive "$SSHD_PID" && break; sleep 1; done
  alive "$SSHD_PID" || die "sshd stopped right away: $(tail -5 "$STATE/sshd.log" 2>/dev/null)"
  say "Private sshd listening on 127.0.0.1:$PORT ($sshd)"
}

# ---- the tunnel: this machine calls the VM and keeps the line open -----------------------

start_tunnel() {
  if alive "$LOOP_PID"; then say "Tunnel already running (pid $(cat "$LOOP_PID"))"; return; fi
  say "Opening the tunnel: VM localhost:$PORT -> this machine 127.0.0.1:$PORT"
  nohup bash -c '
    while :; do
      ssh -N -o BatchMode=yes -o ExitOnForwardFailure=yes \
          -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
          -R "127.0.0.1:$1:127.0.0.1:$1" "$2"
      echo "$(date "+%F %T") tunnel closed, reconnecting in 10 s"
      sleep 10
    done' vm-tunnel "$PORT" "$VM" >>"$STATE/tunnel.log" 2>&1 </dev/null &
  echo $! >"$LOOP_PID"
}

check() {   # log in from the VM, through the tunnel, back to here
  say "Testing from the VM: ssh -p $PORT $ME@localhost"
  local i
  for i in $(seq 1 10); do
    ssh -o BatchMode=yes -o ConnectTimeout=10 "$VM" \
      "ssh -p $PORT -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new $ME@localhost true" \
      2>/dev/null && return 0
    sleep 3
  done
  return 1
}

stop_all() {
  if alive "$LOOP_PID"; then
    local p kids; p="$(cat "$LOOP_PID")"; kids="$(pgrep -P "$p")"
    kill "$p" 2>/dev/null
    [ -n "$kids" ] && kill $kids 2>/dev/null
    say "Tunnel closed"
  fi
  rm -f "$LOOP_PID"
  if alive "$SSHD_PID"; then kill "$(cat "$SSHD_PID")"; say "Private sshd stopped"; fi
  rm -f "$SSHD_PID"
}

status() {
  if alive "$SSHD_PID"; then echo "sshd:   running (pid $(cat "$SSHD_PID")) on 127.0.0.1:$PORT"; else echo "sshd:   stopped"; fi
  if alive "$LOOP_PID"; then echo "tunnel: running (pid $(cat "$LOOP_PID")) to $VM"; else echo "tunnel: stopped"; fi
  [ -f "$STATE/tunnel.log" ] && { echo "--- last lines of $STATE/tunnel.log"; tail -5 "$STATE/tunnel.log"; }
  [ -f "$STATE/sshd.log" ] && { echo "--- last lines of $STATE/sshd.log"; tail -5 "$STATE/sshd.log"; }
  return 0
}

mkdir -p "$STATE" && chmod 700 "$STATE"
case "${1:-up}" in
  up)
    add_key; start_sshd; start_tunnel
    if check; then
      say "Done. The VM can log in with:  ssh -p $PORT $ME@localhost"
      echo "    It stays open in the background (and reconnects). Close it with: $0 stop"
    else
      printf '\033[31mThe VM could not log in yet.\033[0m Details:\n'; status
      exit 1
    fi ;;
  status) status ;;
  stop) stop_all ;;
  remove) stop_all; drop_key; say "VM key removed from $AUTH" ;;
  -h|--help) sed -n '2,11p' "$0" ;;
  *) die "unknown option: $1 (use --help)" ;;
esac
