#!/bin/bash
# hotspot.sh — share your Mac's internet as a Wi-Fi hotspot on a Realtek USB adapter
# (BrosTrend AC5L, RTL8811CU) on an Apple Silicon Mac.
#
# macOS has no driver for this adapter on Apple Silicon, so a small headless Debian VM
# (QEMU + Apple's Hypervisor.framework) takes over the USB adapter and runs Linux's in-kernel
# driver (rtw88_8821cu) plus hostapd and dnsmasq. The Mac's built-in Wi-Fi stays connected as
# the uplink; hotspot clients are NATed through the Mac's own connection.
#
#   ./hotspot.sh setup      one-time: install QEMU, download + provision the VM
#   ./hotspot.sh start      boot the VM and bring the hotspot up
#   ./hotspot.sh stop       shut the VM down (hotspot off)
#   ./hotspot.sh restart    stop + start (do this after editing hotspot.conf)
#   ./hotspot.sh status     hotspot state and connected clients
#   ./hotspot.sh logs [-f]  hotspot log from inside the VM
#   ./hotspot.sh ssh [cmd]  shell into the VM
#   ./hotspot.sh install    add a `hotspot` command so this works from any folder
#   ./hotspot.sh uninstall  remove that command
set -eu

# Resolve symlinks (the `hotspot` command installed by `install` is a symlink to this file)
SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
  link="$(readlink "$SELF")"
  case "$link" in /*) SELF="$link" ;; *) SELF="$(dirname "$SELF")/$link" ;; esac
done
HERE="$(cd "$(dirname "$SELF")" && pwd)"
SELF="$HERE/$(basename "$SELF")"
# What to tell the user to type: `hotspot` if installed on PATH, else ./hotspot.sh
PROG=./hotspot.sh
[ "$(basename "$0")" = hotspot ] && PROG=hotspot
CONF="$HERE/hotspot.conf"
GUEST="$HERE/guest"
VM="$HERE/vm"
IMG_NAME="debian-13-generic-arm64.qcow2"
IMG_URL="https://cloud.debian.org/images/cloud/trixie/latest"
DISK="$VM/disk.qcow2"
SEED="$VM/seed.iso"
KEY="$VM/ssh_key"
KNOWN_HOSTS="$VM/known_hosts"
PIDFILE="$VM/qemu.pid"
SERIAL_LOG="$VM/serial.log"
MONITOR="$VM/monitor.sock"
RUNTIME_CONF="$VM/runtime.conf"
QEMU_LOG="$VM/qemu.log"
SSH_PORT=22051          # VM's SSH, forwarded on 127.0.0.1 only
VM_MAC="52:54:00:68:73:01"
VM_LINK_MAC="52:54:00:68:73:02"   # 2nd NIC: host-only "Mac link" so the Mac can reach hotspot clients

say()  { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,/^set -eu/{/^set -eu/d;s/^# \{0,1\}//;p;}' "$SELF"; }

# KEY=value from hotspot.conf, taken literally (no shell expansion; one pair of quotes stripped)
conf_get() {
  local key="$1" def="${2-}" line val
  line="$( (grep -E "^[[:space:]]*$key[[:space:]]*=" "$CONF" 2>/dev/null || true) | tail -n 1)"
  [ -n "$line" ] || { printf '%s' "$def"; return 0; }
  val="$(printf '%s' "${line#*=}" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  case "$val" in
    \"*\") val="${val#\"}"; val="${val%\"}" ;;
    \'*\') val="${val#\'}"; val="${val%\'}" ;;
  esac
  printf '%s' "$val"
}

qemu_bin() { command -v qemu-system-aarch64 || die "QEMU not found - run: $PROG setup"; }

# Is a process alive? Uses ps, not kill -0, because QEMU runs as root when the Mac link is on.
alive() { [ -n "${1-}" ] && ps -p "$1" >/dev/null 2>&1; }

# Mac link: a host-only network between the Mac and the VM, plus a route on the Mac, so the Mac can
# reach hotspot clients directly (TCP and UDP). QEMU's vmnet needs root, so `start` asks for sudo.
mac_link()    { [ "$(conf_get MAC_LINK yes)" = yes ]; }
link_subnet() { conf_get LINK_SUBNET 192.168.77; }   # Mac = .1, VM = .100

mac_route_add() {
  local s l
  s="$(conf_get SUBNET 192.168.50)" l="$(link_subnet)"
  if ! ifconfig 2>/dev/null | grep -q "inet $l\."; then
    warn "the Mac has no address on $l.0/24 - the vmnet link didn't come up (see $QEMU_LOG)"
    return 1
  fi
  sudo route -q -n delete -net "$s.0/24" >/dev/null 2>&1 || true
  sudo route -q -n add -net "$s.0/24" "$l.100" >/dev/null || { warn "could not add the route to $s.0/24"; return 1; }
}

mac_route_del() {
  local s l
  s="$(conf_get SUBNET 192.168.50)" l="$(link_subnet)"
  route -n get "$s.1" 2>/dev/null | grep -q "gateway: $l.100" || return 0
  sudo route -q -n delete -net "$s.0/24" >/dev/null 2>&1 || true
}

vm_pid() {
  local p
  # QEMU writes its pidfile 0600; when it runs as root (Mac link) we may not be able to read it, so
  # fall back to sudo (cached credentials only) and then to finding the VM by its name.
  p="$(cat "$PIDFILE" 2>/dev/null || sudo -n cat "$PIDFILE" 2>/dev/null || true)"
  [ -n "$p" ] || p="$(pgrep -f -- '^[^ ]*qemu-system-aarch64 -name hotspot-vm' 2>/dev/null | head -n 1 || true)"
  alive "$p" || return 1
  case "$(ps -p "$p" -o comm= 2>/dev/null)" in *qemu*) echo "$p" ;; *) return 1 ;; esac
}

SSH_OPTS=(-F /dev/null -i "$KEY" -p "$SSH_PORT" -o IdentitiesOnly=yes -o ConnectTimeout=5
  -o ServerAliveInterval=5 -o ServerAliveCountMax=3
  -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$KNOWN_HOSTS" -o LogLevel=ERROR)
guest()     { ssh "${SSH_OPTS[@]}" -o BatchMode=yes hotspot@127.0.0.1 "$@"; }
guest_tty() { ssh "${SSH_OPTS[@]}" -t hotspot@127.0.0.1 "$@"; }

adapter_present() {
  local v p
  v=$(($(conf_get USB_VENDOR_ID 0x0bda))) p=$(($(conf_get USB_PRODUCT_ID 0xc811)))
  ioreg -p IOUSB -l -w0 | awk -v v="$v" -v p="$p" '
    /\+-o /{vv = ""; pp = ""} /"idVendor" = /{vv = $NF} /"idProduct" = /{pp = $NF}
    vv == v && pp == p {found = 1} END {exit !found}'
}

# ---------------------------------------------------------------- QEMU
qemu_args() {  # provision | run   -> sets ARGS
  local q share
  q="$(qemu_bin)"
  share="$(dirname "$q")/../share/qemu"
  [ -f "$share/edk2-aarch64-code.fd" ] || die "QEMU's UEFI firmware not found in $share"
  ARGS=("$q" -name hotspot-vm
    -machine virt -accel hvf -cpu host -smp 2 -m "$(conf_get VM_MEMORY_MB 512)"
    -bios "$share/edk2-aarch64-code.fd"
    -drive "if=virtio,file=$DISK,format=qcow2,discard=unmap,file.locking=off"
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22"
    -device "virtio-net-pci,netdev=net0,mac=$VM_MAC"
    -device virtio-rng-pci
    -display none
    -serial "file:$SERIAL_LOG"
    -monitor "unix:$MONITOR,server,nowait")
  if [ "$1" = provision ]; then
    ARGS+=(-drive "if=virtio,format=raw,readonly=on,file=$SEED")
  else
    ARGS+=(-device qemu-xhci,id=xhci
      -device "usb-host,bus=xhci.0,vendorid=$(conf_get USB_VENDOR_ID 0x0bda),productid=$(conf_get USB_PRODUCT_ID 0xc811)"
      -fw_cfg "name=opt/hotspot/run,file=$GUEST/hotspot-run.sh"
      -fw_cfg "name=opt/hotspot/conf,file=$RUNTIME_CONF"
      -pidfile "$PIDFILE")
    if mac_link; then  # DHCP pool .2-.99 is unused; the VM takes .100 statically
      ARGS+=(-netdev "vmnet-host,id=net1,start-address=$(link_subnet).1,end-address=$(link_subnet).99,subnet-mask=255.255.255.0"
        -device "virtio-net-pci,netdev=net1,mac=$VM_LINK_MAC")
    fi
  fi
}

# QEMU's own -daemonize forks after macOS's Objective-C runtime is up, which crashes. Instead,
# start it in a new session (no controlling terminal: closing the terminal or Ctrl-C won't kill it).
launch_vm() {
  local sudo=""
  mac_link && sudo="sudo -n"   # vmnet needs root; cmd_start cached the credentials with sudo -v
  : >"$QEMU_LOG"
  if [ -x /usr/bin/perl ]; then
    $sudo /usr/bin/perl -MPOSIX -e 'POSIX::setsid(); exec { $ARGV[0] } @ARGV or die "exec failed: $!\n"' "$@" \
      </dev/null >>"$QEMU_LOG" 2>&1 &
  else
    $sudo "$@" </dev/null >>"$QEMU_LOG" 2>&1 &
  fi
  LAUNCHED_PID=$!   # with sudo this is sudo's pid; QEMU's own pid comes from the pidfile
}

# ---------------------------------------------------------------- setup
write_default_conf() {
  local country pass
  country="$(system_profiler SPAirPortDataType 2>/dev/null | awk -F': ' '/Country Code/ {print $2; exit}')"
  [ -n "$country" ] || country="$(defaults read -g AppleLocale 2>/dev/null | sed -nE 's/^[a-z]+_([A-Z]{2}).*/\1/p')"
  [ -n "$country" ] || country=US
  pass="$(LC_ALL=C tr -dc 'a-km-z2-9' </dev/urandom 2>/dev/null | head -c 16 || true)"
  pass="$(printf '%s' "$pass" | sed -E 's/(....)(....)(....)(....)/\1-\2-\3-\4/')"
  # unique per Mac, so teammates' hotspots in the same room don't share a name
  tag="$(LC_ALL=C tr -dc 'A-HJ-NP-Z2-9' </dev/urandom 2>/dev/null | head -c 4 || true)"
  (umask 077 && cat >"$CONF" <<EOF
# Settings for hotspot (or ./hotspot.sh)  -  KEY=value, taken literally (no quotes needed, no comments after values).
# After editing, run: hotspot restart

# Network name and password (WPA2; password 8-63 characters)
SSID=MacHotspot-$tag
PASSPHRASE=$pass

# Wi-Fi regulatory country (2-letter code). Taken from your Mac's Wi-Fi during setup.
COUNTRY=$country

# BAND: 5 or 2.4.  CHANNEL: auto or a number.  WIDTH: auto, 20, 40 or 80 (MHz, 5 GHz only).
# auto picks a channel your country allows and that your Mac's own Wi-Fi isn't using.
BAND=5
CHANNEL=auto
WIDTH=auto

# First three numbers of the hotspot's network (the VM is .1, clients get .10-.250)
SUBNET=192.168.50

# Clients use your Mac's DNS servers. These public resolvers are only asked if those fail.
# Leave empty to never use them.
DNS_FALLBACK=1.1.1.1 9.9.9.9

# Stop the Mac from idle-sleeping while the hotspot runs (yes/no). Closing the lid still sleeps.
KEEP_AWAKE=yes

# Mac link (yes/no): let the Mac itself reach hotspot clients (e.g. a robot at 192.168.50.x), with
# TCP and UDP. Adds a host-only network (Mac = LINK_SUBNET.1, VM = LINK_SUBNET.100) and a route.
# Needs sudo at start. With no, clients still get internet, but the Mac can't reach them.
MAC_LINK=yes
LINK_SUBNET=192.168.77

# The USB adapter (BrosTrend AC5L = Realtek RTL8811CU) and the VM's memory
USB_VENDOR_ID=0x0bda
USB_PRODUCT_ID=0xc811
VM_MEMORY_MB=512
EOF
  )
  say "Created hotspot.conf (SSID MacHotspot-$tag, random password, country $country)."
}

