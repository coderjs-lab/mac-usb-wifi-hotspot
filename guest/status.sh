#!/bin/bash
# status.sh — piped into the VM by `./hotspot.sh status`; prints hotspot state and clients.
S=/run/hotspot/state
if [ ! -r "$S" ]; then echo "Hotspot: starting (service $(systemctl is-active hotspot))"; exit 0; fi
while IFS= read -r l; do
  k=${l%%=*} v=${l#*=}
  case $k in STATE | IFACE | DRIVER | SSID | BAND | CHANNEL | WIDTH | GATEWAY | LINK) printf -v "$k" '%s' "$v" ;; esac
done <"$S"
LINK=${LINK-}
case $STATE in
  up) echo "Hotspot: ON  \"$SSID\"  ($BAND GHz, channel $CHANNEL, $WIDTH MHz)" ;;
  starting) echo "Hotspot: starting (trying $BAND GHz channel $CHANNEL)"; exit 0 ;;
  waiting-adapter) echo "Hotspot: waiting for the USB Wi-Fi adapter (is it plugged in?)"; exit 0 ;;
  *) echo "Hotspot: $STATE - see ./hotspot.sh logs"; exit 0 ;;
esac
echo "Adapter: $IFACE (Linux driver $DRIVER), gateway $GATEWAY"
[ -n "$LINK" ] && echo "VM side of the Mac link: $LINK"
dump=$(iw dev "$IFACE" station dump 2>/dev/null)
echo "Clients: $(printf '%s\n' "$dump" | grep -c '^Station')"
printf '%s\n' "$dump" | awk '/^Station/ {m = $2} /^\tsignal:/ {s = $2} /connected time:/ {print m, s, $3}' |
  while read -r m s t; do
    l=$(awk -v m="$m" '$2 == m {print $3, $4; exit}' /run/hotspot/dnsmasq.leases 2>/dev/null)
    printf '  %s  %-15s %-22s signal %s dBm, connected %ss\n' "$m" "${l%% *}" "${l#* }" "$s" "$t"
  done
