#!/bin/bash
# provision.sh — one-time setup inside the hotspot VM, run by cloud-init on its first boot.
# Progress lines go to the serial console so `./hotspot.sh setup` on the Mac can show them.
set -eu
# (stdout also reaches the console via cloud-init, so only the direct serial write carries the tag)
log() { echo "provision: $*"; echo "[hotspot-provision] $*" >/dev/ttyAMA0 2>/dev/null || true; }
trap 'log "FAILED (line $LINENO) - see /var/log/cloud-init-output.log inside the VM"' ERR
export DEBIAN_FRONTEND=noninteractive
apt=(apt-get -y -q -o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

log "enabling Debian's non-free-firmware section (the Realtek firmware lives there)"
if [ -f /etc/apt/sources.list.d/debian.sources ]; then
  sed -i -E '/^Components:/{/non-free-firmware/!s/$/ non-free-firmware/}' /etc/apt/sources.list.d/debian.sources
fi
if [ -f /etc/apt/sources.list ]; then
  sed -i -E '/^deb(-src)?[[:space:]]/{/non-free-firmware/!s/$/ non-free-firmware/}' /etc/apt/sources.list
fi

log "updating package lists"
"${apt[@]}" update
log "upgrading the base system"
"${apt[@]}" full-upgrade
log "installing hostapd, dnsmasq, iw, wireless-regdb, firmware-realtek, nftables"
"${apt[@]}" install --no-install-recommends \
  hostapd dnsmasq-base iw wireless-regdb firmware-realtek nftables usbutils rfkill
"${apt[@]}" autoremove --purge
apt-get clean
# hotspot.service runs its own hostapd; keep the distro's unit out of the way
systemctl mask hostapd.service >/dev/null 2>&1 || true

k="$(ls -1 /lib/modules | sort -V | tail -n 1)"
if modinfo -k "$k" rtw88_8821cu >/dev/null 2>&1; then log "driver rtw88_8821cu: present (kernel $k)"; else log "WARNING: rtw88_8821cu missing from kernel $k"; fi
if ls /lib/firmware/rtw88/rtw8821c_fw.bin* >/dev/null 2>&1; then log "firmware rtw8821c_fw.bin: present"; else log "WARNING: rtw8821c firmware missing"; fi
if modinfo -k "$k" qemu_fw_cfg >/dev/null 2>&1; then log "qemu_fw_cfg: present"; else log "WARNING: qemu_fw_cfg missing"; fi

systemctl enable hotspot.service
# cloud-init has done its job; don't let it run again on later boots
touch /etc/cloud/cloud-init.disabled
log "HOTSPOT_PROVISION_OK"