download_image() {
  local tmp="$VM/$IMG_NAME.part" sum
  sum="$(curl -fsSL "$IMG_URL/SHA512SUMS" | awk -v f="$IMG_NAME" '$2 == f {print $1}')" || true
  [ -n "$sum" ] || die "couldn't fetch the Debian image checksum"
  say "Downloading the Debian 13 ARM64 cloud image (~430 MB)..."
  curl -fL --retry 3 -C - -o "$tmp" "$IMG_URL/$IMG_NAME" || die "download failed (re-run setup to resume)"
  printf '%s  %s\n' "$sum" "$tmp" | shasum -a 512 -c - >/dev/null || { rm -f "$tmp"; die "image checksum mismatch - re-run setup"; }
  mv "$tmp" "$VM/$IMG_NAME"
}

b64() { base64 <"$1" | tr -d '\n'; }

make_seed() {  # cloud-init NoCloud seed: user + SSH key, guest files, provisioning
  local d="$VM/seed"
  rm -rf "$d" "$SEED" && mkdir -p "$d"
  printf 'instance-id: hotspot-vm-%s\nlocal-hostname: hotspot-vm\n' "$(date +%s)" >"$d/meta-data"
  cat >"$d/user-data" <<EOF
#cloud-config
hostname: hotspot-vm
users:
  - name: hotspot
    gecos: Hotspot VM admin
    groups: [sudo]
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    shell: /bin/bash
    lock_passwd: true
    ssh_authorized_keys:
      - $(cat "$KEY.pub")
ssh_pwauth: false
disable_root: true
write_files:
  - path: /etc/systemd/system/hotspot.service
    permissions: "0644"
    encoding: b64
    content: $(b64 "$GUEST/hotspot.service")
  - path: /usr/local/sbin/hotspot-provision
    permissions: "0755"
    encoding: b64
    content: $(b64 "$GUEST/provision.sh")
  - path: /etc/modules-load.d/hotspot.conf
    permissions: "0644"
    content: |
      qemu_fw_cfg
runcmd:
  - [/usr/local/sbin/hotspot-provision]
power_state:
  mode: poweroff
  message: hotspot provisioning finished
  timeout: 120
  condition: true
EOF
  hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$SEED" "$d"
  rm -rf "$d"
}

