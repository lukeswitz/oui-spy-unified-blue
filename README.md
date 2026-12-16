<div align="center">

[![Release](https://img.shields.io/github/v/tag/lukeswitz/oui-spy-unified-blue?sort=semver&label=pre-release&color=green)](https://github.com/lukeswitz/oui-spy-unified-blue/releases)
[![TestFlight](https://img.shields.io/badge/TestFlight-Join-blue.svg?logo=apple)](https://testflight.apple.com/join/5RCKgnJ2)
![Platforms](https://img.shields.io/badge/iOS%20%7C%20macOS%20%7C%20Android%20%7C%20Linux-1BA1E2)
![Firmware](https://img.shields.io/badge/firmware-ESP32-ff6600)
[![CodeQL](https://github.com/lukeswitz/oui-spy-unified-blue/actions/workflows/github-code-scanning/codeql/badge.svg)](https://github.com/lukeswitz/oui-spy-unified-blue/actions/workflows/github-code-scanning/codeql)

## `OUI-APEX Detection Suite`

Firmware, app, web dashboard. Together or alone they find surveillance devices around you. Supports USB Wi-Fi adapters and RTL-SDR dongles on Android. Alert via Meshtastic radio or ATAK.

_Huge thanks to col.panic for his work and support_


<table>
  <tr>
    <td width="50%" align="center" valign="top"><img width="240" src="docs/screenshots/tour/00-map.png" alt="Map after a short wardrive: hits along the route, a drone, Flock and detector hits" /></td>
    <td width="50%" align="center" valign="top"><img width="300" src="docs/screenshots/ui/home-photo.jpg" alt="Phone running OUI-APEX on the Home screen with an RTL-SDR connected" /></td>
  </tr>
</table>

<td align="center" width="100%" valign="top"><img width="600" src="https://github.com/lukeswitz/oui-spy-unified-blue/blob/17baa2e368a50316e09f739369073318d7273e78/docs/screenshots/dashboard/overview.jpg"/></td>

</div>

> Runs OUI-SPY ecosystem by [colonelpanichacks](https://colonelpanic.tech) with additional features
>
> Beta, possible unexpected behavior. *Not officially affiliated with OUI-SPY*


**OUI-APEX has two parts:**
1. The **firmware** goes on an [OUI-SPY](https://colonelpanic.tech) board or another small ESP32 board. The board does the scanning.
2. The **app** goes on your phone. It controls the boards, shows what they find, and uploads your wardrives to WiGLE and WDGWars. The phone can also scan by itself, with less detail.

You can also run it without a phone using the [dashboard](https://github.com/lukeswitz/oui-spy-unified-blue/blob/companion/tools/home-dashboard/README.md)

## Contents

1. [What you need](#what-you-need)
2. [Get started](#get-started)
   - [First launch](#first-launch)
   - [Connect your hardware](#connect-your-hardware)
3. [Using the app](#using-the-app)
   - [Start a scan](#start-a-scan)
   - [Detections](#detections)
   - [Sort](#sort)
   - [Alerts](#alerts)
   - [Map](#map)
   - [Sessions and reports](#sessions-and-reports)
   - [Accounts and capture database](#accounts-and-capture-database)
   - [Scan timing and channels](#scan-timing-and-channels)
   - [Split channels between mesh nodes](#split-channels-between-mesh-nodes)
   - [Phone scan](#phone-scan)
4. [Settings](#settings)
   - [External adapters](#external-adapters)
   - [Your lists](#your-lists)
   - [This phone](#this-phone)
   - [Firmware page](#firmware-page)
   - [Triangulation](#triangulation)
5. [What it detects](#what-it-detects)
   - [Choose what alerts you](#choose-what-alerts-you)
   - [Flock confidence](#flock-confidence)
   - [Classification](#classification)
   - [Make a tracker tag play its sound](#make-a-tracker-tag-play-its-sound)
6. [Alerts and watches](#alerts-and-watches)
   - [Watches](#watches)
   - [Watchlist](#watchlist)
   - [Sounds and muting](#sounds-and-muting)
7. [Map and drones](#map-and-drones)
   - [Map tools](#map-tools)
   - [Drones](#drones)
   - [Zones](#zones)
8. [Captures and special receivers](#captures-and-special-receivers)
   - [Packet capture](#packet-capture)
   - [802.15.4 wardrive](#802154-wardrive-c5-boards)
   - [FPV receiver](#fpv-receiver)
9. [Hardware](#hardware)
   - [Boards](#boards)
   - [Offline scan and the JCMK node hub](#offline-scan-and-the-jcmk-node-hub)
   - [USB radios on Android](#usb-radios-on-android)
   - [Optional GPS module](#optional-gps-module)
   - [Standalone controls](#standalone-controls)
10. [Mesh](#mesh)
    - [How it works](#how-it-works)
    - [Manage nodes](#manage-nodes)
    - [Node watchlists](#node-watchlists)
    - [Fleet control](#fleet-control)
11. [Integrations & Data](#connect-to-other-tools)
    - [Meshtastic radio](#meshtastic-radio)
    - [ATAK](#atak)
    - [Web dashboard](#home-dashboard)
    - [Assistant](#assistant)
12. [Updates](#updates)
    - [App updates](#app-updates)
    - [Firmware updates](#firmware-updates)
13. [Privacy](#privacy)
    - [Receive only](#receive-only)
    - [Other privacy settings](#other-privacy-settings)
14. [Internet services](#internet-services)
15. [Build](#build)
16. [Credits](#credits)
17. [Disclaimer](#disclaimer)

---

## What you need

The app, and for full detection at least one ESP32 board.

| | Android | iPhone / macOS |
|---|---|---|
| Phone scans | Bluetooth, Wi-Fi | Bluetooth |
| Detects on its own (no board) | Wi-Fi networks and Bluetooth devices. Drones that send Remote ID over Bluetooth or Wi-Fi / Wi-Fi Aware | Bluetooth devices. Drones that send Remote ID over Bluetooth |
| Full-feature hardware | ESP32 board(s), RTL-SDR, USB Wi-Fi adapter | ESP32 board(s) |

| Setup | What you need | What you get |
|---|---|---|
| **Phone only** | The app, with **Use this device** on | Wardrive, classify, alert and foxhunt with the phone's own radios. Drones by Remote ID: Android over Bluetooth and Wi-Fi, iPhone over Bluetooth only. |
| **App + board** | The app connected to one ESP32 board over Bluetooth | The board runs the engines. The app controls it, shows the feed and map, adds phone GPS, and saves PCAPs. |
| **Mesh** | One manager board connected to the phone, and up to 6 node boards up to about 200 m away | The manager collects every node's hits, and settings from the app reach all nodes. See [Mesh](#mesh). |
| **Phone + USB radios** | Android, with an RTL-SDR and/or a USB Wi-Fi adapter plugged in | The SDR decodes 315 / 433 / 915 MHz devices and ADS-B aircraft. A USB Wi-Fi adapter scans Wi-Fi, and the MT7921AU also scans Bluetooth LE. Both run alongside the phone's radios. |
| **Standalone** | A board with a screen and buttons, and no phone | You start engines from the buttons. T-Dongles log to microSD. M5Sticks beep and show hits on screen. See [Standalone controls](#standalone-controls). |

<sub>[Back to contents](#contents)</sub>

---

## Get started

1. **Flash a board** from the [web flasher](https://lukeswitz.github.io/oui-spy-unified-blue/) in Chrome or Edge.
   - Pick your board's **(node)** entry.
   - In a mesh, pick **(manager)** for the one board your phone connects to.
2. **Install the app:** [Android / macOS](https://github.com/lukeswitz/oui-spy-unified-blue/releases/latest) or [iOS / macOS TestFlight](https://testflight.apple.com/join/5RCKgnJ2).
   - The macOS release zip isn't notarized, so Gatekeeper blocks its first launch. TestFlight builds are notarized.
3. **Open the app** and grant each permission.
4. **Connect your hardware** (below).

> [!IMPORTANT]
> **Turn off Android's Wi-Fi scan limit.** Android allows four Wi-Fi scans every two minutes.
>
> 1. **Settings → About phone**: tap **Build number** seven times.
> 2. **Settings → System → Developer options → Networking**: turn off **Wi-Fi scan throttling**.
>
> Menu paths vary by phone. USB Wi-Fi adapters are not limited.

### First launch

The screens in this README are the Android app with made-up devices on a made-up drive through Greenwich, London. The numbers on each screen match its key.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/02-location-always.png" alt="Permission step: location all the time" />
      <ol>
        <li><b>Continue</b>: opens Settings. Choose <b>Allow all the time</b>, or wardriving stops when the screen turns off.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/03-first-launch.png" alt="Home on first launch" />
      <ol>
        <li><b>Shortcuts</b>: the arrows open the Connect screen. The phone icon starts the phone scan.</li>
        <li><b>Use this device</b>: scan with the phone alone, no board needed.</li>
      </ol></td>
  </tr>
</table>

On first launch, Home walks you through its main controls. Tap **Skip** to close it.

<p align="center"><img width="300" src="docs/screenshots/tour/18-signature-sources.png" alt="Signature sources prompt on first launch" /></p>
<ol>
  <li><b>Online sets</b>: Fieldwatch and Home Assistant device lists. They download only if you turn them on.</li>
  <li><b>Extended Flock OUI set</b>: about twice the Flock maker prefixes, with more false positives. Needs a board.</li>
</ol>

This prompt shows once per app version. Change it later in Settings → Detection & Alerts → Your Lists → Signature sets.

### Connect your hardware

| Hardware | How to connect it |
|---|---|
| **ESP32 board** | Tap **Connect** on Home and pick it. Enter the PIN `123456`, then set your own. |
| **More boards (mesh)** | Flash one board as a manager (`mgr-…`) and up to 6 as nodes (`node-…`). Connect the phone to the manager. Nodes join within about 10 s. See [Mesh](#mesh). |
| **USB Wi-Fi adapter or RTL-SDR** (Android) | Plug it in, pick OUI-APEX and tick **Use by default for this USB device**. A Wi-Fi adapter needs internet once to download its firmware. See [USB radios on Android](#usb-radios-on-android). |
| **Meshtastic radio** | Close the Meshtastic app. Go to Settings → Data → **Meshtastic radio** → **Find a radio**, then pick a private channel. See [Meshtastic radio](#meshtastic-radio). |

After pairing, the board hides its name, changes its Bluetooth address every 5 to 15 minutes, and refuses unknown phones.

- **Pair another phone:** restart the board. It accepts one new phone for 2 minutes after power-on.
- **After updating an S3, C3 or older ESP32 board:** forget it in your phone's Bluetooth settings and pair again.
- **Change the PIN:** Settings → Node → Firmware → **Bluetooth PIN**.
- **Forget a board:** hold it on the Connect screen.
- **Rename a board:** tap the pencil next to it on the Connect screen.

<sub>[Back to contents](#contents)</sub>

---

## Using the app

Four tabs: **Home**, **Detections** (Live, Devices, Alerts), **Map** and **Settings**.

### Start a scan

<p align="center"><img width="300" src="docs/screenshots/tour/04-home-ready.png" alt="Home before a scan" /></p>
<ol>
  <li><b>Targets</b>: Flock cameras, drones, every Wi-Fi and BLE device (Scan), and your watchlist (Detect).</li>
  <li><b>Start</b>: starts a session.</li>
</ol>

- After **Start**, the app asks which radio each board uses: **WiFi**, **BLE** or **Both**.
  - To give each node its own channels instead, see [Split channels between mesh nodes](#split-channels-between-mesh-nodes).
- While it runs, Home shows **Pause**, **Stop** and each engine's hit count.
- A stopped session is saved.
- Live counts and alerts also show on the iPhone Lock Screen, Dynamic Island and CarPlay (iOS 26), and in an Android notification.

### Detections

Everything the boards and phone hear, as it arrives. Tap a row for its details and buttons.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/06-live.png" alt="Live detections list" />
      <ol>
        <li><b>Live counts</b>: nodes, devices, drones, unread alerts and the last 24 hours. Tap the top line to fold it.</li>
        <li><b>Top vendors and Flock</b>: tap a vendor to list its devices first.</li>
        <li><b>A network</b>: one row per network name. "3 MACs" counts the radios using it.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/07-device-sheet.png" alt="Details of a Wi-Fi network" />
      <ol>
        <li><b>Buttons</b>: <b>Foxhunt this device</b> follows its signal. <b>Trust this network</b> warns you about lookalikes (see <a href="#watches">Watches</a>).</li>
        <li><b>Details</b>: hold a row to copy it.</li>
      </ol></td>
  </tr>
</table>

<p align="center"><img width="300" src="docs/screenshots/tour/16-devices.png" alt="Devices grouped by type" /></p>
<ol>
  <li><b>A device type</b>: tap to open it. Drag the handle to reorder.</li>
  <li><b>A camera you drove past</b>: the line shows its signal rising, then falling.</li>
  <li><b>With you</b>: the walking icon marks a device moving with you, such as your earbuds.</li>
</ol>

**Search:** open search on Live and type. Each word must match a MAC, name, maker, reason or node. Tap a result chip to list matches.

Icons that aren't obvious (the info button on the tab row explains the rest):

| Icon | What it does |
|---|---|
| **Two arrows** (Home) | Opens the Connect screen. |
| **Layers** | Indents Wi-Fi clients under their network. Live and Devices. |
| **Shapes** (Devices) | Class sections or one flat list. |
| **Clock** (Live) / **Antenna** (Alerts) | Opens Alerts / back to Live. |
| **Folder** (Alerts) | Saved sessions. |
| **Crossed arrows** on a row | Random MAC. |
| **Crossed-out eye** on a row | Hidden network name. |
| **Walking person** on a row | A loud Bluetooth device moving with you. |

### Sort

Tap the arrow on Live, Devices or Alerts. Tap the same order again, or the **Descending** / **Ascending** pill, to reverse it.

| Order | Live | Devices | Alerts | Sorts by |
|---|---|---|---|---|
| **TIME** | Yes | Yes | Yes | Last time heard. On Live, Wi-Fi rows come first, then Bluetooth. |
| **RSSI** | Yes | Yes | Yes | Signal strength. Descending puts the strongest first. |
| **COUNT** | Yes | | | How many times the device was heard. |
| **NAME** | Yes | Yes | | Network or device name. |
| **CLASS** | Yes | Yes | | On Live, the engine that heard it, then how it matched. On Devices, the device class, such as camera or tracker. |
| **CH** | Yes | Yes | | Wi-Fi channel. On Devices, devices without a channel go last. |
| **VENDOR** | Yes | Yes | | Maker, from the address prefix. |
| **CONF** | | Yes | | How sure the app is of the device's class. |
| **FIRST SEEN** | | Yes | | First time heard. |
| **MAC** | | | Yes | Address, A to Z or Z to A. |

### Alerts

Every alert and every Flock, Detector, drone and SDR hit, newest first. Pick what alerts you in [What to Watch For](#choose-what-alerts-you).

<p align="center"><img width="300" src="docs/screenshots/tour/08-alerts.png" alt="Alerts list" /></p>
<ol>
  <li><b>Dismiss all / Silence all</b>: mark all read, or mute sounds and notifications until you turn them back on.</li>
</ol>

If notifications pile up, the app offers to mute the noisiest type. It still logs them.

### Map

Each hit is placed where you heard it. A number is how many hits share that spot.

<p align="center"><img width="300" src="docs/screenshots/tour/10-map-list.png" alt="Map during a wardrive with the Flock list open" /></p>
<ol>
  <li><b>Flock list</b>: tap the chip to open it, tap a row to zoom to it. Drones and detector hits have their own lists.</li>
</ol>

- A drone shows its flight path and pilot.
- A detector hit's pin shows what was found, such as a car for a vehicle or a police badge for duty gear.
- Tap a cluster to list its devices.
- More in [Map and drones](#map-and-drones).

### Sessions and reports

Every session is saved. Open one to replay it on the map or read its report.

- **Select**, **Import**, **Clear all**: pick several, load a WiGLE CSV, or delete all.
- **CSV** shares two files:
  - `ouispy_all_…csv`: every hit, iPhone hits included.
  - `ouispy_wardrive_…csv`: only hits with a MAC and GPS fix. Upload this one to WiGLE or WDGWars by hand. The app's upload buttons send it for you.
- The report lists Wi-Fi networks (new and seen before), Bluetooth devices, Flock, drone and watchlist hits, alerts, and upload status.

### Accounts and capture database

Link WiGLE and WDGWars in Settings → Data → **Accounts**. **Capture Database**, on the same menu, totals everything you've logged.

<p align="center"><img width="300" src="docs/screenshots/tour/23-accounts.png" alt="Accounts: linked WiGLE and WDGWars accounts with their stats" /></p>
<ol>
  <li><b>WiGLE</b>: enter your API name and token. Shows your rank and counts.</li>
  <li><b>Donate data to WiGLE</b>: lets WiGLE license an anonymized copy of your uploads.</li>
  <li><b>WDGWars</b>: enter your API key. Shows rank, gang, counts and the daily new-AP quota.</li>
</ol>

### Scan timing and channels

Settings → Scanning. Lower times scan faster and use more battery. A narrower channel range spends longer on each channel.

| Setting | What it does | Default | Range |
|---|---|---|---|
| **WiFi re-log** | How much a seen network's signal must change before it is logged again | 20 dB | 10 to 60 dB, in steps of 5 |
| **BLE re-log** | The same for Bluetooth devices | 15 dB | 10 to 50 dB, in steps of 5 |
| **Ch 1/6/11 dwell** | How long the board stays on the busy channels 1, 6 and 11 | | 110 ms to 5 s |
| **Other ch dwell** | How long it stays on every other channel | | 110 ms to 5 s |
| **Full WiFi sweep every** | How often it visits every channel in the range | Auto | Auto, or 0.5 to 60 s |
| **BLE duration** | How long each Bluetooth scan lasts | 800 ms | 50 ms to 5 s |
| **BLE interval** | How often a Bluetooth scan starts | 3000 ms | 50 ms to 5 s |
| **Log the same device again after** | How long the board waits before it reports the same device again. Shows with a board connected. | | 1 to 60 s |
| **Start CH / End CH** | The 2.4 GHz channels to scan | 1 to 14 | 1 to 14 |
| **2.4 GHz scan** (C5 boards) | Every channel in the range, or only 1, 6 and 11 | All | All, 1·6·11 |
| **WiFi band** (C5 boards or a USB Wi-Fi adapter) | Which bands every Wi-Fi engine scans | Both | 2.4 GHz, 5 GHz, Both |

### Split channels between mesh nodes

Settings → Scanning → **Split Between Nodes** (needs a manager). Off by default: every node scans the full range.

<p align="center"><img width="300" src="docs/screenshots/tour/50-split-nodes.png" alt="Split Between Nodes: each node with its own channel range" /></p>
<ol>
  <li><b>Split evenly</b>: divides the range between live nodes.</li>
  <li><b>Band</b>: C5 nodes only.</li>
</ol>

- Change any node's **From** and **To** channel.
- The manager sends each node its channels right away, even mid-scan.

### Phone scan

The phone scans with its own radios, with or without a board. Start it with **Use this device** or the phone icon. Off at launch.

- With no board, **Start** runs only the phone scan. **Drone** runs on the phone too. **Flock** runs on Android with Wi-Fi scanning or a USB Wi-Fi adapter. **Detect** needs a board.
- On an iPhone:
  - With no board, the **Drone** button reads **BLE DRONE** and shows a Bluetooth mark. An iPhone can't scan Wi-Fi, so it misses drones that send Remote ID only over Wi-Fi, such as DJI. Connect a board to catch those.
  - iOS hides MAC addresses, so iPhone hits are left out of the WiGLE CSV.
  - Nearby Apple devices show as *Possibly Apple, hidden by iOS*. The app briefly connects to read the model (such as `Watch6,1`). It never does this to your boards.
  - While the phone is locked with the screen off, iOS only reports devices that advertise a Bluetooth service the app asks for, and each one only once. The app asks for every service in its signatures plus the services Bluetooth assigns to member companies. The phone misses other devices until you unlock it.

<sub>[Back to contents](#contents)</sub>

---

## Settings

Six menus. Most pages are covered with their feature:

| Menu | Page | Described in |
|---|---|---|
| **App** | Theme, units, time format, **Auto-connect on launch** (off by default) | |
| **Scanning** | Timing & Re-log, Channels & Band | [Scan timing and channels](#scan-timing-and-channels) |
| | External Adapters | [External adapters](#external-adapters) |
| | Split Between Nodes | [Split channels between mesh nodes](#split-channels-between-mesh-nodes) |
| **Detection & Alerts** | What to Watch For | [Choose what alerts you](#choose-what-alerts-you) |
| | Notifications | [Sounds and muting](#sounds-and-muting) |
| | Your Lists | [Your lists](#your-lists) |
| | This Phone | [This phone](#this-phone) |
| | Privacy | [Receive only](#receive-only) |
| **Node** | Sound & Lights | [Sounds and muting](#sounds-and-muting) |
| | GPS Source | [Optional GPS module](#optional-gps-module) |
| | Flock Detection | [Flock confidence](#flock-confidence) |
| | Offline Scan, JCMK Node Hub | [Offline scan and the JCMK node hub](#offline-scan-and-the-jcmk-node-hub) |
| | Mesh | [Mesh](#mesh) |
| | Firmware | [Firmware page](#firmware-page), [Firmware updates](#firmware-updates) |
| **Data** | Accounts, Capture Database | [Accounts and capture database](#accounts-and-capture-database) |
| | Captures | [Packet capture](#packet-capture) |
| | Export | [Connect to other tools](#connect-to-other-tools) |
| | Meshtastic radio | [Meshtastic radio](#meshtastic-radio) |
| | Triangulation | [Triangulation](#triangulation) |
| | Assistant | [Assistant](#assistant) |
| **About** | App version and updates | [App updates](#app-updates) |

**Node** pages need a connected board. Settings a board can't use are dimmed, with the reason under them.

### External adapters

Settings → Scanning → **External Adapters** lists USB radios on Android.

- **OPEN** next to RTL-SDR opens the SDR screen.
- Each Wi-Fi adapter has **START** / **STOP** and an access point count.
- Missing adapter? Tap **REFRESH**.

### Your lists

Settings → Detection & Alerts → **Your Lists**:

- **Watchlist**: devices you want alerts on. See [Watchlist](#watchlist).
- **My signatures** and **Signature sets**: see [Classification](#classification).
- **Trusted networks**: your own Wi-Fi names. You're warned when a lookalike appears.
- **Ignore list**: devices that are never logged or alerted.
  - Tap **+**, pick **SSID**, **MAC** or **OUI** (a maker prefix), enter the value and tap **ADD**.
  - Swipe left to delete. The switch pauses an entry.
- **Search all captures**: search every stored session and import.

### This phone

Settings → Detection & Alerts → **This Phone**. All off by default.

- **Also scan with this phone**: adds the phone's Bluetooth scan to your boards.
- **Cell network watch** (Android): warns on a drop to 2G/3G or a new tower at a known place.
- **GPS spoofing & jamming** (Android): warns when GPS looks faked or jammed.

### Firmware page

Settings → Node → **Firmware**: board info, Wi-Fi network, Bluetooth PIN, updates and resets.

**Give the board your Wi-Fi** (needed for Wi-Fi updates):

1. Turn on **WiFi STA**.
2. Enter **WiFi SSID** and **Password**.
3. Tap **Save**. The board tries for up to 20 s.

- **Disconnect** drops the network but keeps it saved. **Wipe** forgets it.
- **Bluetooth PIN**: the pairing code. New boards use `123456`.
- **Danger zone**:
  - **Reboot Device** keeps settings.
  - **Factory Reset** erases watchlists, Wi-Fi, hardware settings and mesh keys.

Updates are in [Firmware updates](#firmware-updates).

### Triangulation

Settings → Data → **Triangulation** (off by default). Estimates a device's position from 3 or more placed nodes.

1. Stand next to each node and tap **Place at my position** in its menu (Settings → Node → Mesh → **Nodes**). Needs a GPS fix from the last 60 s. For a node with a [GPS module](#optional-gps-module) fix, triangulation uses its live position. A position you placed by hand wins.
2. Turn on **Triangulation**.
3. The map shows the estimate with an error ring.

| Setting | What it does | Default | Range |
|---|---|---|---|
| **Signal at 1 m** | The signal a device gives 1 m from a node | -59 dBm | -90 to -30 dBm |
| **Path-loss exponent** | How fast the signal falls with distance | 2.7 | 1.5 to 5.0 |

<sub>[Back to contents](#contents)</sub>

---

## What it detects

The boards run detection programs called engines. Turn each one on from Home.

| Engine | What it finds |
|---|---|
| **Detector** | Your watchlist plus built-in signatures, all off by default. See the lists below. |
| **Flock BLE / Flock WiFi** | Flock Safety ALPR cameras, Raven gunshot sensors, Penguin and Pigvision. Optional OUI-only Wi-Fi hits. |
| **Sky Spy** | Drones broadcasting FAA Remote ID over BLE and Wi-Fi: ID, position, altitude, speed, pilot position. |
| **Foxhunter** | One target device. The board beeps faster as you get closer. The app's Find it view shows the signal and a ring that pulses faster, and the phone can buzz with it. |
| **UniPwn** | Unitree robots by BLE name (`Go2_`, `G1_`, `H1_`, …). |
| **Wardrive** | Every Wi-Fi AP and BLE device, GPS-stamped, in WiGLE CSV format. 2.4 GHz channels 1–14 by default. C5 boards add 5 GHz including DFS, and [802.15.4](#802154-wardrive-c5-boards). |
| **PCAP** | Raw 802.11, BLE advertising or (C5 boards) 802.15.4 frames to a Wireshark `.pcap`. |
| **AXEOFF** | Axon gear only, on Bluetooth and Wi-Fi, passive. The board plays a tone when Axon gear appears, while it stays near, and when it leaves. |
| **BLE Sniff** | Every Bluetooth LE advert as a live list, with filters and **Record PCAP**. Passive. Needs the board connected to the phone directly, or picked as the node on a manager. |
| **FPV receiver** | Analog 5.8 GHz FPV video transmitters on 44 of the 48 standard channels. XIAO ESP32-C5 only. See [FPV receiver](#fpv-receiver). |

<details>
<summary>Built-in Detector signatures</summary>

- **Trackers:** tracker tags following you (AirTag, AirPods and other Find My items, SmartTag, Tile, Google Find Hub, Chipolo, Pebblebee, DULT-standard tags); floods of new tracker tag addresses
- **Hacking tools and attacks:** Flipper Zero; Pwnagotchi; Wi-Fi deauth floods; floods of join requests at one access point; Wi-Fi beacon floods (one radio faking 15+ networks); directed probes; evil-twin and KARMA rogue access points
- **Mesh radios:** Meshtastic and MeshCore
- **Glasses and wearable cameras:** Meta Ray-Ban / Oakley glasses; GoPro, Insta360, Snap Spectacles, Even Realities, Vuzix, Brilliant Labs Frame, PLAUD
- **Police and public safety:** Axon / law-enforcement gear; Motorola Solutions radios and body cams; i-PRO body cams; police and fleet vehicle routers
- **Cameras:** security, doorbell and dash cameras by vendor OUI or camera brand in the network or device name (Ring, Nest, Arlo, Blink, Wyze, Hikvision, Dahua and others); Amazon Sidewalk BLE
- **Vehicles:** Teslas; Bluetooth OBD-II dongles
- **Drones over Bluetooth:** Remote ID, DJI

</details>

> [!IMPORTANT]
> The Flock OUI list comes from upstream FlockYou and matches Ubiquiti, Espressif and other common consumer parts. Check a hit with your own eyes before reporting it anywhere.

### Choose what alerts you

Settings → Detection & Alerts → **What to Watch For**. Each row has a switch and a bell.

- Switch on, bell on: notification and map pin.
- Bell off: logged only.
- Switch off: not looked for.
- **Alert threshold** (top): how sure a hit must be to notify you. **All** (default), **High+** or **Verified**.

| Section | Row | What it finds | Default |
|---|---|---|---|
| Surveillance | **Flock** | Flock cameras, Raven gunshot sensors, Penguin and Pigvision | On |
| | **OUI-only matches** (under Flock) | Flock hits on the maker prefix alone, marked Suspected | On |
| | **Other cameras** | Ring, Nest, Arlo, Hikvision and other security cameras, plus Amazon Sidewalk | Off |
| | **Police & public safety** | Axon body cams and Tasers, police and fleet vehicle routers | On |
| | **Drones** | Drones and controllers, including Remote ID | On |
| | **Drone loitering** | A drone hovering near you, or its pilot moving toward you | Off |
| | **Aircraft circling you** | A plane or helicopter orbiting you. Needs an RTL-SDR on ADS-B. | Off |
| Trackers & wearables | **Trackers** | AirTags and other tags that could be following you | Off |
| | **Car following you** | Tire sensors that travel with you. Needs an RTL-SDR on Scan with TPMS on. | Off |
| | **Crossing your mesh** | A device moving from one of your nodes to another | Off |
| | **Drone or aircraft in your zone** | A drone, its pilot or an aircraft inside one of your [Alert zones](#zones). Aircraft need an RTL-SDR on ADS-B. | Off |
| | **Smart glasses** | Ray-Ban and Oakley Meta camera glasses | On |
| | **Wearable cameras** | GoPro, Insta360, Snap Spectacles, other camera glasses and PLAUD recorders | Off |
| | **Vehicles** | Teslas and Bluetooth OBD-II dongles | Off |
| Hacking & attacks | **Hacking tools** | Flipper Zero, Pwnagotchi and other pentest gear | Off |
| | **Wi-Fi deauth attacks** | Someone knocking devices off Wi-Fi, or flooding an access point with join requests | Off |
| | **Wi-Fi beacon floods** | One radio faking a crowd of networks | Off |
| | **Probe requests** | Phones calling out for saved network names. Noisy in busy places. | Off |
| | **Rogue access points** | Evil twins and KARMA access points. | Off |
| | **Mesh radios** | Meshtastic and MeshCore nodes | Off |

**More device types** (bottom, all off): Wearables, Health, Audio, Phones / PCs, Home IoT, Thermostats, Access control, Vehicle, ISP / routers, Mesh, Beacons, Signage, Other.

### Flock confidence

Each Flock hit gets a tier. Alerts can filter by tier.

| Tier | Matched |
|---|---|
| **Verified** | Bare-serial name + XUNTONG `0x09C8` manufacturer ID + TN serial |
| **High** | One strong signal: Raven service UUID, Flock BLE name, or a Flock wildcard probe with the Flock IE signature |
| **Suspected** | A listed OUI only, including a wildcard probe without the IE signature |

Settings → Node → **Flock Detection** has two options for more hits, both with more false positives:

- **Extended OUI set**: about twice the Flock maker prefixes.
- **Report OUI-only WiFi hits**: reports a Wi-Fi device on its maker prefix alone. This is the same setting as **OUI-only matches**, and it's on by default like upstream flock-you.

### Classification

Every device gets a class, such as tracker, camera, drone, glasses or router. Class alerts are on by default.

- **Make a signature from this device** (tap a device): pick its traits to match, then **Save signature**.
- **Suggested signatures** (Devices → More): groups of 3+ unclassified radios that share a trait. **Save** turns one into a signature.
- **Signature sets** (Your Lists): add Fieldwatch, Home Assistant, or your own set from a link or file. **Export** shares yours.
- A Samsung SmartTag keeps its path when its address changes, so **With you** still finds it.

### Make a tracker tag play its sound

Open a tracker's details and tap **Make it play a sound**. It's on Detector tracker alerts and on devices under **Finder tags**.

<p align="center"><img width="300" src="docs/screenshots/tour/38-tracker-sound.png" alt="Details of a tracker alert with the Make it play a sound button" /></p>
<ol>
  <li><b>Make it play a sound</b>: the board connects to the tag and tells it to ring.</li>
</ol>

- The connected board does the ringing, so the tag must be in its Bluetooth range. The phone can't do it alone.
- Works with AirTags, Find My accessories and DULT-standard tags.
- Off while [Receive only](#receive-only) is on.

| Message | What it means |
|---|---|
| Sound command sent. Listen for the tracker. | The tag accepted the command. |
| Tracker did not accept a connection | The board could not connect to the tag within 6 seconds, for example because it is out of range. |
| Tracker has no known sound service | The tag connected but has none of the three sound services. |
| Tracker refused the sound command | The tag rejected the command. |
| Board is busy with another ring | Wait for the first ring to finish, then try again. |
| No answer from the board | The board sent no result within 20 seconds. |

<sub>[Back to contents](#contents)</sub>

---

## Alerts and watches

### Watches

- **Seen at your stops** (Alerts → More): radios heard at 2+ of your stops in the last 7 days.
- **Trusted networks**: warns when a lookalike appears with weaker security, another maker, or far from home.
- **Cell and GPS watch** (Android): see [This phone](#this-phone).
- **Movement alerts** (off by default): a car following you (needs an RTL-SDR), an aircraft circling, a drone hovering, or a device moving between nodes.

### Watchlist

Devices you want the Detector engine to catch. Settings → Detection & Alerts → [Your Lists](#your-lists).

- **New rule**: a MAC, maker prefix, name, company ID or data, service UUID, or Wi-Fi probe/beacon prefix.
  - In name patterns, `#` is a hex digit, `?` one character, `*` any run.
- **Alert when a board hears it** (on a Bluetooth device): adds it to every board. **Undo** takes it back.
- **Add a preset set**: ready-made rules for one kind of gear.
- **Import / export**: CSV or JSON. CSV rows are `identifier,description,kind`.
- A board holds 50 MAC/prefix rules, 50 service UUIDs and 32 other rules.
- Watched devices alert with their own label and sound, even when muted.

<details>
<summary>Watchlist rule types</summary>

- Exact MAC
- Maker prefix
- Bluetooth name contains, starts with, or pattern
- Bluetooth company ID
- Company data with a mask
- 16-bit or 128-bit service UUID
- Wi-Fi probe prefix
- Wi-Fi beacon prefix
- Phone-only maker name

</details>

### Sounds and muting

- **Alert sounds** (Notifications or Node → Sound & Lights): the buzzer tune for each alert. Tap one to change it or pick Silent.
- **Silence all** (Alerts): mutes everything until you turn it off. Still logged.
- **Mute alerts for this device**: mutes one device. Still logged.
- **Repeat for a device**: alerts again after 60 s unheard.
- **Node down / Node back**: a mesh node gone 45 s, and back.
- **Foxhunt Proximity**, **Milestone Alerts** (every 1000 networks) and **Max per minute** are in Notifications.
- **Buzzer Volume** 1–255, **NeoPixel Brightness** 0 (off) to 255.

<p align="center"><img width="300" src="docs/screenshots/tour/22-alert-sounds-compose.png" alt="Composing a tune" /></p>
<ol>
  <li><b>Notes</b>: up to 8. Arrows shift a note a semitone. Play tries one note, red removes it.</li>
</ol>

<sub>[Back to contents](#contents)</sub>

---

## Map and drones

### Map tools

- **Pin:** hold the map. Tap the pin to rename or remove it.
- **Measure:** tap the ruler, then tap points.
- **Offline:** tap download to save the area in view (up to 3,000 tiles).
- **Triangulation:** see [Triangulation](#triangulation).
- **Mapped ALPRs:** marks a Flock hit `ON MAP` when OpenStreetMap lists a plate camera within 75 m.
- **WDG territory:** your linked WDGWars territory.

### Drones

- **Drones list** (Sky Spy → history): every drone in a time window. Tap one for its flight map, pilot, FAA record and notes.
  - **Remote ID** and **FPV** chips filter the list.
- **Follow on map** keeps a drone centered.
- Tag a drone Friendly, Neutral, Suspicious or Hostile to color its marker.
- **Drone kit** links its controller, goggles and pilot phone.
- Remote ID reports are kept 90 days. **Export logs** saves CSV or KML.

### Zones

1. On the **Map** tab, tap the fence button.
2. Tap **Circle** or **Shape** and draw on the map.
3. Pick **Alert me** or **Hide it**, then tap **Save**.

- **Alert me** zone: alerts when a drone, its pilot or an aircraft enters. Aircraft need an RTL-SDR on ADS-B.
- Other devices don't send a position, so they can't trigger a zone.
- **Hide it** zone: hides detections and stops scanning there during a session.
- Tap a zone to rename it, turn it off, pick what it alerts on, or delete it.
- Zones can overlap. Tapping where they overlap opens the smallest one.
- The [home dashboard](#home-dashboard) has its own zones: press **Zones** on its map.

<sub>[Back to contents](#contents)</sub>

---

## Captures and special receivers

### Packet capture

Saves Wi-Fi, BLE or 802.15.4 traffic as PCAP files for Wireshark.

- Start, pause and resume by hand, or let **Auto-PCAP** record 3–120 s when an engine fires.
- **802.15.4** and **5 GHz** need a C5 board.
- Saved captures: Settings → Data → Captures.
- **Probes** (top of the PCAP screen): network names nearby phones ask for.

### 802.15.4 wardrive (C5 boards)

Logs Zigbee and Thread smart-home devices during a wardrive.

- Turn on **802.15.4 (Zigbee, Thread)** under the radio picker. Shows on C5 boards, or on a manager with a live C5 node.
- Listens on channels 11–26 for about 2.4 s of every 8 s. Wi-Fi and BLE pause meanwhile.
- Sightings show in lime, in the detections CSV but not WiGLE exports.
- Receive only.

### FPV receiver

On a XIAO ESP32-C5, finds analog 5.8 GHz FPV video transmitters. No picture. Open it from the **FPV receiver** tile on Home.

<p align="center"><img width="300" src="docs/screenshots/ui/fpv-receiver.png" alt="FPV receiver locked on a transmitter on A8, 5725 MHz" /></p>
<ol>
  <li><b>Proximity</b>: the needle moves toward Close as the signal rises.</li>
  <li><b>Channels</b>: brighter is stronger. A bolt marks a flagged transmitter. Tap a cell to hold it.</li>
</ol>

- **Modes:** **Scan** stops on the strongest, **Sweep** keeps the grid live, **Hop** visits flagged channels.
- **Bands** A, B, E, F, R and L. R8, E6, E7 and E8 are out of range. L is experimental.
- A channel is flagged 12 above the noise floor with a steady carrier (**Flag threshold**).
- Flagged channels show in Sky Spy, the Drones list and the feed.
- **Limits:**
  - Wi-Fi engines pause while FPV runs.
  - Won't start with the mesh or ESP-NOW hub on.
  - Not on the T-Dongle-C5 or manager builds.
  - Keep GPIO 1, 0, 23, 7, 10, 5, 3 and 4 unconnected.

<sub>[Back to contents](#contents)</sub>

---

## Hardware

### Boards

Node targets scan. Manager targets connect the phone to a mesh and don't scan.

| Board | Bands | Screen and buttons | microSD | Buzzer | Mesh node | Flasher target |
|---|---|---|---|---|---|---|
| XIAO ESP32-S3 | 2.4 GHz | None | No | GPIO3 (OUI-SPY board) | Yes | `node-xiao_s3` |
| ESP32-S3 N16R8 DevKitC | 2.4 GHz | None | No | GPIO3 | Yes | `node-s3_devkitc` |
| XIAO ESP32-C5 *(experimental)* | 2.4 + 5 GHz | None | No | GPIO25 | Yes | `node-xiao_c5` |
| LilyGO T-Dongle-S3 | 2.4 GHz | LCD, 1 button, RGB LED | Yes | No | Yes | `node-tdongle_s3` |
| LilyGO T-Dongle-C5 *(experimental)* | 2.4 + 5 GHz | LCD, 1 button, RGB LED | Yes | No | Yes | `node-tdongle_c5` |
| M5StickC PLUS | 2.4 GHz | LCD, 3 buttons | No | Built in | No | `node-stickc_plus` |
| M5StickC PLUS2 | 2.4 GHz | LCD, 3 buttons | No | Built in | No | `node-stickc_plus2` |
| M5StickC (original) | 2.4 GHz | LCD, 3 buttons | No | No | No | `node-stickc` |

- **Manager boards:** XIAO ESP32-S3 (`mgr-xiao_s3`), ESP32-S3 DevKitC (`mgr-s3_devkitc`), XIAO ESP32-C5 (`mgr-xiao_c5`), XIAO ESP32-C3 (`mgr-xiao_c3`), ESP32 WROOM (`mgr-wroom`).
- M5Sticks have no mesh. They connect to the phone or run standalone.

### Offline scan and the JCMK node hub

- **Offline scan** (Settings → Node): the board keeps scanning without the phone and uploads on reconnect.
  - With a GPS module fix it also wardrives (one row per device every 5 min, up to 1 MB).
  - **Tag away detections with last GPS** stamps them with the phone's last position.
  - Start the engines you want before you disconnect. They start again after a power cycle.
  - Detector, Flock, Sky Spy and UniPwn hits beep the board's buzzer with your **Alert sounds** tune, or the default chime.
  - With Offline scan off, the board turns its engines off 30 s after the phone disconnects.
- **JCMK node hub** (Settings → Node): adds Wi-Fi networks from [Piglet](https://github.com/hamspiced/piglet) nodes to your wardrive.
  1. Tap **Start hub**.
  2. Power on a Piglet.
  3. Tap **Pair** under **Nearby nodes**.
  - The hub board leaves the mesh while it runs.

### USB radios on Android

No root or custom ROM needed. Plug it in, pick OUI-APEX and tick **Use by default for this USB device**.

#### Wi-Fi adapters

Receive only (monitor mode). First use downloads the chip firmware from [linux-firmware](https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/).

| Chipset | Scans |
|---|---|
| MediaTek MT7921AU | Wi-Fi (2.4 + 5 GHz) and Bluetooth LE |
| MediaTek MT7612U | Wi-Fi (2.4 + 5 GHz) |
| **Realtek RTL8812AU (Recommended)**/ RTL8814AU | Wi-Fi (2.4 + 5 GHz) |
| Atheros AR9271 | Wi-Fi (2.4 GHz) |
| Ralink RT3070 | Wi-Fi (2.4 GHz) |

On the MT7921AU (Alfa AWUS036AXM), pick BLE or WiFi+BLE to scan Bluetooth LE.

#### RTL-SDR

An RTL2832U dongle, USB ID `0bda:2832` or `0bda:2838`.

| Mode | Frequency | What it receives |
|---|---|---|
| **Spectrum** | You set it, 100.1 MHz by default | A live waterfall of signal strength across the band |
| **ADS-B** | 1090 MHz | Aircraft broadcasting their position and identity |
| **Scan** | 315, 433.92, or 915 MHz | The device types you pick from what the rtl_433 decoders recognize: weather stations, utility meters (including Wireless M-Bus and Itron / Silver Spring smart-meter mesh), security sensors, remotes and key fobs, home sensors and tire-pressure sensors |

<p align="center"><img width="360" src="docs/screenshots/tour/12-sdr-scan.png" alt="SDR Scan with decoded devices" /></p>
<ol>
  <li><b>Bands</b>: pick one or more, then tap Start.</li>
  <li><b>Types</b>: tap a chip to show or hide that type.</li>
</ol>

- Tap a decoded device for details or to foxhunt it.
- **ADS-B:** callsign, altitude, speed, photo and flight path. One button uploads to WDGWars.
- **Smart meters:** shows which meter talks to which gateway. Readings are encrypted.

### Optional GPS module

A serial GPS (NEO-6M / NEO-8M, 9600 baud) gives the board its own position.

| GPS | XIAO ESP32-S3 | T-Dongle-S3 | T-Dongle-C5 | M5Stick |
|---|---|---|---|---|
| TX → | GPIO44 | GPIO44 | GPIO12 | GPIO33 |
| RX ← | GPIO43 | GPIO43 | GPIO11 | GPIO32 |

- Other boards: set `-DPIN_GPS_RX=` / `-DPIN_GPS_TX=`.
- Turn it on in Settings → Node → **GPS Source** → **On-board GPS module**. It falls back to phone GPS without a fix.
- On a mesh, a node with a fix sends its position to the manager about every 6 s. With the app connected to the manager, the map shows the node as a green satellite marker. Tap it for position, altitude, accuracy and satellites.

### Standalone controls

Boards with a screen and buttons run without a phone.

#### T-Dongle-S3 / T-Dongle-C5

| Press | Action |
|---|---|
| 1 press | Select next mode |
| 2 presses | Start / stop selected mode |
| Hold | Open detections screen |
| Any press on detections screen | Back to main screen |

Modes: `DETECT FLOCKB FLOCKW FOXHNT SKYSPY UNIPWN WARDRV PCAP`.

Files go to `/OUISPY` on the card:

| File | Contents |
|---|---|
| `det_*.csv` | Every detection, with coordinates when a GPS fix exists |
| `wigle_*.csv` | Wardrive rows; written only with a GPS fix (phone or GPS module) |
| `cap_*.pcap` | Packet captures |

- File names use UTC time once GPS has it, else a boot counter.
- The LED glows green while running and flashes the engine's color on a hit.

#### M5StickC / PLUS / PLUS2

| Button | Press | Action |
|---|---|---|
| **A** (front) | tap | Select next mode |
| **A** | double-tap | Detections screen on / off |
| **A** | hold | Foxhunt the last alert (or the app's target); hold again to stop |
| **B** (side) | tap | Start / stop selected mode |
| **B** | hold | Buzzer on / off (PLUS and PLUS2) |
| **PWR** | tap | Screen brightness, four steps, last is off |
| **PWR** | hold | Power off |

Modes: `DETECT FLOCKB FLOCKW FOXHNT SKYSPY UNIPWN`. Wardrive and PCAP need the app (no SD card).

#### Screens on both

- **Main screen:**
  - Top left: selected mode (amber selected, green running).
  - Top right: `APP` `MSH` `SD` `GPS` status.
  - Left: unique Wi-Fi and BLE counts.
  - Right: foxhunt target, capture bytes, or speed.
  - Bottom: one icon per mode with its hit count.
- **Detections screen:** the 4 latest hits with name, dBm and signal bars.
- Foxhunt targets the app's target, else the board's last alert.
- Watchlist MAC, OUI and UUID targets stay on the board after a reboot. Name targets match in the app only.

<sub>[Back to contents](#contents)</sub>

---

## Mesh

One manager board connects to your phone. Up to 6 node boards, about 200 m away, send it their hits.

### How it works

- Nodes join on their own within about 10 s, over ESP-NOW on channel 1 until you move them.
- Single hop: every node must reach the manager directly.
- **Mode** (Settings → Node → Mesh): off, broadcast (default, plaintext) or encrypted (AES-256-GCM).
- A node silent for 45 s drops off and rejoins when back.
- The manager pushes buzzer, LED, alert, ignore-list, radio and band settings to every node.
- Any mix of node boards works.

### Manage nodes

Settings → Node → Mesh, with a manager connected.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/41-mesh-nodes.png" alt="Mesh page: channel and node list" />
      <ol>
        <li><b>Move fleet</b>: moves every node to the picked channel. See <a href="#fleet-control">Fleet control</a>.</li>
        <li><b>Nodes</b>: board, LIVE or offline, detections, uptime and temperature. Tap a node for its menu.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/43-node-menu.png" alt="A node's menu: rename, position, status and control buttons" />
      <ol>
        <li><b>Name</b>: up to 32 characters, kept on this phone.</li>
        <li><b>Place at my position</b>: saves the node's position for <a href="#triangulation">Triangulation</a>.</li>
        <li><b>Identify / Locate / Reboot</b>: Identify beeps for 10 s. Locate beeps every 2 s until stopped (30 min max).</li>
        <li><b>Read status / Filters</b>: fresh report, or edit what this node watches for.</li>
      </ol></td>
  </tr>
</table>

- **Forget this node** removes an old node. Not the one you're connected to.
- A node with a GPS module fix shows a **GPS** line with its live position above **Place at my position**.
- Control buttons show only for live nodes.

### Node watchlists

- **Install on nodes** (Watchlist → **Add a preset set**): ten presets, such as Axon, Meta glasses, Trackers and Drones.
- **Filters** (a node's menu): one node's own list. It keeps it until the phone sends a new watchlist.
- Each node reports whether it took the list, such as "On 3 of 4 nodes".

<p align="center"><img width="300" src="docs/screenshots/tour/44-node-filters.png" alt="Filters on one node: read, add, replace, clear and presets" /></p>
<ol>
  <li><b>Read</b>: shows the node's rules, each with a remove button.</li>
  <li><b>Replace</b>: swaps the node's list for your phone's watchlist.</li>
  <li><b>Clear</b>: empties the node's list.</li>
  <li><b>Presets</b>: installs one preset on this node only.</li>
</ol>

### Fleet control

Bottom of Settings → Node → Mesh. Needs a manager.

<p align="center"><img width="300" src="docs/screenshots/tour/42-fleet-control.png" alt="Mesh page: signal between nodes and the fleet control buttons" /></p>
<ol>
  <li><b>Signal</b>: how well each node hears each other, every 6 s.</li>
  <li><b>Identify all / Read all</b>: every node beeps, or every node reports.</li>
  <li><b>Update nodes</b>: see <a href="#update-nodes-over-the-mesh">Update nodes over the mesh</a>.</li>
</ol>

- **Reboot all nodes**: every node restarts. The manager stays up.
- **Channel**: moves the mesh to channel 1–11.
  - Every node confirms, then all switch together.
  - If a node doesn't answer in 15 s, nothing moves unless you tap **Move anyway**.
  - A lost node scans 1–11 to find the manager.
- **Fleet metrics**: each node's status, plus charts of detections, wardrive and drones.

<sub>[Back to contents](#contents)</sub>

---

## Connect to other tools

Settings → Data → **Export**:

- **Export & Database Backup**: WiGLE, JSON and KML exports, and full backup and restore.
- **OUI database** → **Check for Update**: downloads Wireshark's latest maker list (once every 7 days at most).

### Meshtastic radio

Send messages, your position or alerts over LoRa from your own Meshtastic radio. Settings → Data → **Meshtastic radio**.

<p align="center"><img width="300" src="docs/screenshots/ui/meshtastic-radio-top.png" alt="Meshtastic radio: the paired radio, connect, change or forget, and the automatic alerts switch" /></p>
<ol>
  <li><b>Connect</b>: close the Meshtastic app first. Default PIN 123456.</li>
  <li><b>Send alerts automatically</b>: off until you turn it on. Below it you pick alert types, limits and where they go.</li>
</ol>

- Sends only on a private channel.
- **Send a message**: up to 200 characters. **Send my position** asks first.
- **Heard on the radio**: recent messages on the channel.
- Automatic alerts are text only, no position. Default 60 s apart, 50 a day max.

### ATAK

Settings → Data → Export → **Send to ATAK**. Sends catches and Remote ID drones as Cursor-on-Target markers over UDP.

- Default target `127.0.0.1:4242` (ATAK on the same phone). Add a UDP input on that port in ATAK.
- Drones go with their pilots. Other catches go at the phone's position. No wardrive rows.
- **SA multicast** (off by default) also sends to `239.2.3.1:6969`, readable by anyone on your Wi-Fi.

### Home dashboard

A web page you run on your own computer. A board plugged into it by USB feeds it the mesh: nodes, map, drones and a searchable detection history. It can also make a node beep, flash or reboot.

<p align="center"><img width="720" src="docs/screenshots/dashboard/overview.jpg" alt="Home dashboard in demo mode: the mesh fleet, the map with nodes and a drone flight, live detections and the detection history" /></p>

**Run it**

```sh
cd tools/home-dashboard
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
.venv/bin/python ouispymesh.py          # open http://127.0.0.1:5077, plug in a board
.venv/bin/python ouispymesh.py --demo   # sample mesh, no board needed
```

- It listens on this computer only.
  - `--lan` lets other devices in. They need the access token it prints.
- Nothing goes online unless you turn on a map layer, TAK, Reticulum, MQTT or Meshtastic.
- More in [its README](tools/home-dashboard/README.md).

**Link the app**

1. Start the dashboard with `--lan`.
2. In the app, open Settings → Data → Export → **Home dashboard**.
3. Enter its address and paste the token.

### Assistant

An AI model answers questions about what the app has seen, explains a device, and writes reports. Turn it on in Settings → Data → **Assistant**. It is off by default.

- **Models:** Ollama on your network, or Claude, OpenAI or Gemini.
- **What it sees:** only what you allow.
  - Each kind of data (devices, drones, location and so on) has its own switch, all off to start.
  - Any change to a board waits for your OK.
  - Your API key stays on the phone.

<sub>[Back to contents](#contents)</sub>

---

## Updates

Flash a board over USB once. After that the app updates it.

### App updates

Settings → About → **Check for update**. **Check at launch** is off by default.

- Only signed releases install. The file's SHA-256 is checked.
- Android: **Install** opens the system installer.
- macOS: **Save to Downloads**, then replace the app.
- iOS: update through TestFlight.
- Maintainers: `python3 sign_ota.py release <apk> <macos zip>` signs, `python3 sign_ota.py verify-release <folder>` checks.

### Firmware updates

Three ways. Each checks the OUI-SPY signature first.

| Way | Where | What moves the file | Needs |
|---|---|---|---|
| **Over Wi-Fi** | Settings → Node → Firmware → **Updates** | The board downloads the newest release from GitHub itself | A Wi-Fi network saved on the board, with **WiFi STA** on |
| **From a file over Bluetooth** | **Flash local .bin** on the same page | The phone sends a `.bin` file to the connected board | The file on the phone |
| **Over the mesh** | **Update nodes** | The phone sends the file to the manager, and the manager sends it to each node | A manager board, and a node `.bin` file or link |

<p align="center"><img width="300" src="docs/screenshots/tour/46-firmware-updates.png" alt="Firmware page during a Wi-Fi update: update available, remote nodes and the progress bar on Download" /></p>
<ol>
  <li><b>Update available</b>: <b>Install via WiFi</b> updates this board. <b>Update All</b> updates the manager and its nodes.</li>
  <li><b>Remote nodes</b>: each node's version. Colored means older.</li>
  <li><b>Update nodes / Update N nodes over WiFi</b>: mesh update page, or Wi-Fi update for every live node.</li>
  <li><b>Flash local .bin</b>: sends a file from the phone over Bluetooth.</li>
</ol>

#### Update over Wi-Fi

1. Save your Wi-Fi on the board ([Firmware page](#firmware-page)).
2. Tap **Check for Update**.
3. Tap **Install via WiFi**. Keep the board powered. The app reconnects when it's done.

- The progress bar shows **Fetch → Download → Verify → Reboot → Online**, and the reason if it stops.
- **Update N nodes over WiFi**: each node downloads its own image and rejoins in about 60–90 s.
- **Update All**: nodes first, then the manager.
- If an old node doesn't report its board, set **Board for nodes on older firmware**.

#### Update from a file

Tap **Flash local .bin** and pick the file. If the name doesn't match the board and role (such as `xiao_s3`, `mgr`), the app warns you first.

#### Update nodes over the mesh

No Wi-Fi needed. Open **Update nodes** from Fleet control or the Firmware page.

<p align="center"><img width="300" src="docs/screenshots/tour/45-update-nodes.png" alt="Update nodes: a signed node image loaded and two nodes picked" /></p>
<ol>
  <li><b>Link</b>: paste a link to a <code>.bin</code>, or pick a file.</li>
  <li><b>Image</b>: name, chip, build, size and signature. Unsigned files show <b>Not usable</b>.</li>
  <li><b>Nodes</b>: tick the nodes to update.</li>
  <li><b>Update</b>: tap twice within 5 s to start.</li>
</ol>

| Tag | Meaning |
|---|---|
| **Current** | The node already runs this build. You can still send it. |
| **Older** | The node runs another build. |
| **Other board** | The file is for another chip or board, a manager build, or too big. You can't tick it, and the line under it says why. |
| **Build unknown** | The node hasn't said which board or build it is. |

1. **Step 1 of 2**: the file goes to the manager.
2. **Step 2 of 2**: the manager sends it to one node at a time.
3. Each node restarts and shows **DONE** with its new version.

- Up to 8 nodes per run. **STOP** cancels.
- A C3 or WROOM manager drops Bluetooth while sending. Allow about 4 min per node.
- A row can also end **SENT** (tap **Read status**), **FAILED** or **STOPPED**.

<sub>[Back to contents](#contents)</sub>

---

## Privacy

### Receive only

Settings → Detection & Alerts → **Privacy** → **Receive only** (off by default). Your boards and phone send nothing while they scan.

<p align="center"><img width="360" src="docs/screenshots/tour/19-privacy.png" alt="Privacy settings: the Receive only switch, the list of what it changes, and Mask identifiers on screen" /></p>
<ol>
  <li><b>While off / While on</b>: what changes. Updates when you flip the switch.</li>
  <li><b>Mask identifiers on screen</b>: hides MACs and names on screen, for screenshots. Exports keep full values.</li>
</ol>

| | Receive only off (default) | Receive only on |
|---|---|---|
| Boards, Wi-Fi | Send probe requests from a random address while wardriving | Send no probe requests |
| Boards, Bluetooth | Send scan requests, so more devices show a name | Send no scan requests, so some devices show no name |
| Boards, Apple devices | Connect for a moment to each nearby Apple device to read its model, such as `Watch6,1` | Don't connect. An Apple Watch can show only as an Apple device |
| Android phone | Runs its own Wi-Fi and Bluetooth scans while phone scanning is on | Starts no scans. It sees only what other apps already found |
| iPhone | Scans with Bluetooth while phone scanning is on | Stops scanning, because iOS always sends scan requests |
| [Make it play a sound](#make-a-tracker-tag-play-its-sound) | Works | Turned off, because it connects to the tag |

The setting reaches every board on connect, and mesh nodes through the manager. USB adapters and SDRs only ever receive.

### Other privacy settings

- Paired boards hide their name and change Bluetooth address every 5–15 min.
- Boards use a new random Wi-Fi and mesh MAC each boot.
- Mesh encryption is off by default. See [Mesh](#mesh).
- No analytics or crash reporting.

<sub>[Back to contents](#contents)</sub>

---

## Internet services

No analytics or crash reporting. The app only connects when you use a feature below. Your data stays on the phone until you upload or export it.

| Service | When the app connects | What it sends | Usage rules the app follows |
|---|---|---|---|
| **Home dashboard** on your computer | You turn on **Home dashboard** (Settings → Data → Export) | Plain HTTP requests to the address you set, every 10 s while that screen is open. Carries the access token if you saved one. | UA `OUI-APEX-app`. No address, no requests. With **Find on this network** on, also one multicast DNS question for `_ouispy._tcp`. |
| [WiGLE](https://api.wigle.net) | Sign in or upload a session | API name + token; session file on upload | On HTTP 429, pauses WiGLE 24h. Each session uploads once, on confirm. |
| [WDGWars](https://wdgwars.pl) | Link an account, upload a session, or turn on **WDG territory** | API key; compressed session file; territory requests | UA `oui-spy-companion/1.0`. Retries an upload twice (2s, 8s) on dropped connection or server error. Honors the server's rate-limit wait. Territory refreshes at most every 5 min. |
| [Overpass API](https://wiki.openstreetmap.org/wiki/Overpass_API) (`overpass-api.de`, fallback `overpass.private.coffee`) | **Mapped ALPRs** on (off by default) and you move the map or open a Flock hit | The map corners in view | UA `oui-spy-companion/1.0`. Caches areas 7 days, one request at a time. On HTTP 429 waits 30s or longer. |
| [OpenFreeMap](https://openfreemap.org) styles: Dark (default), Fiord, Liberty, Bright, Positron | A map is on screen | Tile numbers in view | No account or key, no limit. Tiles cached 30 days (≤50 MB). Shows "OpenFreeMap © OpenMapTiles Data from OpenStreetMap". |
| [USGS The National Map](https://www.usgs.gov/faqs/what-are-terms-uselicensing-map-services-and-data-national-map): Satellite (US) | You pick Satellite (US) | Tile numbers in view | Public domain, no account. US only. Tiles cached 7 days (≤200 MB). Enlarges zoom-16 tiles past zoom 16. Shows USGS credit. |
| [GitHub](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api) firmware | You tap **Check for Update** (Settings → Node → Firmware) | Nothing about you or your board | UA `oui-spy-companion/1.0`. 60 checks/hour per IP; pauses to GitHub's reset. Firmware comes from the same release. |
| [GitHub](https://github.com/lukeswitz/oui-spy-unified-blue/releases) releases | You tap **Check for update** or turn on **Check at launch** (Settings → About) | Nothing about you or your phone | UA `oui-spy-companion/1.0`. Downloads `release.json` and its signature, and the app file only when you tap **Install** or **Save to Downloads**. Off by default; no background checks. |
| Signature sets: [Fieldwatch](https://github.com/OffGridPete/Fieldwatch), [Home Assistant](https://github.com/home-assistant/core), or a link you add | You turn a set on or tap **Update** (Settings → Detection & Alerts → Your Lists → Signature sets) | Nothing | UA `oui-spy-companion/1.0`. https only, 8 MB limit. No background checks. |
| [Wireshark](https://www.wireshark.org/download/automated/data/) | You tap **Check for Update** (Settings → Data → Export → **OUI database**) | Nothing | Downloads Wireshark's MAC vendor list (`manuf.gz`). Limited to once every 7 days. UA `oui-spy-companion/1.0`. |
| Assistant providers: [Anthropic](https://api.anthropic.com), [OpenAI](https://api.openai.com), [Google](https://generativelanguage.googleapis.com), or your own Ollama server | **Assistant** is on, you picked that provider and OK'd it, and you ask, look into a device, write a report or tap **Check** | Your question and what the model reads within the grants (device names and MACs, alerts and so on; positions only with Location); the API key in a header | No background requests. Keys stay in secure storage. Ollama requests go only to the address you set. |
| [FAA DroneZone](https://uasdoc.faa.gov) | You tap **FAA RemoteID Lookup** or **FAA lookup** on a drone | The drone's Remote ID serial | UA `oui-spy-companion/1.0`. Caches a registration 30 days. Retries only on HTTP 502, up to 3×. |

<sub>[Back to contents](#contents)</sub>

---

## Build

Only needed to build it yourself. The web flasher and releases cover normal use.

```bash
pio run -e v3_app_controlled                 # node, XIAO ESP32-S3
pio run -e v3_app_controlled_tdongle_s3      # node, T-Dongle-S3
pio run -e v3_app_controlled_stickc_plus     # node, M5StickC PLUS (also _stickc, _stickc_plus2)
./build_c5.sh                                # node, XIAO ESP32-C5
OUISPY_C5_ENV=v3_app_controlled_tdongle_c5 ./build_c5.sh   # node, T-Dongle-C5
pio run -e v3_node_manager_s3                # manager, XIAO ESP32-S3 (also _s3_devkitc, _xiao_c3, _wroom)
OUISPY_C5_ENV=v3_node_manager_c5 ./build_c5.sh             # manager, XIAO ESP32-C5
```

C5 builds use pioarduino in a separate core dir (`~/.platformio-c5`) via `build_c5.sh`.

```bash
cd companion && flutter pub get && flutter build apk --release   # or ipa / macos
```

Over-the-air updates must be signed with the release key. A USB flash takes any image.

<sub>[Back to contents](#contents)</sub>

---

## Credits

> Runs the [OUI-SPY ecosystem](https://github.com/colonelpanichacks) by colonelpanichacks with additional features.
>
> **Not affiliated with OUI-SPY.**

### Code and techniques

- Upstream engines: [Detector](https://github.com/colonelpanichacks/ouispy-detector), [Foxhunter](https://github.com/colonelpanichacks/ouispy-foxhunter), [Flock You](https://github.com/colonelpanichacks/flock-you), [Sky-Spy](https://github.com/colonelpanichacks/Sky-Spy), [UniPwn](https://github.com/colonelpanichacks/Oui-Spy-UniPwn) by **colonelpanichacks**.
- **colonelpanichacks** (Colonel Panic, MIT): `tools/home-dashboard/` is adapted from the `home-dashboard` folder of [ouispy-detector](https://github.com/colonelpanichacks/ouispy-detector). Details in [companion/NOTICE](companion/NOTICE).
- **Meshtastic** ([protobufs](https://github.com/meshtastic/protobufs), GPL-3.0): the Meshtastic radio link uses the Bluetooth UUIDs and message field numbers from the Meshtastic protocol. No Meshtastic code is included. Details in [companion/NOTICE](companion/NOTICE).
- **colonelpanichacks** ([OUI SPY Unified Blue](https://github.com/colonelpanichacks/oui-spy-unified-blue), MIT): the AXEOFF and BLE Sniff engines port its Axon signatures, advert filter bits and link-layer frame layout. Details in [companion/NOTICE](companion/NOTICE).
- **Will Greenberg** ([flock-you](https://github.com/wgreenberg/flock-you)): XUNTONG `0x09C8` detection.
- **@NitekryDPaul / OrdoOuroborous** ([@nitekry](https://github.com/nitekry)): promiscuous Flock OUI set and the addr1 receiver technique.
- **DeFlockJoplin** ([flock-you](https://github.com/DeflockJoplin/flock-you)): wildcard-probe signature.
- **OffGridPete** ([Fieldwatch](https://github.com/OffGridPete/Fieldwatch), MIT): the app's signature catalog starts from Fieldwatch catalog 92. The advertisement decoder, device explanations, signature engine, field decoder, pairing-flood and co-travel code are Dart ports of Fieldwatch. Details in [companion/NOTICE](companion/NOTICE).
- **Twotoz** ([C5VRX](https://github.com/Twotoz/C5VRX), GPL-3.0): the FPV receiver uses its published technique for tuning the C5 and reading the receiver data. We wrote our own code. Details in [companion/NOTICE](companion/NOTICE).

### Data and libraries

- Catalog entries from [Home Assistant](https://github.com/home-assistant/core) Bluetooth matchers, the [buttplug.io](https://github.com/buttplugio/buttplug) device config, and [Theengs Decoder](https://github.com/theengs/decoder) device identifiers.
- Fast Pair model names: the [WhisperPair](https://github.com/KULeuven-COSIC/WhisperPair) model list by KU Leuven COSIC (CC BY 4.0).
- Company and service IDs: [Bluetooth SIG assigned numbers](https://bitbucket.org/bluetooth-SIG/public).
- OUI sources: [zmattmanz](https://github.com/zmattmanz), [dougborg/AirHound](https://github.com/dougborg), [VirtuallyScott](https://github.com/VirtuallyScott).
- Vendor OUIs: IEEE MA-L, MA-M and MA-S registries via [Wireshark manuf](https://www.wireshark.org/download/automated/data/manuf.gz).
- Firmware libraries: [NimBLE-Arduino](https://github.com/h2zero/NimBLE-Arduino), [TinyGPS++](https://github.com/mikalhart/TinyGPSPlus), [Adafruit GFX](https://github.com/adafruit/Adafruit-GFX-Library); ESP-IDF ESP-NOW and mbedTLS.
- Map tiles: [OpenFreeMap](https://openfreemap.org/) with [OpenMapTiles](https://openmaptiles.org/) and [OpenStreetMap](https://www.openstreetmap.org/copyright) data; satellite imagery from [USGS The National Map](https://www.usgs.gov/programs/national-geospatial-program/national-map).

<sub>[Back to contents](#contents)</sub>

---

## Disclaimer

OUI-APEX is for security research, privacy auditing and education only. By using it, you agree to the following.

- **Your risk:** you use it at your own risk, and you alone are responsible for how you use it.
- **No warranty:** the firmware, the app and the flasher are provided "as is", without warranty of any kind. See [LICENSE](LICENSE).
- **No liability:** the authors and contributors are not liable for any damage or loss from their use, including a board that no longer boots after a flash.
- **Follow the law:** laws on radio monitoring, recording and tracking differ by country and state. Check yours before you scan. Don't use it to track people without their consent, or to get into networks or devices you don't own.

<sub>[Back to contents](#contents)</sub>
