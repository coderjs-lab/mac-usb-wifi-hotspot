#!/bin/bash
# hotspot-run.sh — runs INSIDE the hotspot VM as the main process of hotspot.service.
#
# The Mac hands this script and the settings to the VM at every boot (QEMU fw_cfg), so editing
# it on the Mac and running `./hotspot.sh restart` is all it takes to change the hotspot.
#
# Steps: find the USB Wi-Fi adapter -> pick a channel the regulatory domain allows ->
#        address + firewall/NAT -> dnsmasq (DHCP + DNS) -> hostapd (the access point).
# Client traffic leaves through the VM's uplink, which QEMU connects to the Mac's internet.
set -u

RUN=/run/hotspot
SLIRP_NET=10.0.2.0/24   # QEMU user-mode network; 10.0.2.2 = the Mac's localhost, 10.0.2.3 = Mac's DNS

# ---------- settings (KEY=value lines, values taken literally) ----------
SSID=MacBook-Hotspot PASSPHRASE= COUNTRY=US BAND=5 CHANNEL=auto WIDTH=auto
SUBNET=192.168.50 DNS_FALLBACK= UPLINK_BAND= UPLINK_CHANNEL=
MAC_LINK=no LINK_SUBNET=192.168.77 LINK_MAC=
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in '' | '#'*) continue ;; esac
  key="${line%%=*}" val="${line#*=}"
  case "$key" in
    SSID | PASSPHRASE | COUNTRY | BAND | CHANNEL | WIDTH | SUBNET | DNS_FALLBACK | UPLINK_BAND | UPLINK_CHANNEL | \
      MAC_LINK | LINK_SUBNET | LINK_MAC)
      printf -v "$key" '%s' "$val" ;;
  esac
done <"$RUN/hotspot.conf"
GW="$SUBNET.1"
IF="" DRV="" LINKIF=""

log()  { echo "hotspot: $*"; }
warn() { echo "hotspot: WARNING: $*"; }
write_state() {  # state [band channel width]
  printf 'STATE=%s\nIFACE=%s\nDRIVER=%s\nSSID=%s\nBAND=%s\nCHANNEL=%s\nWIDTH=%s\nGATEWAY=%s\nLINK=%s\n' \
    "$1" "$IF" "$DRV" "$SSID" "${2-}" "${3-}" "${4-}" "$GW" "${LINKIF:+$LINKIF $LINK_SUBNET.100}" \
    >"$RUN/state.new" && mv -f "$RUN/state.new" "$RUN/state"
}
die() { echo "hotspot: ERROR: $*"; write_state error; exit 1; }

[ ${#PASSPHRASE} -ge 8 ] && [ ${#PASSPHRASE} -le 63 ] || die "PASSPHRASE must be 8-63 characters"
case "$CHANNEL" in '' | *[!0-9]*) CHANNEL=auto ;; esac
case "$UPLINK_CHANNEL" in *[!0-9]*) UPLINK_CHANNEL= ;; esac
case "$BAND" in 2 | 2.4 | 24 | 2.4GHz | 2.4ghz) BAND=2.4 ;; *) BAND=5 ;; esac

# ---------- 1. the USB Wi-Fi adapter ----------
wifi_iface() {
  local d
  for d in /sys/class/net/*; do [ -e "$d/phy80211" ] && { echo "${d##*/}"; return 0; }; done
  return 1
}
write_state waiting-adapter
for _ in $(seq 1 60); do IF="$(wifi_iface)" && break; IF=""; sleep 1; done
if [ -z "$IF" ]; then
  usb="$(lsusb 2>/dev/null | grep -v 'root hub')"
  [ -n "$usb" ] && die "USB device attached but no Wi-Fi interface appeared (driver/firmware problem): $usb / $(dmesg | grep -iE 'rtw|firmware' | tail -n 5 | tr '\n' ' ')"
  die "no USB Wi-Fi adapter in the VM - is it plugged into the Mac?"
fi
PHY="$(basename "$(readlink -f "/sys/class/net/$IF/phy80211")")"
DRV="$(basename "$(readlink -f "/sys/class/net/$IF/device/driver")" 2>/dev/null)"
log "adapter: $IF ($PHY, driver ${DRV:-unknown})"

