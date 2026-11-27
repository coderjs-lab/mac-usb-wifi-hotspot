# Mac USB Wi-Fi hotspot (for Reachy Mini)

Turns a **BrosTrend AC5L USB Wi-Fi adapter** (Realtek RTL8811CU) into a Wi-Fi hotspot on an
**Apple Silicon Mac**. The Mac stays on its normal Wi-Fi for internet, and the robot joins the
hotspot. A Mac has only one Wi-Fi radio, so without the adapter you can't be on the office Wi-Fi and
host a network for the robot at the same time.

macOS has no driver for this adapter, so a small headless Debian VM (QEMU) takes over the USB
adapter and runs the Linux driver, `hostapd` and `dnsmasq`. You don't have to deal with the VM
yourself, the `hotspot` command handles it.

## One-time setup (each Mac)

You need [Homebrew](https://brew.sh) and ~1.5 GB of disk space.

```bash
git clone https://github.com/coderjs-lab/mac-usb-wifi-hotspot.git ~/tools/mac-hotspot     # put it anywhere (the path can't contain commas)
cd ~/tools/mac-hotspot
./hotspot.sh setup      # installs QEMU, downloads Debian (~430 MB), builds the VM (~5 min)
./hotspot.sh install    # adds a `hotspot` command you can run from any folder
```

`setup` creates `hotspot.conf` with **your own** network name (`MacHotspot-XXXX`) and a random
password. That file and the `vm/` folder stay on your Mac and are not committed.

## Daily use, from any folder (e.g. the robot project)

Plug in the adapter, then:

```bash
hotspot start     # takes ~30-60 s; prints the network name + password
hotspot status    # shows connected clients (the robot) and their IP addresses
hotspot stop
```

Other commands: `hotspot restart` (after editing `hotspot.conf`), `hotspot logs [-f]`, `hotspot ssh`.

The VM keeps running if you close the terminal. While it runs, the Mac won't idle-sleep. Closing
the lid still puts it to sleep.

## Connecting the Reachy Mini

1. `hotspot start` and note the SSID and password it prints.
2. Use the Reachy Mini's Wi-Fi setup to join that SSID with that password.
3. `hotspot status` should then list the robot as a client with an address like `192.168.50.x`.

**Team tip:** the robot remembers the network it was set up with. If everyone puts the **same**
`SSID` and `PASSPHRASE` in their own `hotspot.conf`, the robot joins whoever's Mac is hosting
without being set up again. Only one person should run the hotspot at a time in that case.

## Settings (`hotspot.conf`)

| Key | Meaning |
| --- | --- |
| `SSID`, `PASSPHRASE` | network name and WPA2 password (8-63 chars) |
| `COUNTRY` | Wi-Fi regulatory country, detected during setup (e.g. `AE`) |
| `BAND` / `CHANNEL` / `WIDTH` | `5` or `2.4` / `auto` or a number / `auto`, 20, 40, 80 |
| `SUBNET` | hotspot network, default `192.168.50` (Mac VM = `.1`) |
| `KEEP_AWAKE` | stop idle sleep while running |

Run `hotspot restart` after changing anything.

## Troubleshooting

- **"USB adapter isn't plugged in"**: plug it in. The VM picks it up while it's running.
- **Hotspot doesn't come up**: run `hotspot logs`. Try `BAND=2.4` if 5 GHz channels are restricted.
- **The robot can't see the network**: some devices only do 2.4 GHz. Set `BAND=2.4`, then `hotspot restart`.
- **Moved the folder?** Run `./hotspot.sh install` again from the new location.
- **Start over**: `hotspot stop && ./hotspot.sh setup --rebuild`.
- **Remove**: `hotspot stop`, `./hotspot.sh uninstall`, then delete the folder.

## Files

- `hotspot.sh`: the Mac-side command
- `guest/`: scripts that run inside the VM (`hotspot-run.sh` is sent in fresh on every start)
- `hotspot.conf`, `vm/`: per-Mac and generated, git-ignored
