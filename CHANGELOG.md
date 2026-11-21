# Changelog
## v1.6.0
Hardware NAT control, upload limiting and data-based rates, admin side (behavior changes for every install — read before updating):
- **Hardware NAT is turned off while the Hotspot is running** (new setting `DISABLE_HWNAT`, `1` by default; set it to `0` in `globals.env` to leave hardware NAT alone). Without this, a long download or upload skipped the per-customer byte counters and speed limits. Side effects: a long download that used to run at about 94 Mbit through a 50 Mbit limit is now held to the limit, and the router's CPU load may be higher (not measured). Hardware NAT is turned back on only when you stop or uninstall the Hotspot, never on an update or a restart; a reboot also restores it.
- **Uploads are now limited** by the speed limiter on the real WAN interface (on the vendor WAN profile they ran unshaped at 95 to 98 Mbit/s). `ANTI_TETHER` is on by default and its TTL throttling (mark `0x666`, class `1:666`, 1 kbit) sat on `br0`, where it never matched on this model; it now acts. Set `ANTI_TETHER="0"` if you do not want that.
- **Uninstalling the Hotspot module now cleans up after itself** (it used to leave its settings in the router with nothing running): it removes the speed limiter, the anti-tether rules and the Hotspot firewall rules, returns the Hotspot's ports to the main LAN bridge (`br0`), deletes `br1`, puts back `/etc/resolv.conf.bak` if there is one, and clears the stale hardware NAT state, the same as stopping the Hotspot from the admin page. The vendor WAN profile has no queue root after that until the vendor applies its own again (how soon is not measured).
- **A Stop from the admin page now lasts across a reboot** (it used to come back at the next boot, because the saved setting won). It does not last through an update: applying an update, installing or updating the Hotspot module, and the router-restart recipe all start the Hotspot again on purpose, so press Stop again afterwards if you still want it stopped.
- The **WiFi Rates** page warns when hardware NAT cannot be controlled (the Hotspot could not turn it off, or `DISABLE_HWNAT=0` is set): data usage and speed limits may not apply to long downloads.
- **Data-based rates** are new and optional: nothing changes until you add a data rate on the **WiFi Rates** page. In this version they are managed from the admin pages; the bullets below describe what is there.
- New **Data Rates** editor next to the time rates: sell a data allowance for pesos (enter MB or GB; 1 GB = 1,000 MB), with an optional validity window set the same way as for time rates. Validity stacks like time: new windows add to an open one, and data that is about to expire is used first.
- A customer can hold a **time balance and a data balance** and uses one at a time. Time or data added from the admin pages to a customer who is using the other kind is credited to that balance only; it does not switch what is running.
- **Data balances survive reboots.** Usage is counted in RAM and saved to flash every few minutes, so a sudden power cut can lose a few minutes of usage; a scheduled reboot and a Hotspot stop, update or module update save it first. A data validity window does not run while the device is switched off.
- When data runs out the customer is paused, like time running out. Idle auto-pause applies to time only.
- New **Auto-switch** setting on the **Hotspot** page (off by default, shown when both kinds of rates exist): when the running balance reaches zero, switch to the other kind if it has any.
- Admin: the **Sessions** page lists data sessions, you can add or remove a customer's data, and export or import data balances. A customer whose phone changes its MAC address keeps their data balance (if both MACs already have one, both stay where they are and the clash is flagged).
- Data balances are stored in `hotspot_data/data_balances.txt` (new `hotspot/datalib.sh` holds the shared code). They are kept across updates, rollbacks and uninstalling the Hotspot module.
- **Updating** restarts the Hotspot as every update does. Customers who are using data are not paused, and the restart saves and restores their usage, but they may be without internet for the seconds the restart takes (how long was not measured on a router). The update that installs this version cannot save balances first (the old updater carries it out); later updates and module updates do. Rolling back to a version without data support pauses every customer who is using data first.
- **Downgrading** to an older version keeps the data balances on flash but the older version ignores them. Delete unredeemed data vouchers first (an older version cannot read them and would discard the code), and if you removed all time rates, add one back first.
## v1.5.0
New **Tailscale** module (optional, install from System > Modules):
- Adds a `tailscale` www2 module. It is **not** installed by default and is never auto-installed on existing devices — operators opt in from the Modules page.
- When installed, a **Tailscale** page appears in www2 to configure it: advertise **subnet routes**, toggle **Tailscale SSH**, and a **Start/Stop switch**. On first start (or until authenticated) the page shows the **setup URL** to log in to your tailnet.
- Runs in **userspace-networking** mode (this ONT has no TUN module): `tailscaled-small --statedir=/config/tailscale-state --tun=userspace-networking --socks5-server=127.0.0.1:1055 --outbound-http-proxy-listen=127.0.0.1:1055`.
- **Persistence lives on `/config`** (`/config/tailscale-state` for node keys, `/config/tailscale/config.env` for settings), so it survives reflashes and module uninstall — reinstalling keeps the node identity + settings.
- When the switch is **On** it auto-starts on boot via a `BEGIN_TAILSCALE` block appended to `www2/sh/startup.sh` (carried across OTA by `merge_startup_markers`); turning it Off removes that line.
- The module framework (`module_ctl.sh`) is now multi-module: hotspot keeps its auto-migrate-on-existing behavior; tailscale defaults to not-installed. Release CI builds/publishes `lmepisowifi-tailscale-<ver>.tar.gz` and adds it to `modules.txt`.
- The Tailscale binaries keep their upstream **BSD-3-Clause** license: bundled as `tailscale/LICENSE` and recorded in `LICENSES/BSD-3-Clause.txt` + the `_README.md` licensing section (same convention as BusyBox `httpd.c`).