UPLINK=""
for _ in $(seq 1 30); do
  UPLINK="$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')"
  [ -n "$UPLINK" ] && break
  sleep 1
done
[ -n "$UPLINK" ] || die "the VM has no uplink (no default route)"

# ---------- 1b. the Mac link: host-only NIC so the Mac can reach hotspot clients ----------
# The Mac routes SUBNET.0/24 via LINK_SUBNET.100 (this VM). Nothing is NATed on this path, so the
# robots see the Mac's real link address (LINK_SUBNET.1) and can also open connections to it.
if [ "$MAC_LINK" = yes ] && [ -n "$LINK_MAC" ]; then
  for _ in $(seq 1 10); do
    for d in /sys/class/net/*; do
      [ "$(cat "$d/address" 2>/dev/null)" = "$LINK_MAC" ] && LINKIF="${d##*/}"
    done
    [ -n "$LINKIF" ] && break
    sleep 1
  done
  if [ -n "$LINKIF" ]; then
    ip link set "$LINKIF" up
    ip addr flush dev "$LINKIF"
    ip addr add "$LINK_SUBNET.100/24" dev "$LINKIF" || die "could not assign $LINK_SUBNET.100/24 to $LINKIF"
    log "Mac link: $LINKIF $LINK_SUBNET.100 (the Mac is $LINK_SUBNET.1)"
  else
    warn "MAC_LINK=yes but no NIC with MAC $LINK_MAC - the Mac won't be able to reach clients"
  fi
fi
LINK_RULES=""
if [ -n "$LINKIF" ]; then
  LINK_RULES="iifname \"$LINKIF\" oifname \"$IF\" ip saddr $LINK_SUBNET.0/24 ip daddr $SUBNET.0/24 accept
    iifname \"$IF\" oifname \"$LINKIF\" ip saddr $SUBNET.0/24 ip daddr $LINK_SUBNET.0/24 accept"
fi

# ---------- 2. regulatory domain + channel ----------
rfkill unblock wifi 2>/dev/null
iw reg set "$COUNTRY" 2>/dev/null || warn "could not request regulatory country $COUNTRY"
sleep 2
PHYINFO="$(iw phy "$PHY" info)"
log "regulatory: $(iw reg get 2>/dev/null | grep -E '^(global|phy|country)' | tr '\n' ' ')"

chan_ok() {  # channel exists and may be used to start an access point (not disabled / no-IR / radar)
  local l
  l="$(printf '%s\n' "$PHYINFO" | grep -E "MHz \[$1\]" | head -n 1)"
  [ -n "$l" ] || return 1
  case "$l" in *disabled* | *"no IR"* | *radar* | *passive* | *"no IBSS"*) return 1 ;; esac
}
all_ok() { local c; for c in "$@"; do chan_ok "$c" || return 1; done; }
has() { printf '%s\n' "$PHYINFO" | grep -qF -- "$1"; }
block80() {  # the four 20 MHz channels of the 80 MHz block containing 5 GHz channel $1
  local c=$1 s
  if [ "$c" -ge 36 ] && [ "$c" -le 64 ]; then s=$((36 + (c - 36) / 16 * 16))
  elif [ "$c" -ge 100 ] && [ "$c" -le 144 ]; then s=$((100 + (c - 100) / 16 * 16))
  elif [ "$c" -ge 149 ] && [ "$c" -le 161 ]; then s=149
  else return 0; fi
  echo "$s $((s + 4)) $((s + 8)) $((s + 12))"
}
ht40_plus() {  # 0 if channel $1's 40 MHz partner is above it
  local c=$1
  if [ "$c" -ge 149 ]; then [ $((((c - 1) / 4) % 2)) -eq 1 ]; else [ $(((c / 4) % 2)) -eq 1 ]; fi
}
pair40() { [ "$1" -eq 165 ] && return 0; if ht40_plus "$1"; then echo "$1 $(($1 + 4))"; else echo "$(($1 - 4)) $1"; fi; }