provision_lines() { grep -a '\[hotspot-provision\]' "$SERIAL_LOG" | tr -d '\r' | sed 's/.*\[hotspot-provision\]/  -/'; }

cmd_setup() {
  local rebuild="${1-}" qpid shown=0 n end
  [ "$(uname -m)" = arm64 ] || warn "this was made for Apple Silicon Macs"
  case "$HERE" in *,*) die "the folder path can't contain commas (QEMU limitation): $HERE" ;; esac
  if ! command -v qemu-system-aarch64 >/dev/null; then
    command -v brew >/dev/null || die "install Homebrew first (https://brew.sh), then re-run setup"
    say "Installing QEMU with Homebrew..."
    brew install qemu
  fi
  mkdir -p "$VM"
  [ -f "$VM/$IMG_NAME" ] || download_image
  [ -f "$CONF" ] || write_default_conf
  [ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -C hotspot-vm -f "$KEY"

  if [ -f "$DISK" ] && [ "$rebuild" != --rebuild ]; then
    say "The VM is already set up ($PROG setup --rebuild starts it over). Next: $PROG start"
    return 0
  fi
  if vm_pid >/dev/null; then die "the VM is running - stop it first: $PROG stop"; fi
  rm -f "$DISK" "$KNOWN_HOSTS"
  (cd "$VM" && qemu-img create -q -f qcow2 -F qcow2 -b "$IMG_NAME" disk.qcow2 8G)
  make_seed

  say "Provisioning the VM: first boot installs hostapd, dnsmasq and the Realtek firmware (a few minutes)..."
  : >"$SERIAL_LOG"
  qemu_args provision
  "${ARGS[@]}" >"$VM/qemu-provision.log" 2>&1 &
  qpid=$!
  end=$((SECONDS + 1800))
  while kill -0 "$qpid" 2>/dev/null; do
    n="$(grep -ac '\[hotspot-provision\]' "$SERIAL_LOG" 2>/dev/null || true)"
    if [ "${n:-0}" -gt "$shown" ]; then
      provision_lines | sed -n "$((shown + 1)),${n}p"
      shown=$n
    fi
    if [ $SECONDS -ge $end ]; then kill "$qpid"; die "provisioning timed out - see $SERIAL_LOG"; fi
    sleep 2
  done
  wait "$qpid" || { cat "$VM/qemu-provision.log" >&2; die "QEMU failed during provisioning"; }
  provision_lines | sed -n "$((shown + 1)),\$p"
  grep -aq HOTSPOT_PROVISION_OK "$SERIAL_LOG" || die "provisioning failed - see $SERIAL_LOG"
  rm -f "$SEED"
  say "Setup complete. Start the hotspot with: $PROG start"
}