## v1.4.0
Hotspot is now an installable / removable **module** (new "Modules" page under System):
- **System > Modules** installs or uninstalls the whole Hotspot / Piso-Wifi subsystem from GitHub. Downloads are checksum-verified against modules.txt before they are applied — same security model as the base OTA.
- **Existing devices are unaffected.** On the first boot after this update, an already-present hotspot is auto-detected and marked "installed" (nothing is removed, disabled, or re-downloaded).
- **Uninstall keeps your data.** It stops + removes the captive portal, coin acceptor and hotspot admin pages and hides the Hotspot menu + dashboard card, but KEEPS `hotspot_data/` (users, vouchers, income) and the hotspot settings in `globals.env` (uploaded portal logo/promos/audio are preserved too), so a reinstall restores everything.
- **Uninstall persists across base OTA updates.** The base release still ships the hotspot files (so `ota.sh` and every current install keep working); a new `module_ctl.sh reconcile` runs at boot and after each OTA to re-assert the saved state, removing re-laid hotspot files when the module is uninstalled.
- Release CI now also builds + publishes the module asset `lmepisowifi-hotspot-<ver>.tar.gz` and writes `modules.txt` next to `manifest.txt`.

## v1.3.0
Hotspot DHCP + NodeMCU management overhaul (behavior changes — read before updating):
- New **DHCP Settings** page (Hotspot > DHCP Settings): edit the gateway IP, DHCP range (start/end) and DNS servers. Gateway/range changes apply live via the watchdog and re-normalize NodeMCU addresses into the new pool.
- **NodeMCU IPs are now auto-assigned** from the addresses below the DHCP range start (gateway+1 .. start-1) instead of being typed in, and the number of NodeMCUs is capped to that pool (e.g. gateway .1 + start .5 => 3 units: .2 .3 .4). Each unit keeps a stable IP; deleting one frees its address without disturbing the others.
- The **NodeMCUs page now manages the primary unit too** — it can be edited and deleted just like the extras, and units can be reordered (drag / arrows) to control the order shown in the portal's coin-slot picker. Removed the IP and Port fields (port is fixed at 8080 in the firmware).
- Removed the old NodeMCU card from the **Hotspot** page (now titled "Coin Acceptor"); the primary NodeMCU is managed entirely on the NodeMCUs page.
- Removed the **Portal IP** field from the **Interfaces** page — the gateway now lives on the DHCP Settings page (Portal Port stays here).
- Captive portal: **Insert Coin** is hidden when no NodeMCU is configured; **WiFi Rates** now shows whenever rates are set, independent of the coin on/off toggle.
- defaults.env: added DHCP_START, DHCP_END, DHCP_DNS. Existing installs pick these up automatically via seed_globals() (merged into the preserved globals.env on the first boot after update).

## v1.2.14
large update (this might break things), added multiple nodemcu support, fixed the issue of the startup.sh in the www2 not carrying over properly if the startup.sh has new or deleted lines