pick_5() {  # $1=1: avoid the 80 MHz block the Mac's own Wi-Fi uses
  local c avoid=" "
  [ "$1" = 1 ] && [ "$UPLINK_BAND" = 5 ] && [ -n "$UPLINK_CHANNEL" ] && avoid=" $(block80 "$UPLINK_CHANNEL") "
  for c in 36 149 44 157 40 153 48 161 165; do
    chan_ok "$c" || continue
    case "$avoid" in *" $c "*) continue ;; esac
    echo "$c"; return 0
  done
  return 1
}
pick_24() {  # among 1/6/11, farthest from the Mac's own 2.4 GHz channel
  local order="6 1 11" c
  if [ "$UPLINK_BAND" = 2.4 ] && [ -n "$UPLINK_CHANNEL" ]; then
    if [ "$UPLINK_CHANNEL" -le 3 ]; then order="11 6 1"; elif [ "$UPLINK_CHANNEL" -le 8 ]; then order="1 11 6"; else order="1 6 11"; fi
  fi
  for c in $order; do chan_ok "$c" && { echo "$c"; return 0; }; done
  return 1
}
width_for() {  # band channel requested-width -> widest width that's allowed and supported
  local band=$1 c=$2 req=$3 b
  [ "$band" = 5 ] || { echo 20; return; }   # 40 MHz on 2.4 GHz hurts more than it helps
  if [ "$req" = auto ] || [ "$req" = 80 ]; then
    b="$(block80 "$c")"
    [ -n "$b" ] && has "VHT Capabilities" && all_ok $b && { echo 80; return; }
  fi
  if [ "$req" != 20 ]; then
    b="$(pair40 "$c")"
    [ -n "$b" ] && has "HT20/HT40" && all_ok $b && { echo 40; return; }
  fi
  echo 20
}

band="$BAND" ch=""
if [ "$CHANNEL" != auto ]; then
  if chan_ok "$CHANNEL"; then
    ch="$CHANNEL"; if [ "$ch" -le 14 ]; then band=2.4; else band=5; fi
  else
    warn "channel $CHANNEL can't be used for an access point here - choosing automatically"
  fi
fi
if [ -z "$ch" ] && [ "$band" = 5 ]; then
  ch="$(pick_5 1 || pick_5 0)" || { ch=""; warn "no 5 GHz channel allows an access point under this regulatory domain - using 2.4 GHz"; band=2.4; }
fi
[ -n "$ch" ] || ch="$(pick_24)" || die "no usable channel found"
plan=("$band $ch $(width_for "$band" "$ch" "$WIDTH")")
case "${plan[0]}" in *" 20") ;; *) plan+=("$band $ch 20") ;; esac   # fallback: same channel, 20 MHz
if [ "$band" = 5 ] && c24="$(pick_24)"; then plan+=("2.4 $c24 20"); fi # last resort: 2.4 GHz

# ---------- 3. address, forwarding, firewall + NAT ----------
ip link set "$IF" down 2>/dev/null
ip addr flush dev "$IF"
ip addr add "$GW/24" dev "$IF" || die "could not assign $GW/24 to $IF"
sysctl -qw net.ipv4.ip_forward=1
nft delete table inet hotspot 2>/dev/null
nft delete table ip hotspot_nat 2>/dev/null
nft -f - <<EOF || die "could not load the firewall/NAT rules"
table inet hotspot {
  chain input {
    type filter hook input priority filter; policy accept;
    iifname "$IF" ct state established,related accept
    iifname "$IF" udp dport { 53, 67 } accept
    iifname "$IF" tcp dport 53 accept
    iifname "$IF" icmp type echo-request accept
    iifname "$IF" drop
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
    ct state established,related accept
    iifname "$IF" ip daddr $SLIRP_NET drop
    $LINK_RULES
    iifname "$IF" oifname "$UPLINK" ip saddr $SUBNET.0/24 accept
  }
}
table ip hotspot_nat {
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    oifname "$UPLINK" ip saddr $SUBNET.0/24 masquerade
  }
}
EOF