# ---------------------------------------------------------------- start / stop
validate_conf() {
  local ssid pass
  [ -f "$CONF" ] || die "hotspot.conf is missing - run: $PROG setup"
  ssid="$(conf_get SSID)" pass="$(conf_get PASSPHRASE)"
  [ -n "$ssid" ] && [ "$(printf '%s' "$ssid" | wc -c)" -le 32 ] || die "SSID in hotspot.conf must be 1-32 bytes"
  [ ${#pass} -ge 8 ] && [ ${#pass} -le 63 ] || die "PASSPHRASE in hotspot.conf must be 8-63 characters"
}

write_runtime_conf() {  # settings for the VM, plus the Mac's own Wi-Fi channel so the hotspot can avoid it
  local cur ub="" uc="" k
  cur="$(system_profiler SPAirPortDataType 2>/dev/null | awk '/Current Network Information:/ {f = 1} f && /Channel:/ {print; exit}')" || true
  uc="$(printf '%s' "$cur" | sed -nE 's/.*Channel: ([0-9]+).*/\1/p')"
  case "$cur" in *"(2GHz"*) ub=2.4 ;; *"(5GHz"*) ub=5 ;; *"(6GHz"*) ub=6 ;; esac
  (umask 077 && {
    for k in SSID PASSPHRASE COUNTRY BAND CHANNEL WIDTH SUBNET DNS_FALLBACK; do
      printf '%s=%s\n' "$k" "$(conf_get "$k")"
    done
    printf 'UPLINK_BAND=%s\nUPLINK_CHANNEL=%s\n' "$ub" "$uc"
    printf 'MAC_LINK=%s\nLINK_SUBNET=%s\nLINK_MAC=%s\n' "$(conf_get MAC_LINK yes)" "$(link_subnet)" "$VM_LINK_MAC"
  } >"$RUNTIME_CONF")
}

wait_ssh() {  # seconds
  local end=$((SECONDS + $1))
  while [ $SECONDS -lt $end ]; do
    guest true 2>/dev/null && return 0
    vm_pid >/dev/null || return 1
    sleep 1
  done
  return 1
}

wait_hotspot() {  # seconds
  local end=$((SECONDS + $1)) st
  while [ $SECONDS -lt $end ]; do
    st="$(guest 'sudo cat /run/hotspot/state 2>/dev/null' 2>/dev/null || true)"
    case "$st" in *STATE=up*) return 0 ;; esac
    sleep 2
  done
  return 1
}

cmd_start() {
  local pid
  [ -f "$DISK" ] || die "not set up yet - run: $PROG setup"
  if pid="$(vm_pid)"; then say "The hotspot VM is already running (pid $pid)."; cmd_status; return 0; fi
  validate_conf
  adapter_present || warn "the USB adapter isn't plugged in - the VM will pick it up as soon as you plug it in"
  write_runtime_conf
  if mac_link; then
    say "Mac link is on (MAC_LINK=yes): QEMU's vmnet network and the route need admin rights, so sudo may ask for your password."
    sudo -v || die "sudo failed - or set MAC_LINK=no in hotspot.conf to run without the Mac link"
  fi
  rm -f "$PIDFILE" "$MONITOR"
  qemu_args run
  launch_vm "${ARGS[@]}"
  pid=""
  for _ in 1 2 3 4 5 6 7 8 9 10; do   # QEMU writes its pidfile as soon as it starts
    sleep 1
    [ -f "$PIDFILE" ] && [ ! -r "$PIDFILE" ] && sudo -n chmod 644 "$PIDFILE" 2>/dev/null
    pid="$(vm_pid)" && break
    pid=""
    alive "$LAUNCHED_PID" || break
  done
  [ -n "$pid" ] || { cat "$QEMU_LOG" >&2; die "QEMU exited right after starting"; }
  if [ "$(conf_get KEEP_AWAKE yes)" = yes ]; then
    # caffeinate -w can't always watch a root-owned process, so it watches a small user-owned loop instead
    nohup /bin/bash -c 'while ps -p "$1" >/dev/null 2>&1; do sleep 10; done' _ "$pid" >/dev/null 2>&1 &
    nohup caffeinate -i -w $! >/dev/null 2>&1 &
  fi
  say "VM started (pid $pid). Waiting for the hotspot to come up..."
  wait_ssh 120 || { grep -v libusb_kernel_driver_active "$QEMU_LOG" | tail -n 20 >&2; die "the VM didn't answer within 2 minutes - see $SERIAL_LOG"; }
  if wait_hotspot 150; then
    mac_link && { mac_route_add || warn "the hotspot is up, but the Mac can't reach its clients"; }
    cmd_status
  else
    warn "the hotspot isn't up yet. Latest log lines:"
    guest 'sudo journalctl -u hotspot -n 25 --no-pager' || true
    grep -v libusb_kernel_driver_active "$QEMU_LOG" | tail -n 10 || true
    return 1
  fi
}