# ---------- 4. DHCP + DNS (DNS goes to the Mac's resolvers via QEMU, then any fallbacks) ----------
dns=(--server=10.0.2.3)
for s in $DNS_FALLBACK; do dns+=("--server=$s"); done
dnsmasq --keep-in-foreground --conf-file=/dev/null --no-hosts --no-resolv --strict-order "${dns[@]}" \
  --interface="$IF" --bind-dynamic --except-interface=lo \
  --dhcp-range="$SUBNET.10,$SUBNET.250,255.255.255.0,12h" \
  --dhcp-option=option:router,"$GW" --dhcp-option=option:dns-server,"$GW" \
  --dhcp-authoritative --dhcp-leasefile="$RUN/dnsmasq.leases" \
  --domain-needed --bogus-priv --cache-size=1000 --log-facility=- &
sleep 1
kill -0 $! 2>/dev/null || die "dnsmasq failed to start"

# ---------- 5. the access point ----------
write_hostapd_conf() {  # band channel width
  local band=$1 c=$2 w=$3 ht="" vht=""
  has "RX HT20 SGI" && ht="[SHORT-GI-20]"
  if [ "$w" -ge 40 ]; then
    if ht40_plus "$c"; then ht="[HT40+]$ht"; else ht="[HT40-]$ht"; fi
    has "RX HT40 SGI" && ht="$ht[SHORT-GI-40]"
  fi
  has "short GI (80 MHz)" && vht="[SHORT-GI-80]"
  {
    echo "interface=$IF"
    echo "driver=nl80211"
    echo "ctrl_interface=$RUN/hostapd"
    echo "ssid2=$(printf '%s' "$SSID" | od -An -tx1 | tr -d ' \n')"
    echo "utf8_ssid=1"
    echo "country_code=$COUNTRY"
    echo "ieee80211d=1"
    if [ "$band" = 5 ]; then echo "hw_mode=a"; else echo "hw_mode=g"; fi
    echo "channel=$c"
    echo "beacon_int=100"
    echo "dtim_period=2"
    echo "max_num_sta=32"
    echo "wmm_enabled=1"
    echo "ieee80211n=1"
    echo "ht_capab=$ht"
    if [ "$band" = 5 ] && has "VHT Capabilities"; then
      echo "ieee80211ac=1"
      echo "vht_capab=$vht"
      if [ "$w" = 80 ]; then
        set -- $(block80 "$c")
        echo "vht_oper_chwidth=1"
        echo "vht_oper_centr_freq_seg0_idx=$(($1 + 6))"
      else
        echo "vht_oper_chwidth=0"
      fi
    fi
    echo "auth_algs=1"
    echo "wpa=2"
    echo "wpa_key_mgmt=WPA-PSK"
    echo "rsn_pairwise=CCMP"
    echo "wpa_passphrase=$PASSPHRASE"
  } >"$RUN/hostapd.conf"
  chmod 600 "$RUN/hostapd.conf"
}

HOSTAPD_PID=""
try_ap() {  # band channel width -> 0 once the AP is beaconing (hostapd keeps running)
  local band=$1 c=$2 w=$3 st
  log "starting access point \"$SSID\": $band GHz, channel $c, $w MHz"
  write_state starting "$band" "$c" "$w"
  write_hostapd_conf "$band" "$c" "$w"
  hostapd "$RUN/hostapd.conf" &
  HOSTAPD_PID=$!
  for _ in $(seq 1 45); do
    sleep 1
    if ! kill -0 "$HOSTAPD_PID" 2>/dev/null; then
      wait "$HOSTAPD_PID"; st=$?
      warn "hostapd exited (status $st) with $band GHz / channel $c / $w MHz"
      return 1
    fi
    hostapd_cli -p "$RUN/hostapd" -i "$IF" status 2>/dev/null | grep -q '^state=ENABLED' && return 0
  done
  warn "access point didn't come up within 45 s"
  kill "$HOSTAPD_PID" 2>/dev/null; wait "$HOSTAPD_PID" 2>/dev/null
  return 1
}

for p in "${plan[@]}"; do
  set -- $p
  if try_ap "$1" "$2" "$3"; then
    write_state up "$1" "$2" "$3"
    log "UP: \"$SSID\" on $1 GHz channel $2 ($3 MHz) via $IF; clients get $SUBNET.10-250, internet via $UPLINK"
    wait "$HOSTAPD_PID"
    die "hostapd stopped (status $?) - restarting"
  fi
done
die "could not start the access point with any configuration"