cmd_stop() {
  local pid end nudged
  pid="$(vm_pid)" || { say "The hotspot VM isn't running."; rm -f "$PIDFILE"; return 0; }
  say "Stopping the hotspot VM (pid $pid)..."
  guest 'sudo systemctl poweroff' >/dev/null 2>&1 || true
  end=$((SECONDS + 45)) nudged=""
  while alive "$pid" && [ $SECONDS -lt $end ]; do
    if [ -z "$nudged" ] && [ $SECONDS -ge $((end - 30)) ]; then  # still up after 15 s: ACPI power button
      { printf 'system_powerdown\n' | nc -U "$MONITOR" || printf 'system_powerdown\n' | sudo nc -U "$MONITOR"; } >/dev/null 2>&1 || true
      nudged=1
    fi
    sleep 1
  done
  if alive "$pid"; then
    warn "the VM didn't shut down cleanly; stopping QEMU"
    kill "$pid" 2>/dev/null || sudo kill "$pid" 2>/dev/null || true; sleep 2
    alive "$pid" && { kill -9 "$pid" 2>/dev/null || sudo kill -9 "$pid" 2>/dev/null || true; }
  fi
  rm -f "$PIDFILE"
  mac_route_del
  say "Hotspot is off."
}

# ---------------------------------------------------------------- install (a `hotspot` command on PATH)
bin_dir() {  # Homebrew's bin (always on PATH for Homebrew users, who need it for QEMU anyway), else ~/.local/bin
  local d
  d="$(brew --prefix 2>/dev/null)/bin"
  if [ -d "$d" ] && [ -w "$d" ]; then echo "$d"; else echo "$HOME/.local/bin"; fi
}

cmd_install() {
  local d; d="$(bin_dir)"
  mkdir -p "$d"
  if [ -e "$d/hotspot" ] && [ ! -L "$d/hotspot" ]; then die "$d/hotspot already exists and isn't ours - not touching it"; fi
  ln -sfn "$SELF" "$d/hotspot"
  say "Installed: $d/hotspot -> $SELF"
  case ":$PATH:" in *":$d:"*) ;; *) warn "$d isn't on your PATH - add it in ~/.zshrc: export PATH=\"$d:\$PATH\"" ;; esac
  say "From any folder you can now run: hotspot start | stop | status"
  say "(Keep this folder where it is - the command points to it. If you move it, run install again.)"
}

cmd_uninstall() {
  local d f
  for d in "$(bin_dir)" "$HOME/.local/bin" /opt/homebrew/bin /usr/local/bin; do
    f="$d/hotspot"
    if [ -L "$f" ] && [ "$(readlink "$f")" = "$SELF" ]; then rm -f "$f"; say "Removed $f"; fi
  done
}

# ---------------------------------------------------------------- status / logs / ssh
cmd_status() {
  local pid out
  pid="$(vm_pid)" || { say "Hotspot: OFF (VM not running). Start it with: $PROG start"; return 0; }
  out="$(guest 'sudo bash -s' <"$GUEST/status.sh" 2>/dev/null)" || { say "Hotspot VM: running (pid $pid), still booting"; return 0; }
  say "$out"
  case "$out" in *"Hotspot: ON"*) say "Password: $(conf_get PASSPHRASE)" ;; esac
  if mac_link; then
    local s r
    s="$(conf_get SUBNET 192.168.50)"
    r="$(route -n get "$s.1" 2>/dev/null | awk '/gateway:/ {g = $2} /interface:/ {i = $2} END {print g, i}')"
    case "$r" in
      "$(link_subnet).100 "*) say "Mac link: ON  the Mac reaches $s.0/24 via $r" ;;
      *) say "Mac link: route missing - the Mac can't reach clients. Run: $PROG restart" ;;
    esac
  fi
}

cmd_logs() {
  vm_pid >/dev/null || die "the hotspot VM isn't running"
  if [ "${1-}" = -f ]; then guest_tty 'sudo journalctl -u hotspot -f -n 50'; else guest 'sudo journalctl -u hotspot -n 100 --no-pager'; fi
}

cmd_ssh() {
  vm_pid >/dev/null || die "the hotspot VM isn't running"
  if [ $# -gt 0 ]; then guest_tty "$@"; else guest_tty; fi
}

case "${1-}" in
  setup) shift; cmd_setup "$@" ;;
  start) cmd_start ;;
  stop) cmd_stop ;;
  restart) cmd_stop; cmd_start ;;
  status) cmd_status ;;
  logs) shift; cmd_logs "$@" ;;
  ssh) shift; cmd_ssh "$@" ;;
  install) cmd_install ;;
  uninstall) cmd_uninstall ;;
  *) usage ;;
esac
