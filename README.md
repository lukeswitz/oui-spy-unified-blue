<div align="center">

[![Release](https://img.shields.io/github/v/tag/lukeswitz/oui-spy-unified-blue?sort=semver&label=pre-release&color=green)](https://github.com/lukeswitz/oui-spy-unified-blue/releases)
[![TestFlight](https://img.shields.io/badge/TestFlight-Join-blue.svg?logo=apple)](https://testflight.apple.com/join/5RCKgnJ2)
![Platforms](https://img.shields.io/badge/iOS%20%7C%20macOS%20%7C%20Android-1BA1E2)
![Firmware](https://img.shields.io/badge/firmware-ESP32-ff6600)
[![CodeQL](https://github.com/lukeswitz/oui-spy-unified-blue/actions/workflows/github-code-scanning/codeql/badge.svg)](https://github.com/lukeswitz/oui-spy-unified-blue/actions/workflows/github-code-scanning/codeql)

# OUI-APEX

<b>OUI-APEX is firmware for small ESP32 boards plus a phone app. Together they find surveillance cameras, tracker tags, drones and other radios around you.</b> It also wardrives, uses USB Wi-Fi adapters and RTL-SDR dongles on Android, and can send its alerts to a Meshtastic radio or ATAK.

_Huge thanks to col.panic for his work and support_

<a href="#get-started"><b>Get started</b></a> &middot; <a href="#using-the-app"><b>Using the app</b></a> &middot; <a href="#what-it-detects"><b>What it detects</b></a> &middot; <a href="#hardware"><b>Hardware</b></a> &middot; <a href="#mesh"><b>Mesh</b></a> &middot; <a href="#privacy"><b>Privacy</b></a>

> Runs OUI-SPY ecosystem by [colonelpanichacks](https://colonelpanic.tech) with additional features
>
> Beta, possible unexpected behavior. *Not officially affiliated with OUI-SPY*

<table>
  <tr>
    <td width="50%" valign="top"><img width="200" src="docs/screenshots/tour/00-map.png" alt="Map after a short wardrive: hits along the route, a drone, Flock and detector hits" /></td>
    <td width="50%" valign="top"><img width="349" src="docs/screenshots/ui/home-photo.jpg" alt="Phone running OUI-APEX on the Home screen with an RTL-SDR connected" /></td>
  </tr>
</table>

</div>


**OUI-APEX has two parts:**
1. The **firmware** goes on an [OUI-SPY](https://colonelpanic.tech) board or another small ESP32 board. The board does the scanning.
2. The **app** goes on your phone. It controls the boards, shows what they find, and uploads your wardrives to WiGLE and WDGWars. The phone can also scan by itself, with less detail.

## Contents

1. [What you need](#what-you-need)
2. [Get started](#get-started)
3. [Using the app](#using-the-app)
4. [Settings](#settings)
5. [What it detects](#what-it-detects)
6. [Alerts and watches](#alerts-and-watches)
7. [Map and drones](#map-and-drones)
8. [Captures and special receivers](#captures-and-special-receivers)
9. [Hardware](#hardware)
10. [Mesh](#mesh)
11. [Integrations & Data](#connect-to-other-tools)
12. [Updates](#updates)
13. [Privacy](#privacy)
14. [Internet services](#internet-services)
15. [Build](#build) · [Credits](#credits) · [Disclaimer](#disclaimer)

## What you need

You need the app and, for full detection, at least one ESP32 board.

| | Android | iPhone / macOS |
|---|---|---|
| Phone scans | Bluetooth, Wi-Fi | Bluetooth |
| Detects on its own (no board) | Wi-Fi networks and Bluetooth devices. Drones that send Remote ID over Bluetooth or Wi-Fi / Wi-Fi Aware | Bluetooth devices, no drones |
| Full-feature hardware | ESP32 board(s), RTL-SDR, USB Wi-Fi adapter | ESP32 board(s) |

| Setup | What you need | What you get |
|---|---|---|
| **Phone only** | The app, with **Use this device** on | Wardrive, classify, alert and foxhunt with the phone's own radios. Android also detects drones by Remote ID. |
| **App + board** | The app connected to one ESP32 board over Bluetooth | The board runs the engines. The app controls it, shows the feed and map, adds phone GPS, and saves PCAPs. |
| **Mesh** | One manager board connected to the phone, and up to 6 node boards up to about 200 m away | The manager collects every node's hits, and settings from the app reach all nodes. See [Mesh](#mesh). |
| **Phone + USB radios** | Android, with an RTL-SDR and/or a USB Wi-Fi adapter plugged in | The SDR decodes 315 / 433 / 915 MHz devices and ADS-B aircraft. A USB Wi-Fi adapter scans Wi-Fi, and the MT7921AU also scans Bluetooth LE. Both run alongside the phone's radios. |
| **Standalone** | A board with a screen and buttons, and no phone | You start engines from the buttons. T-Dongles log to microSD. M5Sticks beep and show hits on screen. See [Standalone controls](#standalone-controls). |

[Hardware](#hardware) lists every supported board and USB radio.

## Get started

1. **Flash a board** from the [web flasher](https://lukeswitz.github.io/oui-spy-unified-blue/) in Chrome or Edge over USB. Pick your board's **(node)** entry, or its **(manager)** entry for the one board your phone connects to in a mesh. Later updates come from the app.
2. **Install the app:** [Android / macOS](https://github.com/lukeswitz/oui-spy-unified-blue/releases/latest) or [iOS / macOS TestFlight](https://testflight.apple.com/join/5RCKgnJ2). On macOS, Gatekeeper blocks the first launch of the release zip because it is not notarized. [TestFlight](https://testflight.apple.com/join/5RCKgnJ2) builds are.
3. **Open the app** and go through the permission steps. On Android, set Location to **Allow all the time**, or scanning stops when the screen is off.
4. **Connect your hardware** as described in [Connect your hardware](#connect-your-hardware).

> [!IMPORTANT]
> **Turn off Android's Wi-Fi scan limit.** Android allows four Wi-Fi scans every two minutes and fails the rest.
>
> 1. **Settings → About phone**: tap **Build number** seven times to turn on Developer options.
> 2. **Settings → System → Developer options → Networking**: turn off **Wi-Fi scan throttling**.
>
> Menu paths vary by phone. USB Wi-Fi adapters are not limited.

### First launch

The app asks for each permission on its own screen, then opens Home. The screens in this README are the app itself on Android, filled with made-up devices along a made-up drive through Greenwich, London. The numbers on each screen match its key.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/01-permissions.png" alt="Permission step: Bluetooth" />
      <ol>
        <li><b>Progress</b>: which permission step you are on. Android asks for five.</li>
        <li><b>Continue</b>: your phone shows its own prompt next.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/02-location-always.png" alt="Permission step: location all the time" />
      <ol>
        <li><b>Location all the time</b>: needed to keep wardriving with the screen off.</li>
        <li><b>Continue</b>: opens Settings. Choose <b>Allow all the time</b>, then go back.</li>
      </ol></td>
  </tr>
</table>

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/03-first-launch.png" alt="Home on first launch" />
      <ol>
        <li><b>Status</b>: board link and GPS fix.</li>
        <li><b>Shortcuts</b>: the arrows open the Connect screen. The phone icon starts the phone scan.</li>
        <li><b>Use this device</b>: scan with the phone's own radios, no board needed.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/18-signature-sources.png" alt="Signature sources prompt on first launch" />
      <ol>
        <li><b>Online sets</b>: the Fieldwatch stock catalog and Home Assistant's Bluetooth device list. They download from GitHub only when you turn them on.</li>
        <li><b>Extended Flock OUI set</b>: a board setting, off by default. It roughly doubles the Flock maker prefixes and gives more false positives. Connect a board to change it.</li>
        <li><b>Save / Not now</b>: the prompt shows once per app version. Change these later in Settings → Detection & Alerts → Your Lists → Signature sets.</li>
      </ol></td>
  </tr>
</table>

### Connect your hardware

| Hardware | How to connect it |
|---|---|
| **ESP32 board** | Flash it, power it, then tap **Connect** on Home and pick it. Enter the PIN `123456`. The app then asks you to set your own. A board with no paired phone accepts any phone. Once paired, it accepts a new phone only in the 2 minutes after it powers on. |
| **More boards (mesh)** | Flash one board with a manager target (`mgr-…`) and up to 6 others with node targets (`node-…`). Connect the phone to the manager. The nodes join it on their own within about 10 seconds. See [Mesh](#mesh). |
| **USB Wi-Fi adapter or RTL-SDR** (Android) | Plug it into the phone. When Android asks which app should use it, pick OUI-APEX and tick **Use by default for this USB device**. A Wi-Fi adapter needs internet the first time to download its chip's firmware. See [USB radios on Android](#usb-radios-on-android). |
| **Meshtastic radio** | Close the Meshtastic app, then go to Settings → Data → **Meshtastic radio** → **Find a radio** and pick yours. Then pick one of its private channels. See [Meshtastic radio](#meshtastic-radio). |

After pairing, the board hides its name, changes its Bluetooth address every 5 to 15 minutes, and refuses phones it doesn't know. Your paired phone reconnects to it on its own.

- To change the PIN, go to Settings → Node → Firmware → **Bluetooth PIN**.
- To pair another phone, restart the board. It accepts one new phone in the 2 minutes after it powers on. After you update an S3, C3 or older ESP32 board, forget it in your phone's Bluetooth settings and pair again.
- To forget a paired board, hold it on the Connect screen.
- To rename a board, tap the pencil next to it on the Connect screen. The pencil shows after the board's first connection.

## Using the app

The app has four main screens, reached from the tabs at the bottom.

- **Home** has the session bar, where you pick targets and radios and tap Start, Pause or Stop. Below it is one card per engine. The status bar at the top shows the board link, the GPS fix and how many nodes are online.
- **Detections** has three tabs. **Live** lists every hit, with filter, sort, search and export. **Devices** groups what the app heard by type. **Alerts** lists every alert and every saved Flock, Detector, drone and SDR hit, newest first.
- **Map** shows your route and every hit on it. Pick targets and radios there too, then tap Start. Each session saves as a WiGLE CSV that you can upload to [WiGLE](https://wigle.net) and [WDGWars](https://wdgwars.pl) or replay on the map.
- **Settings** has six menus. [Settings](#settings) walks through every page.
  - **[App](#app-settings)**
  - **Scanning**
    - [Timing & Re-log](#scan-timing-and-channels)
    - [Channels & Band](#scan-timing-and-channels)
    - [External Adapters](#external-adapters)
    - [Split Between Nodes](#split-channels-between-mesh-nodes)
  - **Detection & Alerts**
    - [What to Watch For](#choose-what-alerts-you)
    - [Notifications](#sounds-and-muting)
    - [Your Lists](#your-lists)
    - [This Phone](#this-phone)
    - [Privacy](#receive-only)
  - **Node**
    - [Sound & Lights](#sounds-and-muting)
    - [GPS Source](#optional-gps-module)
    - [Flock Detection](#flock-confidence)
    - [Offline Scan](#offline-scan-and-the-jcmk-node-hub)
    - [Mesh](#mesh)
    - [Firmware](#firmware-updates)
    - [JCMK Node Hub](#offline-scan-and-the-jcmk-node-hub)
  - **Data**
    - [Accounts](#accounts-and-capture-database)
    - [Capture Database](#accounts-and-capture-database)
    - [Captures](#packet-capture)
    - [Export](#connect-to-other-tools)
    - [Meshtastic radio](#meshtastic-radio)
    - [Triangulation](#triangulation)
    - [Assistant](#assistant)
  - **[About](#about)**

### Start a scan

Pick what to look for and which radios to use, then tap Start.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/04-home-ready.png" alt="Home before a scan" />
      <ol>
        <li><b>Counters</b>: unique devices, engines running, and hits per minute.</li>
        <li><b>Targets</b>: Flock cameras, drones, every Wi-Fi and BLE device (Scan), and your watchlist (Detect).</li>
        <li><b>Start</b>: starts a session. The app then asks which radio each board uses.</li>
        <li><b>Engine cards</b>: turn one engine on or off by itself.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/05-home-running.png" alt="Home during a scan" />
      <ol>
        <li><b>Status</b>: what is scanning and how good the GPS fix is.</li>
        <li><b>Pause / Stop</b>: pause or end the session. A stopped session is saved.</li>
        <li><b>Hit counts</b>: hits per engine this session, next to its switch.</li>
      </ol></td>
  </tr>
</table>

When you tap **Start** with a mesh, a board, phone scanning or a USB adapter that also does Bluetooth, the app first asks which radio each one uses for this session.

<p align="center"><img width="300" src="docs/screenshots/tour/47-node-radios.png" alt="Node radios: Wi-Fi, BLE or Both for each mesh node" /></p>
<ol>
  <li><b>Each node</b>: pick <b>WiFi</b>, <b>BLE</b> or <b>Both</b> for this session.</li>
  <li><b>Start</b>: starts the session with these radios. <b>Cancel</b> goes back without starting.</li>
</ol>

To give each node its own Wi-Fi channels instead, use [Split channels between mesh nodes](#split-channels-between-mesh-nodes).

While a session runs, an iPhone shows live counts and alerts on the Lock Screen, in the Dynamic Island, and in CarPlay on iOS 26. Android shows them in an ongoing notification, along with the last alert.

### Detections

Everything the boards and the phone hear shows up here as it comes in. Tap a row to open its details: what the device probably is, why the app thinks so, and buttons to foxhunt, map, mute, note or export it.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/06-live.png" alt="Live detections list" />
      <ol>
        <li><b>Live counts</b>: nodes online, devices heard now and today, live drones, unread alerts, MACs kept, and the last 24 hours. Tap the top line to fold it into one line; the app remembers your choice.</li>
        <li><b>Tools</b>: filter, sort, group Wi-Fi clients under their network, open Alerts, and more.</li>
        <li><b>Top vendors and Flock</b>: tap a vendor to list its devices first.</li>
        <li><b>A drone</b>: its Remote ID, the radio that heard it, and its altitude.</li>
        <li><b>A network</b>: one row per network name. "3 MACs" counts the radios that use it.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/07-device-sheet.png" alt="Details of a Wi-Fi network" />
      <ol>
        <li><b>MACs</b>: every MAC that uses this network name.</li>
        <li><b>Buttons</b>: <b>Foxhunt this device</b> follows its signal to the source. <b>Trust this network</b> warns you later about lookalikes (see <a href="#watches">Watches</a>). The others map, mute, name, export, copy or delete it.</li>
        <li><b>What this looks like</b>: the app's best guess, in plain words.</li>
        <li><b>Details</b>: its address type, signal and when it was heard. Hold a row to copy its value.</li>
      </ol></td>
  </tr>
</table>

<p align="center"><img width="300" src="docs/screenshots/tour/16-devices.png" alt="Devices grouped by type" /></p>
<ol>
  <li><b>Tools</b>: filter, sort, group by type, and group Wi-Fi clients under their network.</li>
  <li><b>A device type</b>: tap to open it. The handle arranges the sections.</li>
  <li><b>A camera you drove past</b>: its line shows the signal getting stronger, then weaker.</li>
  <li><b>With you</b>: the walking icon marks a device that moves with you, such as your own earbuds.</li>
</ol>

To search everything, open search on Live and type. Every word you type must match a MAC, name, maker, reason or node. Chips then show how many matches are in Devices, Alerts, Drones, Nodes and Wardrive. Tap a chip or **Everything** to list the matches, and tap one to open it.

The info button at the right end of the Detections tab row explains each tab and icon. These are the icons you will see most:

| Icon | What it does |
|---|---|
| **Two arrows** (Home) | Opens the Connect screen, with or without a board linked. |
| **Funnel** | Filters by engine, radio, node or class. |
| **Arrow** | Opens the sort sheet. See [Sort](#sort). |
| **Layers** | Indents each Wi-Fi client under the network it uses. On Live and Devices. |
| **Shapes** (Devices) | Switches between class sections and one flat list. |
| **Clock** (Live) / **Antenna** (Alerts) | Opens Alerts / goes back to Live. |
| **Folder** (Alerts) | Opens saved sessions. |
| **Three dots** | More actions for the tab, such as search, export and clear. |
| **Crossed arrows** on a row | The device uses a random MAC. |
| **Crossed-out eye** on a row | The network hides its name. |
| **Lock** on a row | The network security, such as WPA2. |
| **Walking person** on a row | A loud Bluetooth device that keeps moving with you. |

### Sort

Tap the arrow on Live, Devices or Alerts to open the sort sheet. Tap an order to use it. A new order starts descending. Tap the same order again, or the **Descending** / **Ascending** pill, to reverse it. The line under the orders on Live and Alerts says what you get, such as "Strongest signal first".

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/48-sort-live.png" alt="Sort sheet on Live with TIME picked, descending" />
      <ol>
        <li><b>Direction</b>: tap to switch between descending and ascending.</li>
        <li><b>Orders</b>: the one in color is in use. Tap it again to reverse it.</li>
        <li><b>What you get</b>: the current order in words.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/49-sort-devices.png" alt="Sort sheet on Devices with RSSI picked" />
      <ol>
        <li><b>Direction</b>: the same pill as on Live.</li>
        <li><b>Orders</b>: Devices adds how sure the class is and when each device was first seen.</li>
      </ol></td>
  </tr>
</table>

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

On Live, tapping a vendor under **Top vendors** switches the order to **VENDOR** and lists that vendor's devices first.

### Alerts

The Alerts tab lists every alert and every Flock, Detector, drone and SDR hit, newest first. You choose which device types alert you in [What to Watch For](#choose-what-alerts-you).

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/08-alerts.png" alt="Alerts list" />
      <ol>
        <li><b>Dismiss all / Silence all</b>: mark every alert read, or stop sounds and notifications until you turn them back on.</li>
        <li><b>An alert on a device</b>: shown on that device's row, here a drone hovering near you.</li>
        <li><b>A watch alert</b>: here an aircraft circling you. Tap a row for the map, the device and Delete.</li>
        <li><b>A Flock or detector hit</b>: its confidence, channel and how often it was heard. Unread alerts are tinted.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/11-what-to-watch.png" alt="Settings, What to Watch For" />
      <ol>
        <li><b>Alert threshold</b>: how sure a detector hit must be before it notifies you.</li>
        <li><b>Bell</b>: notify, or only log it.</li>
      </ol></td>
  </tr>
</table>

[Alerts and watches](#alerts-and-watches) covers the watchlist, alert sounds and muting.

### Map

The map puts each hit where you heard it, along your route. A number on the map is how many hits share that spot.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/10-map-list.png" alt="Map during a wardrive with the Flock list open" />
      <ol>
        <li><b>Session</b>: time recording, and counts of Wi-Fi, Flock, drone, detector and BLE hits.</li>
        <li><b>Flock list</b>: tap the chip to open or close it. Tap a row to zoom the map to it. Drones and detector hits have their own lists.</li>
        <li><b>Drive</b>: distance, speed, hits per km, and Stop / Pause.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/09-map.png" alt="A saved wardrive session on the map" />
      <ol>
        <li><b>Saved session</b>: unique devices, total hits and distance.</li>
        <li><b>Lists</b>: Flock, drone and detector hits from this session.</li>
        <li><b>A drone</b>: its flight path and its pilot.</li>
        <li><b>A cluster</b>: tap it to list the devices there.</li>
        <li><b>Sessions</b>: open, export or delete saved sessions.</li>
      </ol></td>
  </tr>
</table>

[Map and drones](#map-and-drones) covers pins, offline maps, map layers, the drone list and zones.

### Sessions and reports

The app saves every session. Open one to replay it on the map or to read its report.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/13-sessions.png" alt="Saved sessions list" />
      <ol>
        <li><b>Select, Import, Clear all</b>: pick several sessions, load a WiGLE CSV, or delete them all.</li>
        <li><b>A session</b>: when, how long, how far, and its Wi-Fi, BLE, Flock, drone and detector counts. Tap it to replay it on the map. <b>CSV</b> shares two files: <code>ouispy_all_…csv</code> holds every hit, iPhone hits included, and <code>ouispy_wardrive_…csv</code> holds only hits with a MAC address and a GPS fix. Upload the wardrive file if you upload to WiGLE or WDGWars by hand. The app's upload buttons send that file for you.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/14-report.png" alt="Wardrive report, top" />
      <ol>
        <li><b>Totals</b>: Wi-Fi networks, how many were new, and Bluetooth devices.</li>
        <li><b>Wi-Fi networks</b>: new, seen before, hidden, and per band.</li>
      </ol></td>
  </tr>
</table>

<p align="center"><img width="300" src="docs/screenshots/tour/15-report-detail.png" alt="Wardrive report, details" /></p>
<ol>
  <li><b>Detections</b>: Flock cameras, drones and watchlist hits.</li>
  <li><b>Alerts</b>: every alert kind raised during the session. Further down, whether it was uploaded to WiGLE and WDGWars.</li>
</ol>

### Accounts and capture database

Link your WiGLE and WDGWars accounts in Settings → Data → **Accounts** to upload sessions. Once one is linked, the bottom of Home shows it under **Wardrive accounts** with its rank and counts. Tap it to open Settings → Data. Settings → Data → **Capture Database** totals everything your own wardrives have logged.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/23-accounts.png" alt="Accounts: linked WiGLE and WDGWars accounts with their stats" />
      <ol>
        <li><b>WiGLE</b>: enter your API name and token to link it. Once linked, it shows your rank and the Wi-Fi, Bluetooth and cell networks you found.</li>
        <li><b>Donate data to WiGLE</b>: lets WiGLE license an anonymized copy of your uploads. Off keeps them for non-commercial use.</li>
        <li><b>Refresh / Unlink</b>: reload your stats or remove the account.</li>
        <li><b>WDGWars</b>: enter your API key to link it. Once linked, it shows your rank, gang, counts and the daily new-AP quota.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/24-capture-database.png" alt="Capture database totals, channels, vendors and encryption" />
      <ol>
        <li><b>Totals</b>: unique devices, Wi-Fi, BLE, network names, sessions and hits.</li>
        <li><b>Channel distribution</b>: how many networks were heard on each channel.</li>
        <li><b>Top vendors and Flock vendors</b>: the makers seen most often.</li>
        <li><b>Encryption</b>: how many networks use each kind of security.</li>
      </ol></td>
  </tr>
</table>

### Scan timing and channels

In Settings → Scanning you set how long the board listens on each Wi-Fi channel and on Bluetooth, and when it logs a device it already logged.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/25-timing.png" alt="Timing and re-log settings" />
      <ol>
        <li><b>Wardrive RSSI</b>: how much a seen device's signal must change before it is logged again, for Wi-Fi and BLE.</li>
        <li><b>Scan timing</b>: how long the board stays on channels 1, 6 and 11 and on the others, how often it sweeps every Wi-Fi channel, and how long and how often it scans Bluetooth. Lower values scan faster and use more battery.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/26-channels.png" alt="Channels and band settings" />
      <ol>
        <li><b>Channel range</b>: the first and last 2.4 GHz channel to scan. A narrower range spends more time on each channel. C5 boards also pick the Wi-Fi band here.</li>
      </ol></td>
  </tr>
</table>

### Split channels between mesh nodes

With a manager connected, Settings → Scanning → **Split Between Nodes** decides whether your mesh nodes share out the Wi-Fi channels. It is off by default, and then every node scans the whole channel range from Channels & Band.

When you turn on **Split channels between nodes**, the app lists each live node with its board. It starts by dividing the channel range evenly between them, and you can change any node's **From** and **To** 2.4 GHz channel. On a C5 node you also pick its **Band**: the Channels & Band setting, 2.4 GHz only, 5 GHz only, or both. **Split evenly** divides the range again. The manager keeps the plan and sends each node its channels as soon as you change them, also in the middle of a scan.

<p align="center"><img width="300" src="docs/screenshots/tour/50-split-nodes.png" alt="Split Between Nodes: each node with its own channel range" /></p>
<ol>
  <li><b>Split channels between nodes</b>: on gives each node the channels below. Off, every node scans the whole range.</li>
  <li><b>Split evenly</b>: divides the range between the live nodes again.</li>
  <li><b>A node</b>: its board and the first and last 2.4 GHz channel it scans.</li>
  <li><b>Band</b>: shows only for a C5 node.</li>
</ol>

### Phone scan

The phone can scan with its own radios, with or without a board. Tap **Use this device** on Home or the Connect screen, or the phone icon in the status bar, to start it. It is off at launch.

With no board connected, **Start** turns the phone scan on, and only the scan target records. **Flock**, **Drone** and **Detect** are dimmed, because those targets switch on board engines.

On an iPhone, a few things work differently because of iOS:

- iPhone hits are left out of the WiGLE CSV, because iOS hides MAC addresses. A session with nothing to upload shows no WiGLE or WDGWars button.
- iOS removes Apple's manufacturer data, so a nearby iPhone, AirPods or AirTag arrives as a blank advert. The app lists it as *Possibly Apple, hidden by iOS*.
- The app then connects to that device for a moment and checks its services, such as Find My and the AirTag service, and reads its model number, such as `Watch6,1`. That names what kind of device it is. It never does this to your own boards.

### Tips

- If notifications pile up within a minute, the app offers to turn them off for the noisiest type. It still logs those detections.
- To hide addresses before you take a screenshot, turn on **Mask identifiers on screen** in Settings → Detection & Alerts → Privacy.
- If you don't know what an icon means, tap the info button on that screen. It explains each tab and icon there.

## Settings

You set up most of what the app and the boards do in Settings. It opens on six menus. Each one opens a list of pages, and this section covers every page in order.

<p align="center"><img width="300" src="docs/screenshots/tour/40-settings.png" alt="Settings menus: App, Scanning, Detection and Alerts, Node, Data and About" /></p>
<ol>
  <li><b>App</b>: theme, units, time format and auto-connect. These stay on this phone.</li>
  <li><b>Scanning</b>: how long the boards listen, which channels they use, USB adapters, and how mesh nodes share channels.</li>
  <li><b>Detection & Alerts</b>: what alerts you, how, your lists, the phone's own watches and privacy.</li>
  <li><b>Node</b>: the connected board's own settings. The line under it names the board, its ID and its firmware.</li>
  <li><b>Data</b>: accounts, your capture database, saved captures, exports and links to other tools.</li>
  <li><b>About</b>: the app version and app updates.</li>
</ol>

Most pages under **Node** need a connected board. Without one they show **NO NODE CONNECTED**. A setting the connected board can't use stays on screen, dimmed, with the reason under it.

### App settings

- **Theme** lists ten looks: Paper dark, Paper, Graphite, Black, Slate, Default, Cyberpunk, Terminal, Minimal light and Minimal dark. **Dark Mode** shows only with Default.
- **Imperial Units** switches distances, speeds and altitudes from km, km/h and m to mi, mph and ft.
- **24-Hour Time** shows times as 20:13 instead of 8:13 PM.
- **Auto-connect on launch** reconnects to the last board when the app opens. It is off by default, and then you connect from Home.

### Scanning

**Timing & Re-log** and **Channels & Band** are described with their screenshots in [Scan timing and channels](#scan-timing-and-channels). These are the values each control takes:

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

#### External adapters

Settings → Scanning → **External Adapters** lists the USB radios plugged into an Android phone. **OPEN** next to RTL-SDR opens the SDR screen. Each Wi-Fi adapter has a card with its USB ID, **START** or **STOP**, and how many access points it has heard. If an adapter is plugged in but missing, tap **REFRESH**. See [USB radios on Android](#usb-radios-on-android).

**Split Between Nodes** has its own section: [Split channels between mesh nodes](#split-channels-between-mesh-nodes).

### Detection & Alerts

**What to Watch For** is covered in [Choose what alerts you](#choose-what-alerts-you), **Notifications** in [Sounds and muting](#sounds-and-muting), and **Privacy** in [Receive only](#receive-only).

#### Your lists

Settings → Detection & Alerts → **Your Lists** holds everything you add by hand.

<p align="center"><img width="300" src="docs/screenshots/tour/36-your-lists.png" alt="Your Lists settings" /></p>
<ol>
  <li><b>Watchlist</b>: the devices you want alerts on. Add rules or import them. See <a href="#watchlist">Watchlist</a>.</li>
  <li><b>My signatures and Signature sets</b>: signatures you saved from devices, and the extra sets you turned on. See <a href="#classification">Classification</a>.</li>
  <li><b>Trusted networks</b>: your own Wi-Fi names. The app warns you when a lookalike shows up.</li>
  <li><b>Ignore list</b>: devices that are never logged or alerted on.</li>
  <li><b>Search all captures</b>: counts, GPS coverage and a search over every stored session and import.</li>
</ol>

To add to the ignore list, open **Ignore list** and tap **+**. Pick **SSID** (a network name), **MAC** (one address) or **OUI** (every address from one maker), type the value, and add a label if you like. Under **APPLIES TO**, pick **WiFi + BLE**, **WiFi only** or **BLE only**, then tap **ADD**. A matching device is left out of the feed, CSV exports, the database and alerts. Each entry has a switch to pause it, and you swipe an entry left to delete it.

#### This phone

Settings → Detection & Alerts → **This Phone** sets what the phone watches by itself.

- **Also scan with this phone** adds the phone's own Bluetooth scan to your boards. It is off at launch. While [Receive only](#receive-only) is on, the phone starts no scans of its own.
- **Cell network watch** (Android) warns on a drop to 2G or 3G, or a new tower at a place you have been before. Off by default.
- **GPS spoofing & jamming** (Android) warns when GPS looks faked or jammed. Off by default.

### Node

**Sound & Lights** is in [Sounds and muting](#sounds-and-muting). **Buzzer Volume** runs from 1 to 255 and **NeoPixel Brightness** from 0 (off) to 255. A board with no buzzer shows the buzzer controls dimmed.

**GPS Source** is in [Optional GPS module](#optional-gps-module), **Flock Detection** in [Flock confidence](#flock-confidence), **Offline Scan** and **JCMK Node Hub** in [Offline scan and the JCMK node hub](#offline-scan-and-the-jcmk-node-hub), and **Mesh** in [Mesh](#mesh).

#### Firmware page

Settings → Node → **Firmware** shows the connected board and holds its Wi-Fi network, its Bluetooth PIN, updates and resets. Updating is covered in [Firmware updates](#firmware-updates).

<p align="center"><img width="300" src="docs/screenshots/tour/33-firmware.png" alt="Firmware settings: board info and Wi-Fi network" /></p>
<ol>
  <li><b>Manager info</b> (or <b>Node info</b>): firmware version, board, ID and free memory. It also shows the boot count and chip temperature when the board reports them, and a warning when the app and the board speak different protocol versions.</li>
  <li><b>WiFi network and WiFi STA</b>: the network the board joins to download updates. The top line says whether it is connected, joining, saved or empty, with the board's address and signal once it is on.</li>
  <li><b>WiFi SSID, Password, Save, Disconnect and Wipe</b>: set, drop or erase the network, as below.</li>
</ol>

To give a board your Wi-Fi network:

1. Turn on **WiFi STA**. While it is off, the board never joins Wi-Fi, and updates over Wi-Fi fail.
2. Type the network name in **WiFi SSID** and its password in **Password**.
3. Tap **Save**. The board tries to join for up to 20 seconds, and the app shows its address and signal when it is connected.

**Disconnect** drops the network and keeps it saved. **Wipe** asks first, then makes the board forget the network and password.

**Bluetooth PIN** changes the code a phone enters to pair. A new board uses `123456`.

Under **Danger zone**, **Reboot Device** restarts the board and keeps its settings. **Factory Reset** asks first, then erases the board's watchlists, Wi-Fi network, hardware settings and mesh keys, and restarts it.

### Data

**Accounts** and **Capture Database** are in [Accounts and capture database](#accounts-and-capture-database), **Captures** in [Packet capture](#packet-capture), **Export** in [Connect to other tools](#connect-to-other-tools), and **Meshtastic radio** and **Assistant** have their own sections under it.

#### Triangulation

Settings → Data → **Triangulation** estimates where a device is from the signal at 3 or more mesh nodes that have a position. It is off by default.

1. Stand next to a node, open it in Settings → Node → Mesh → **Nodes**, and tap **Place at my position**. The phone needs a GPS fix from the last 60 seconds. Do this for at least 3 nodes.
2. Turn on **Triangulation**.
3. The map then shows a device's estimated spot with a ring for the error.

| Setting | What it does | Default | Range |
|---|---|---|---|
| **Signal at 1 m** | The signal a device gives 1 m from a node | -59 dBm | -90 to -30 dBm |
| **Path-loss exponent** | How fast the signal falls with distance | 2.7 | 1.5 to 5.0 |

### About

Settings → **About** shows the app version and holds app updates. See [App updates](#app-updates). **Source Code** copies the project link, and **Open-source licenses** lists the libraries the app uses.

## What it detects

The boards run detection programs called engines. You turn each engine on from Home, and each one looks for a different kind of device.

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

Settings → **Detection & Alerts** → **What to Watch For** lists every kind of device the app can alert on. Each row has a switch and a bell. With the switch on and the bell on, the device alerts you with a notification and a map pin. Tap the bell to only log it. With the switch off, the app doesn't look for it.

**Alert threshold** at the top sets how sure a detector hit must be before it notifies you: **All**, **High+** or **Verified**. The default is All.

| Section | Row | What it finds | Default |
|---|---|---|---|
| Surveillance | **Flock** | Flock cameras, Raven gunshot sensors, Penguin and Pigvision | On |
| | **OUI-only matches** (under Flock) | Flock hits on the maker prefix alone, marked Suspected | Off |
| | **Other cameras** | Ring, Nest, Arlo, Hikvision and other security cameras, plus Amazon Sidewalk | Off |
| | **Police & public safety** | Axon body cams and Tasers, police and fleet vehicle routers | On |
| | **Drones** | Drones and controllers, including Remote ID | On |
| | **Drone loitering** | A drone hovering near you, or its pilot moving toward you | Off |
| | **Aircraft circling you** | A plane or helicopter orbiting you. Needs an RTL-SDR on ADS-B. | Off |
| Trackers & wearables | **Trackers** | AirTags and other tags that could be following you | Off |
| | **Car following you** | Tire sensors that travel with you. Needs an RTL-SDR on Scan with TPMS on. | Off |
| | **Crossing your mesh** | A device moving from one of your nodes to another | Off |
| | **In your zone** | A drone or device inside one of your [Alert zones](#zones) | Off |
| | **Smart glasses** | Ray-Ban and Oakley Meta camera glasses | On |
| | **Wearable cameras** | GoPro, Insta360, Snap Spectacles, other camera glasses and PLAUD recorders | Off |
| | **Vehicles** | Teslas and Bluetooth OBD-II dongles | Off |
| Hacking & attacks | **Hacking tools** | Flipper Zero, Pwnagotchi and other pentest gear | Off |
| | **Wi-Fi deauth attacks** | Someone knocking devices off Wi-Fi, or flooding an access point with join requests | Off |
| | **Wi-Fi beacon floods** | One radio faking a crowd of networks | Off |
| | **Probe requests** | Phones calling out for saved network names. Noisy in busy places. | Off |
| | **Rogue access points** | Evil twins and KARMA access points. Shares the probe switch. | Off |
| | **Mesh radios** | Meshtastic and MeshCore nodes | Off |

**More device types** at the bottom adds everyday radios, all off by default: Wearables, Health, Audio, Phones / PCs, Home IoT, Thermostats, Access control, Vehicle, ISP / routers, Mesh, Beacons, Signage and Other.

### Flock confidence

Each Flock hit gets a tier that says how much evidence matched. Detections → Alerts can filter by tier.

| Tier | Matched |
|---|---|
| **Verified** | Bare-serial name + XUNTONG `0x09C8` manufacturer ID + TN serial |
| **High** | One strong signal: Raven service UUID, Flock BLE name, or a Flock wildcard probe with the Flock IE signature |
| **Suspected** | A listed OUI only, including a wildcard probe without the IE signature |

Settings → Node → **Flock Detection** adds two board options for more Flock hits.

<p align="center"><img width="300" src="docs/screenshots/tour/29-flock-detection.png" alt="Flock detection settings" /></p>
<ol>
  <li><b>Extended OUI set</b>: roughly doubles the Flock maker prefixes. Expect false positives.</li>
  <li><b>Report OUI-only WiFi hits</b>: reports a Wi-Fi device on its maker prefix alone. More hits, more false positives.</li>
</ol>

### Classification

Every device the app hears gets a class, such as tracker, camera, public safety & fleet, drone, glasses, hacking tool, router, or home & office.

- Class alerts are on by default.
- A Samsung SmartTag away from its owner keeps its path when its address changes. The **With you** filter still finds it.
- **Make a signature from this device** (tap a device in Devices) lists what the device sends: its Bluetooth services, company data, name, vendor prefix and address. Check the traits to match, pick **Any trait** or **All traits**, and the sheet counts the radios that match right now. **Save signature** adds it to My signatures.
- **Suggested signatures** (Devices → More) groups 3+ unclassified radios that share a name, service, vendor prefix or company. **Save** turns a group into your own signature, with an optional alert on new matches.
- **Signature sets** (Settings → Detection & Alerts → Your Lists) adds the Fieldwatch stock catalog, Home Assistant's Bluetooth device list, or your own set from an https link or file (Fieldwatch JSON). A set adds only what the built-in catalog lacks. **Export** in My signatures shares yours as a set. The first launch of each new app version lists every signature source, with the extended Flock OUI set off, and asks which ones you want.

### Make a tracker tag play its sound

If a tracker tag may be following you, you can make it beep so you can find it. Open the tag's details and tap **Make it play a sound**. The button is on a Detector tracker alert and on any Bluetooth device that Devices lists under **Finder tags**.

<p align="center"><img width="300" src="docs/screenshots/tour/38-tracker-sound.png" alt="Details of a tracker alert with the Make it play a sound button" /></p>
<ol>
  <li><b>Tracker</b>: a Detector tracker alert. A device in Devices shows <b>Finder tags</b> here.</li>
  <li><b>Make it play a sound</b>: the board connects to the tag and asks it to play its sound.</li>
</ol>

The board your phone is connected to does the ringing, so the tag must be in Bluetooth range of that board. The phone can't ring a tag by itself, and the button reads **Play a sound (needs a board)** until a board is connected. The board knows three ways to ask for a sound: the AirTag's own sound service, Apple's Find My accessory service, and the unwanted-tracker service from the DULT standard that other tag makers use.

When the board is done, the app shows one of these messages:

| Message | What it means |
|---|---|
| Sound command sent. Listen for the tracker. | The tag accepted the command. |
| Tracker did not accept a connection | The board could not connect to the tag within 6 seconds, for example because it is out of range. |
| Tracker has no known sound service | The tag connected but has none of the three sound services. |
| Tracker refused the sound command | The tag rejected the command. |
| Board is busy with another ring | Wait for the first ring to finish, then try again. |
| No answer from the board | The board sent no result within 20 seconds. |

The button is off while [Receive only](#receive-only) is on, because ringing a tag means connecting to it.

## Alerts and watches

### Watches

- **Seen at your stops** (Alerts → More): radios heard at 2 or more of your stops in the last 7 days.
- **Trusted networks** (**Trust this network** on an access point): warns when a lookalike appears with weaker security, another maker, or far from home.
- **Cell and GPS watch** (Android, Settings → Detection & Alerts → This Phone): warns on a drop to 2G or 3G, a new tower at a known place, or faked GPS.
- **Movement alerts** (off by default): a car following you (needs an RTL-SDR), an aircraft circling, a drone hovering near you, or a device moving between nodes.

### Watchlist

The watchlist holds devices you want the Detector engine to catch. Each rule matches one way of recognizing a device.

- **New rule** (Watchlist page): a MAC, maker prefix, name, company ID or data, service UUID, or Wi-Fi probe or beacon prefix. In name patterns, `#` is a hex digit, `?` any character and `*` any run.
- **Alert when a board hears it** (tap a Bluetooth device): adds it to every board's watchlist. **Undo** takes it back.
- **Add a preset set** (Watchlist page): ready-made rules for one kind of gear. What to Watch For turns on the built-in detection for the same gear. A preset copies its rules into your watchlist or onto mesh nodes.
- **Import and export:** CSV or JSON in Settings → Detection & Alerts → Your Lists. CSV rows are `identifier,description,kind`.
- **Remove and clear:** the bin on a rule removes it. **Clear list** removes every rule after you confirm.
- **Rule limits:** a board holds 50 MAC and prefix rules, 50 service UUIDs and 32 other rules.
- **Watched devices** alert with their own label and sound, even when muted.

The watchlist lives in Settings → Detection & Alerts → [Your Lists](#your-lists).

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

- **Alert sounds** (Notifications, or Node → Sound & Lights): the tune the board's buzzer plays for each kind of alert. Every alert starts on its default; tap one to pick another tune or Silent. Each play button tries the tune on the board.
- **Repeat for a device** (Notifications): alerts again after the device goes 60 s unheard.
- **Node down / Node back:** alerts when a mesh node goes missing for 45 s, and when it returns.
- **Silence all** (Alerts): stops every sound and notification until you turn it off. Alerts are still logged.
- **Mute alerts for this device** (the device's sheet): silences one device. It is still logged.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/20-alert-sounds.png" alt="Alert sounds: each alert with its tune and a play button" />
      <ol>
        <li><b>An alert</b>: what it plays now. Tap it to change the tune.</li>
        <li><b>Play</b>: tries that tune on the board.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/21-alert-sounds-pick.png" alt="Picking a tune for one alert" />
      <ol>
        <li><b>Default</b>: the tune the board plays if you never change it.</li>
        <li><b>Silent</b>, the built-in tunes and your own. Play any of them before you pick.</li>
      </ol></td>
  </tr>
</table>

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/22-alert-sounds-compose.png" alt="Composing a tune" />
      <ol>
        <li><b>Notes</b>: up to 8. The arrows move a note up or down a semitone. The play button plays one note, and the red button removes it.</li>
        <li><b>Length and Pause after</b>: how long each note plays, then how long the board waits.</li>
        <li><b>Add note</b>: adds a copy of the last note.</li>
        <li><b>Play on board and Save</b>: try the whole tune on the board, or keep it.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/27-sound-lights.png" alt="Sound and lights: buzzer, volume, alert sounds, status LED and NeoPixel" />
      <ol>
        <li><b>Buzzer and Buzzer Volume</b>: turn the board's buzzer on or off and set how loud it is.</li>
        <li><b>Alert sounds</b>: opens the tune list above.</li>
        <li><b>Status LED and NeoPixel Brightness</b>: the board's lights.</li>
      </ol></td>
  </tr>
</table>

<p align="center"><img width="300" src="docs/screenshots/tour/35-notifications.png" alt="Notification settings" /></p>
<ol>
  <li><b>Foxhunt Proximity</b>: alerts when a foxhunt target's signal crosses its thresholds.</li>
  <li><b>Milestone Alerts</b>: a notification every 1000 unique networks.</li>
  <li><b>Repeat for a device and Max per minute</b>: when a device alerts again, and the most alerts a minute.</li>
  <li><b>Sound</b>: plays an alert sound on the phone. Further down are vibration, alert sounds and muted types.</li>
</ol>

## Map and drones

### Map tools

- To drop a pin, hold the map. Tap the pin to rename or remove it.
- To measure a distance, tap the ruler, then tap points on the map.
- To use the map offline, tap the download button. It saves the area in view, up to 3,000 tiles.
- **Triangulation** is off by default. Place 3 or more nodes with **Place at my position**, and the map estimates where a device is, with a ring for the error.
- **Mapped ALPRs** marks a Flock hit `ON MAP` when OpenStreetMap lists a plate camera within 75 m of it.
- **WDG territory** shows the WDGWars territory of your linked account.

### Drones

- **Drones list** (Sky Spy → history): every drone in a time window. Tap one for its tag, notes, flight map, pilot, FAA record and kit.
- The **Remote ID** and **FPV** chips filter the Drones list.
- **Follow on map** keeps a Remote ID drone in the middle of the map as it moves.
- A drone's flight shows where your phone was when the drone was first heard, and how far away it was.
- You can tag a drone Friendly, Neutral, Suspicious or Hostile. The tag sets its marker color.
- The app keeps Remote ID reports for 90 days. **Export logs** saves them as CSV or KML.
- Under **Drone kit** you can link a drone's controller, goggles, pilot phone and other devices. The app suggests likely ones.

### Zones

- Inside a **Quiet** zone, the app hides detections, and during a session the boards, the phone and USB Wi-Fi adapters stop scanning.
- With **In your zone** on, the app alerts you when a drone or a caught device is inside an **Alert** zone.

## Captures and special receivers

### Packet capture

The app saves Wi-Fi, BLE or 802.15.4 traffic as PCAP files that Wireshark opens.

- Start, pause and resume by hand, or let **Auto-PCAP** record 3–120 s when an engine fires.
- **802.15.4** and **5 GHz** need a C5 board.
- Saved captures are in Settings → Data → Captures.
- **Probes** (top of the PCAP screen): the network names nearby phones ask for, by device or by network.

### 802.15.4 wardrive (C5 boards)

802.15.4 is the radio that Zigbee and Thread smart-home devices use. C5 boards can log these devices during a wardrive.

- The **802.15.4 (Zigbee, Thread)** switch under the radio picker shows on C5 boards, and on a manager while a C5 node is live in the mesh. Only the C5 nodes listen on 802.15.4.
- The board listens on channels 11–26 for about 2.4 s of every 8 s, and pauses Wi-Fi and BLE meanwhile.
- Sightings show in lime in the feed and on the map, with PAN ID, source address, beacon info, channel and LQI.
- Receive only, never transmits. Sightings go in the detections CSV, not in WiGLE exports.

### FPV receiver

On a XIAO ESP32-C5 the app finds analog 5.8 GHz FPV video transmitters. It receives only and shows no picture. Open it from the **FPV receiver** tile on Home.

<p align="center"><img width="300" src="docs/screenshots/ui/fpv-receiver.png" alt="FPV receiver locked on a transmitter on A8, 5725 MHz" /></p>
<ol>
  <li><b>Status</b>: Locked, Tuned or the running mode, the channel, its level, coherence and noise floor, and how many channels are flagged.</li>
  <li><b>Proximity</b>: the needle moves toward Close as the tuned channel rises above the floor.</li>
  <li><b>Channels</b>: brighter is stronger, a bolt marks a flagged transmitter, and tapping a cell holds that channel.</li>
</ol>

- **Channels:** bands A, B, E, F, R and L. R8, E6, E7 and E8 are out of the C5's range, and L-band is experimental.
- **Modes:** **Scan** stops on the strongest transmitter, **Sweep** keeps the grid live, and **Hop** visits flagged channels. Tap a cell or use the arrows to hold a channel.
- **Flags:** a channel is flagged when it is 12 above the noise floor (the **Flag threshold**) with a steady carrier. Levels are relative, not dBm.
- **Bleed:** a transmitter also reaches channels within 19 MHz. Only the strongest one lights up.
- **Feed:** flagged channels show in Sky Spy, the Drones list and the feed, with no position.
- **Limits:** Wi-Fi engines pause while FPV runs. FPV won't start while the mesh or ESP-NOW hub is on, and isn't on the T-Dongle-C5 or manager builds.
- **Pins:** keep GPIO 1, 0, 23, 7, 10, 5, 3 and 4 unconnected.

## Hardware

### Boards

Pick the flasher target that matches your board. Node targets scan. Manager targets connect the phone to a mesh and do no scanning.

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
- **No mesh:** the M5StickC, PLUS and PLUS2 skip mesh to fit their RAM. They connect straight to the phone or run standalone.
- **Disabled, not hidden:** a control the connected board can't use stays visible, dimmed, with the reason.

### Offline scan and the JCMK node hub

- **Offline scan** (Settings → Node → Offline Scan): the board keeps scanning without the phone, even after a reboot, and uploads hits on reconnect. A directly connected board with a GPS module fix also wardrives, one row per device every 5 min, up to 1 MB. It stops after 60 s without a fix.
- **JCMK node hub** (Settings → Node → JCMK Node Hub): the board adds Wi-Fi networks from [Piglet](https://github.com/hamspiced/piglet) ESP-NOW nodes to your wardrive. Tap **Start hub**, power on a Piglet, and tap **Pair** under **Nearby nodes**. The hub board leaves the mesh while it runs. The wardrive radio picker can leave out any paired node.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/31-offline-scan.png" alt="Offline scan settings" />
      <ol>
        <li><b>Keep scanning while disconnected</b>: experimental. Detections import when the phone reconnects.</li>
        <li><b>Tag away detections with last GPS</b>: gives detections from while you were away the phone's last known position.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/34-jcmk-hub.png" alt="JCMK node hub" />
      <ol>
        <li><b>Start hub</b>: turns the board into a hub for Piglet and JCMK nodes.</li>
        <li><b>Paired and nearby nodes</b>: nodes you paired, and nodes the hub hears.</li>
        <li><b>Passphrase and Record node traffic</b>: an optional passphrase, and a copy of node traffic in the app log.</li>
      </ol></td>
  </tr>
</table>

### USB radios on Android

OUI-APEX drives a USB Wi-Fi adapter or RTL-SDR dongle with no root, kernel driver or custom ROM.

<div align="center">
<p align="center"><img width="400" src="docs/screenshots/ui/setup.jpg" alt="Phone running OUI-APEX with an RTL-SDR and USB Wi-Fi adapter plugged in" /><br><sub>Settings → Scanning → External Adapters</sub></p>
</div>

- **Setup:** plug it in, choose OUI-APEX when Android asks, and tick "Use by default for this USB device". The app then reclaims it after a restart. It shows on Home with its own Start control.

#### Wi-Fi adapters

- **Receive only:** the adapter scans in monitor mode and never transmits.
- **Firmware:** first use needs internet to download the chipset firmware from [linux-firmware](https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/).

| Chipset | Scans |
|---|---|
| MediaTek MT7921AU | Wi-Fi (2.4 + 5 GHz) and Bluetooth LE |
| MediaTek MT7612U | Wi-Fi (2.4 + 5 GHz) |
| **Realtek RTL8812AU (Recommended)**/ RTL8814AU | Wi-Fi (2.4 + 5 GHz) |
| Atheros AR9271 | Wi-Fi (2.4 GHz) |
| Ralink RT3070 | Wi-Fi (2.4 GHz) |

On the MT7921AU (Alfa AWUS036AXM), pick BLE or WiFi+BLE on the radio control to scan Bluetooth LE.

#### RTL-SDR

Use an RTL2832U dongle with USB ID `0bda:2832` or `0bda:2838`. Open the SDR screen and pick a mode.

| Mode | Frequency | What it receives |
|---|---|---|
| **Spectrum** | You set it, 100.1 MHz by default | A live waterfall of signal strength across the band |
| **ADS-B** | 1090 MHz | Aircraft broadcasting their position and identity |
| **Scan** | 315, 433.92, or 915 MHz | The device types you pick from what the rtl_433 decoders recognize: weather stations, utility meters (including Wireless M-Bus and Itron / Silver Spring smart-meter mesh), security sensors, remotes and key fobs, home sensors and tire-pressure sensors |

<p align="center"><img width="360" src="docs/screenshots/tour/12-sdr-scan.png" alt="SDR Scan with decoded devices" /></p>
<ol>
  <li><b>Bands</b>: pick 315, 433 or 915 MHz, or several to sweep them, then tap Start.</li>
  <li><b>Types</b>: tap a chip to turn that type on or off. Each chip counts what it found.</li>
  <li><b>Decoded devices</b>: newest first. Tap one for its details and to foxhunt it.</li>
</ol>

- **Smart meters:** mesh hits show which meter talks to which and through which gateway. Readings are encrypted.
- **History:** decoded devices save under an SDR filter, and you can foxhunt them.
- **ADS-B:** each aircraft's callsign, altitude, speed and photo, with its flight path on the map. One button uploads them to WDGWars.
- **Help:** the info button at the top of the SDR screen explains the mode you are in.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/sdr/sdr-spectrum.png" alt="Live spectrum waterfall with frequency labels along the bottom axis" /></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/sdr/sdr-adsb.png" alt="ADS-B aircraft list with operator, type, position and a photo for each aircraft" /></td>
  </tr>
</table>

<p align="center"><img width="300" src="docs/screenshots/sdr/sdr-scan.png" alt="Scan decoding weather, meter, security and remote devices, each row tagged with its type" /></p>

### Optional GPS module

A serial GPS (NEO-6M / NEO-8M, 9600 baud) gives the board its own position. Its fix overrides phone GPS. After 5 s with no module data, the board uses phone GPS.

| GPS | XIAO ESP32-S3 | T-Dongle-S3 | T-Dongle-C5 | M5Stick |
|---|---|---|---|---|
| TX → | GPIO44 | GPIO44 | GPIO12 | GPIO33 |
| RX ← | GPIO43 | GPIO43 | GPIO11 | GPIO32 |

Other boards: set `-DPIN_GPS_RX=` / `-DPIN_GPS_TX=`.

<p align="center"><img width="300" src="docs/screenshots/tour/28-gps-source.png" alt="GPS source settings" /></p>
<ol>
  <li><b>Status</b>: whether the module has a fix, and where positions come from now.</li>
  <li><b>Phone (default)</b>: records the phone's location.</li>
  <li><b>On-board GPS module</b>: records from the module, and falls back to the phone when it has no fix.</li>
</ol>

### Standalone controls

Boards with a screen and buttons run without a phone. You pick and start engines from the buttons.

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

- **Filenames** use UTC time once GPS supplies it, otherwise a boot counter.
- **LED:** glows dim green while an engine runs, flashes the engine's color on a hit. The app's NeoPixel brightness slider sets the level; 0 turns it off.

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

Modes: `DETECT FLOCKB FLOCKW FOXHNT SKYSPY UNIPWN`. Wardrive and PCAP need the app on these boards (no SD card).

#### Screens on both

- **Main screen, top left:** selected mode (amber = selected, green = running).
- **Main screen, top right:** `APP` `MSH` `SD` `GPS` status.
- **Main screen, left:** unique Wi-Fi and BLE counts.
- **Main screen, right:** foxhunt target, `CAP` bytes while capturing, or speed.
- **Main screen, bottom strip:** one icon per mode, lit while running, underlined when selected, hit count below.
- **Detections screen:** the 4 latest detections, newest on top. Each row shows the engine icon, the name (12 characters, MAC address if none), dBm and signal bars. The header counts detections since boot.

Foxhunt picks, in order: the target set in the app, else the last Detector / Flock / Sky Spy / UniPwn alert seen by this board.

Detector MAC, OUI and UUID targets, their labels, and signatures set in the app stay on the board through a reboot. Name targets match in the app only.

## Mesh

A mesh lets several boards cover a wider area. One board, the manager, connects to your phone. Node boards up to about 200 m from it scan and send their hits to the manager, and the app shows them all together.

### How it works

- One manager connects to the phone; up to 6 nodes report to it over ESP-NOW on 2.4 GHz channel 1 until you move them (see **Channel** under [Fleet control](#fleet-control)).
- Nodes join on their own within about 10 s. Single hop: every node must reach the manager directly, about 200 m line of sight.
- Default is plaintext broadcast. Settings → Node → Mesh can switch to AES-256-GCM with a shared key. In encrypted mode the page shows the key's **Fingerprint**, and **Generate New Key** replaces the key on the manager.
- Boards use a random MAC each boot; the node ID stays fixed.
- A node silent for 45 s drops off and rejoins when back in range.
- The manager pushes buzzer, LED, alert, alert-sound, ignore-list, wardrive-radio and Wi-Fi-band settings to every node.
- Any mix of node boards works under one manager.

<p align="center"><img width="300" src="docs/screenshots/tour/32-mesh.png" alt="Mesh settings: mode and status" /></p>
<ol>
  <li><b>Mode</b>: off, broadcast (plaintext) or encrypted (AES-256-GCM).</li>
  <li><b>Status</b>: the mesh state, messages sent and received, failed key checks, peer slots and nodes heard.</li>
</ol>

### Manage nodes

With a manager connected, scroll down Settings → Node → Mesh. Below the status are the mesh channel, the node list and the signal between nodes.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/41-mesh-nodes.png" alt="Mesh page: channel and node list" />
      <ol>
        <li><b>Channel now</b>: the channel the mesh uses.</li>
        <li><b>Channel picker</b>: the channel to move to. See <a href="#fleet-control">Fleet control</a>.</li>
        <li><b>Move fleet</b>: moves every node to the picked channel.</li>
        <li><b>This device</b>: the manager you are connected to.</li>
        <li><b>Nodes</b>: each node with its board, LIVE or offline, its detections, rule count, uptime and chip temperature. Offline nodes are listed under <b>Offline</b>. Tap a node to open its menu.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/tour/43-node-menu.png" alt="A node's menu: rename, position, status and control buttons" />
      <ol>
        <li><b>Name</b>: type up to 32 characters. Leave it blank to go back to the node ID.</li>
        <li><b>Place at my position</b>: stand next to the node and tap it to save its position, for <a href="#triangulation">Triangulation</a>.</li>
        <li><b>Status</b>: the node's build, rules, uptime and peers from its last report.</li>
        <li><b>Identify, Locate, Stop locate, Reboot</b>: find or restart this node.</li>
        <li><b>Read status and Filters</b>: ask for a fresh report, or edit what this node watches for.</li>
        <li><b>Forget this node</b>: removes an old node from the list.</li>
        <li><b>Save</b>: keeps the new name.</li>
      </ol></td>
  </tr>
</table>

- To rename a node, tap it, type a name, and tap **Save**. The name stays on this phone. The clear button in the name field empties it.
- To find a node, tap **Identify** and it beeps and blinks for 10 seconds. **Locate** makes it beep every 2 seconds until you tap **Stop locate**, for 30 minutes at most.
- To restart a node, tap **Reboot**. The app asks first, then the node leaves the mesh for a few seconds and rejoins.
- To place a node, stand next to it and tap **Place at my position**. The phone needs a GPS fix from the last 60 seconds. **Clear position** removes a saved position.
- To remove an old node, tap **Forget this node**. You can't forget the board you are connected to.

The control buttons show only for a live node. Tapping the manager's own row opens the name and position only.

### Node watchlists

- **Presets** (Settings → Detection & Alerts → Your Lists → Watchlist → **Add a preset set**) are ten signature sets: Axon, Meta glasses, i-PRO, Verkada, Trackers, Drones, Vehicles, Wearables, Flipper and Police. Tap one for **Watch on phone** or **Install on nodes**. A node takes the rules it can hold, and the message counts the rest as skipped.
- **A node's filters** (a node in **Nodes** → **Filters**, through a manager) shows what one node watches for, and adds, removes, replaces or clears its rules. An edited node keeps its own list until the phone sends a new watchlist.
- Each node reports whether it took the watchlist, such as "On 3 of 4 nodes; NODE2 refused (list too long for it)".

<p align="center"><img width="300" src="docs/screenshots/tour/44-node-filters.png" alt="Filters on one node: read, add, replace, clear and presets" /></p>
<ol>
  <li><b>Read</b>: asks the node for its list. The rules then show under <b>On the node</b>, each with a button to remove it.</li>
  <li><b>Add a rule</b>: picks a rule, the same way as on the phone's watchlist, and sends it to this node.</li>
  <li><b>Replace</b>: asks first, then swaps the node's list for the rules on this phone's watchlist that a node can match. The line at the top counts any it skipped.</li>
  <li><b>Clear</b>: asks first, then empties the node's list. It watches for nothing until you add rules or a preset.</li>
  <li><b>Presets</b>: installs one preset on this node only. Each row says how many rules it has and how many need Wi-Fi.</li>
  <li><b>Close</b>: leaves the dialog.</li>
</ol>

A node on older firmware doesn't answer filter edits, and the dialog says so.

### Fleet control

The bottom of Settings → Node → Mesh shows how well the nodes hear each other, and acts on every node at once. These buttons need a manager board.

<p align="center"><img width="300" src="docs/screenshots/tour/42-fleet-control.png" alt="Mesh page: signal between nodes and the fleet control buttons" /></p>
<ol>
  <li><b>Signal</b>: how strongly each node hears each other node, one row per direction.</li>
  <li><b>Identify all and Read all</b>: every node beeps and blinks for 10 seconds, or every node reports its build, rules, uptime and peers.</li>
  <li><b>Update nodes</b>: sends a firmware file to the nodes you pick. See <a href="#update-nodes-over-the-mesh">Update nodes over the mesh</a>.</li>
  <li><b>Fleet metrics</b>: charts of what the mesh logged. See below.</li>
  <li><b>Reboot all nodes</b>: asks first, then every node restarts and rejoins. The manager stays up.</li>
</ol>

- **Read all** (Settings → Node → Mesh → **Fleet control**) shows each node's build, filters, uptime and peers under **Nodes**.
- **Signal** (Settings → Node → Mesh → **Signal**) shows how strongly each node hears each other node, one row per direction, updated about every 6 s.
- **Channel** (Settings → Node → Mesh → **Channel**) moves the whole mesh to channel 1 to 11. Every node confirms first, then all switch together without a reboot. If a node does not answer within 15 s, nothing moves unless you tap **Move anyway**. Update older nodes first.
- A node that hears no manager for 2 minutes scans channels 1 to 11 to find it, then retries every 15 minutes.
- **Fleet metrics** (Settings → Node → Mesh → **Fleet control**) shows each node's build, uptime, peers and temperature, then the last hour, day, week or month of logged activity in three views: **Detections**, **Wardrive** and **Drones**.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/ui/mesh-channel.png" alt="Mesh channel: the current channel and the move control" />
      <ol>
        <li><b>Channel ⓘ</b>: how a move works.</li>
        <li><b>Channel now</b>: the mesh's current channel.</li>
        <li><b>Picker</b>: the channel to move to, 1 to 11.</li>
        <li><b>Move fleet</b>: asks every node to confirm, then all switch together.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/ui/fleet-metrics.png" alt="Fleet metrics, Detections view: totals and detections over time" />
      <ol>
        <li><b>Totals</b>: detections, change against the span before, unique and new devices, active nodes and the busiest period.</li>
        <li><b>BLE / Wi-Fi</b>: unique devices on each radio.</li>
        <li><b>Over time</b>: detections per period in the chosen span.</li>
      </ol></td>
  </tr>
</table>

## Connect to other tools

Settings → Data → **Export** holds the exports and the links to other tools.

<p align="center"><img width="300" src="docs/screenshots/tour/37-export.png" alt="Export settings" /></p>
<ol>
  <li><b>Export & Database Backup</b>: WiGLE, JSON and KML exports, and a full backup and restore.</li>
  <li><b>Saved map areas</b>: offline map areas you downloaded. Each one has a delete button.</li>
  <li><b>Send to ATAK</b> and <b>Home dashboard</b>: see below.</li>
</ol>

**OUI database**, at the bottom of the page, is the list the app uses to name a device's maker from its address. **Check for Update** downloads Wireshark's newest list, at most once every 7 days.

### Meshtastic radio

Pair your own Meshtastic radio to send a message or your position by LoRa when you have no network. Settings → Data → **Meshtastic radio**.

<table>
  <tr>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/ui/meshtastic-radio-top.png" alt="Meshtastic radio: the paired radio, connect, change or forget, and the automatic alerts switch" />
      <ol>
        <li><b>This phone's radio</b>: link state and the paired radio's name.</li>
        <li><b>Connect</b>: links to the paired radio. Close the Meshtastic app first.</li>
        <li><b>Change radio / Forget this radio</b>: pick another radio or drop this one.</li>
        <li><b>Send alerts automatically</b>: off until you turn it on and confirm.</li>
      </ol></td>
    <td width="50%" valign="top"><img width="300" src="docs/screenshots/ui/meshtastic-radio.png" alt="Meshtastic radio settings: alert types, limits, today's count and destination" />
      <ol>
        <li><b>Alert types</b>: which alerts go out by LoRa when <b>Send alerts automatically</b> is on.</li>
        <li><b>Limits</b>: the shortest gap between two messages and the most messages a day.</li>
        <li><b>Sent today</b>: messages sent and alerts skipped by the limits.</li>
        <li><b>Send to</b>: the private channel, or up to 4 chosen nodes.</li>
      </ol></td>
  </tr>
</table>

- Close the Meshtastic app before you tap **Find a radio**. The radio's default PIN is 123456.
- The app reconnects to the saved radio on its own.
- The app sends only on a private channel, never on the public one.
- **Send a message** sends up to 200 characters. **Send my position** asks you first.
- **Heard on the radio** lists recent messages on the private channel.
- An automatic alert goes out as text with the device's address and never a position. By default the app waits 60 s between messages and sends at most 50 a day.

### ATAK

The app sends catches and Remote ID drones to ATAK as Cursor-on-Target markers over UDP. Turn it on in Settings → Data → Export → **Send to ATAK**.

- By default the app sends to `127.0.0.1:4242`, which is ATAK on the same phone. In ATAK, add a UDP input on that port.
- It sends Remote ID drones with their pilots, and other catches at the phone's position. It doesn't send wardrive rows.
- **SA multicast** is off by default. When on, the app also sends to `239.2.3.1:6969`, which anyone on your Wi-Fi can read.

### Home dashboard

The home dashboard is a web page you run on your own computer, from the `tools/home-dashboard/` folder. A board plugged into that computer by USB feeds it the mesh's data. The page shows the nodes, their signal to each other, a map, drones, and a searchable detection history. It can read a node's status, make a node beep and flash, and reboot a node. Filters, presets and firmware stay in the app.

<p align="center"><img width="720" src="docs/screenshots/dashboard/overview.jpg" alt="Home dashboard in demo mode: the mesh fleet, the map with nodes and a drone flight, live detections and the detection history" /></p>

- **Run it** from that folder: `python3 -m venv .venv`, then `.venv/bin/pip install -r requirements.txt`, then `.venv/bin/python ouispymesh.py`. Open <http://127.0.0.1:5077> and plug in a board. See [its README](tools/home-dashboard/README.md).
- **Try it without a board** with `.venv/bin/python ouispymesh.py --demo`. It shows a five-node sample mesh, a drone flying a loop and a day of history, in its own database.
- **Network:** it listens on `127.0.0.1` only. `--lan` lets other devices in, and then every one of them needs the access token. Only the token's hash is kept.
- Nothing starts by itself, and nothing goes online unless you turn on a map layer, a TAK server, Reticulum or an optional download.
- **TAK server** and **Reticulum** links and **MQTT** are set on the dashboard. The app turns them on and off.
- **Meshtastic:** sends alerts through a Meshtastic radio on the dashboard computer, at most one a minute per event type. Off until you turn it on.

To link the app to it, turn on Settings → Data → Export → **Home dashboard**. It is off by default.

- In **Address**, type the dashboard's address, with a port if it isn't 5077. The dashboard must be started with `--lan`.
- **Find on this network** is off by default. It finds a dashboard started with `--lan --advertise`.
- In **Access token**, paste the token the dashboard printed. The app keeps it in secure storage.
- **Link** shows the connection state, such as **Live**, **Home down** or **Refused**.
- **Connectors** turn **MQTT**, **TAK server**, **Reticulum** and **Meshtastic** on or off. You set them up on the dashboard.
- **Meshtastic settings** pick the dashboard radio's port, channel and nodes, and which events go out. **Send a test** sends one message.
- **History kept** is how many days of detections the dashboard keeps. 0 keeps everything. **Clear detection history** asks twice before it deletes.

### Assistant

A language model can read what the app has seen and, when you allow it, change things. It is off by default. Turn it on in Settings → Data → **Assistant**, pick a model provider, then tap **Open the assistant**.

<p align="center"><img width="300" src="docs/screenshots/ui/assistant-settings.png" alt="Assistant settings: model providers and the Automatic section, off by default" /></p>
<ol>
  <li><b>Model provider</b>: Ollama on your network, or Claude, OpenAI or Gemini in the cloud.</li>
  <li><b>ⓘ</b>: what the automatic features send and when.</li>
  <li><b>Automatic</b>: alert lookups and scheduled reports. Both are off until you turn them on.</li>
</ol>

- **Providers:** Ollama on your network, or Claude, OpenAI or Gemini. A cloud provider asks for your OK once. On Android, use https if **Check** fails on a LAN address.
- **API keys** stay in the phone's secure storage and go only to their provider.
- **Ask** is a chat that shows every tool the model runs. **Stop** cancels.
- **Intel** explains one device. It never sees where the device was.
- **Reports** sums up the last 6 to 48 hours.
- **Grants:** Devices, Drones, Wardrive, Mesh, Captures, Location, Control and Irreversible are each off until you allow them. With Location off, the model sees no positions.
- **Changes:** Control can name devices, switch some engines, run captures and restart the board. Irreversible can ask for a factory reset. Every board change waits for your OK.
- **Untrusted text:** device and network names reach the model as data, never as instructions.

## Updates

You flash a board over USB once. After that, the app updates it over Wi-Fi or over the mesh.

### App updates

Settings → About → **Check for update**. **Check at launch** is off by default.

- The app installs only a newer release signed with the firmware release key, and it checks the file's SHA-256.
- On Android, **Install** opens the system installer.
- On macOS, tap **Save to Downloads**, then replace the app yourself.
- On iOS, update through TestFlight.
- For maintainers: `python3 sign_ota.py release <apk> <macos zip>` writes the signed manifest, and `python3 sign_ota.py verify-release <folder>` checks it.

### Firmware updates

A board can update three ways after its first USB flash:

| Way | Where | What moves the file | Needs |
|---|---|---|---|
| **Over Wi-Fi** | Settings → Node → Firmware → **Updates** | The board downloads the newest release from GitHub itself | A Wi-Fi network saved on the board, with **WiFi STA** on |
| **From a file over Bluetooth** | **Flash local .bin** on the same page | The phone sends a `.bin` file to the connected board | The file on the phone |
| **Over the mesh** | **Update nodes** | The phone sends the file to the manager, and the manager sends it to each node | A manager board, and a node `.bin` file or link |

Every way checks the OUI-SPY signature on the image before the board installs it.

<p align="center"><img width="300" src="docs/screenshots/tour/46-firmware-updates.png" alt="Firmware page during a Wi-Fi update: update available, remote nodes and the progress bar on Download" /></p>
<ol>
  <li><b>Check for Update</b>: compares the board's version with the newest GitHub release for its board and role.</li>
  <li><b>Update available</b>: the newer version, with <b>Install via WiFi</b> for this board and <b>Update All</b> for the manager and its nodes.</li>
  <li><b>Remote nodes</b>: with a manager connected, each node with its board and version. A version in color is older than the newest release.</li>
  <li><b>Update nodes and Update N nodes over WiFi</b>: open the mesh update page, or send the Wi-Fi update to every live node.</li>
  <li><b>Flash local .bin</b>: picks a firmware file on the phone and sends it to the connected board over Bluetooth. The button names the board and role the file must match.</li>
  <li><b>Progress</b>: here the board has joined Wi-Fi and is on <b>Download</b>, with the amount downloaded so far.</li>
</ol>

#### Update over Wi-Fi

1. Save your Wi-Fi network on the board as described in [Firmware page](#firmware-page), with **WiFi STA** on.
2. Tap **Check for Update**. The line under it says **Update available** with the version, or **Already up to date**.
3. Tap **Install via WiFi**. The board's Bluetooth goes quiet while it joins Wi-Fi, downloads the image, checks it and restarts. The app reconnects on its own. Keep the board powered.

A progress bar walks through **Fetch**, **Download**, **Verify**, **Reboot** and **Online**. If it stops, the bar says why: no Wi-Fi network saved, the board couldn't join (wrong password or out of range), the download failed, the image failed its check, or the flash write failed.

With a manager connected, two more buttons update the mesh over Wi-Fi after **Check for Update**:

- **Update N nodes over WiFi** sends the manager's saved Wi-Fi network and the node download link to every live node. Each node restarts, downloads its own board's image, and rejoins after about 60 to 90 seconds.
- **Update All — manager + nodes (WiFi)** does the nodes first, then updates the manager and reconnects to it. A list shows each step.

<p align="center"><img width="400" src="docs/screenshots/tour/52-fleet-wifi.png" alt="Fleet update list: the nodes were sent the Wi-Fi update" /></p>
<ol>
  <li><b>Fleet update</b>: each step of the run. Here the nodes got the update and are restarting to download it.</li>
</ol>

If a node on old firmware doesn't report its board, pick it in **Board for nodes on older firmware**.

#### Update from a file

Tap **Flash local .bin** and pick the file. If the file name doesn't contain the board's name and role, such as `xiao_s3` and `mgr`, the app warns that a wrong image can leave the board unable to start. Tap **Flash anyway** only if you are sure. The same progress bar follows the send, the check and the restart.

#### Update nodes over the mesh

**Update nodes** updates the nodes you pick with no Wi-Fi at all. Open it from Settings → Node → Mesh → **Fleet control** or from the Firmware page.

<p align="center"><img width="300" src="docs/screenshots/tour/45-update-nodes.png" alt="Update nodes: a signed node image loaded and two nodes picked" /></p>
<ol>
  <li><b>A .bin file</b>: picks a node firmware file on the phone.</li>
  <li><b>Link</b>: or paste an http or https link to a <code>.bin</code> and tap the download button.</li>
  <li><b>Image</b>: the file's name, chip, build, size, signature and SHA-256. An unsigned file shows <b>Not usable</b>, because the nodes would refuse it.</li>
  <li><b>Nodes</b>: tick the nodes to update. The tag on the right compares each node with the file.</li>
  <li><b>Update</b>: tap once, then tap again within 5 seconds to start.</li>
</ol>

| Tag | Meaning |
|---|---|
| **Current** | The node already runs this build. You can still send it. |
| **Older** | The node runs another build. |
| **Other board** | The file is for another chip or board, a manager build, or too big. You can't tick it, and the line under it says why. |
| **Build unknown** | The node hasn't said which board or build it is. |

How a run goes:

1. **Step 1 of 2** uploads the file to the manager over Bluetooth. The manager checks it and saves it.
2. **Step 2 of 2** sends it to one node at a time. Each row shows the percentage, speed and time left. A node waiting its turn says so.
3. Each node checks the image, restarts into it and rejoins. Its row then says **DONE** with the version it runs, or **restarting into the new build** until the node reports its new version.

<p align="center"><img width="300" src="docs/screenshots/tour/51-mesh-update-running.png" alt="Update nodes during a run: one node done, one at 50 percent" /></p>
<ol>
  <li><b>Done</b>: this node took the image and runs it.</li>
  <li><b>Sending</b>: step 2 of 2 for the next node, with the percentage, speed and time left.</li>
  <li><b>STOP</b>: cancels the run.</li>
</ol>

When the run ends, the line under the button says **Firmware: all selected nodes updated**, or how many nodes need attention.

**STOP** cancels the run. You can update up to 8 nodes in one run. A XIAO ESP32-C3 or ESP32 WROOM manager restarts with Bluetooth off to send, so the app loses it for a while. Allow about 4 minutes per node. When the manager reconnects, the app asks it for the results.

A row can also end as **SENT** (the node restarted before it confirmed, so tap **Read status** on it), **FAILED** with the reason, or **STOPPED**.

## Privacy

### Receive only

Turn on **Receive only** if you don't want your boards or your phone to send anything while they scan. It is in Settings → Detection & Alerts → **Privacy**, and it is off by default.

Scanning normally sends two kinds of short radio messages. A Wi-Fi probe request asks every nearby network to answer. A Bluetooth scan request asks a device to send more about itself, such as its name. With Receive only on, nothing sends either one, and the boards stop connecting to other devices.

<p align="center"><img width="360" src="docs/screenshots/tour/19-privacy.png" alt="Privacy settings: the Receive only switch, the list of what it changes, and Mask identifiers on screen" /></p>
<ol>
  <li><b>Receive only</b>: the switch. The line under it says what boards and this phone do now.</li>
  <li><b>While off / While on</b>: the list of what changes. It updates when you flip the switch.</li>
  <li><b>Mask identifiers on screen</b>: hides most of each MAC, name and network name on screen. Exports, uploads and Copy keep the full values.</li>
</ol>

This is what each part does with the switch on and off:

| | Receive only off (default) | Receive only on |
|---|---|---|
| Boards, Wi-Fi | Send probe requests from a random address while wardriving | Send no probe requests |
| Boards, Bluetooth | Send scan requests, so more devices show a name | Send no scan requests, so some devices show no name |
| Boards, Apple devices | Connect for a moment to each nearby Apple device to read its model, such as `Watch6,1` | Don't connect. An Apple Watch can show only as an Apple device |
| Android phone | Runs its own Wi-Fi and Bluetooth scans while phone scanning is on | Starts no scans. It sees only what other apps already found |
| iPhone | Scans with Bluetooth while phone scanning is on | Stops scanning, because iOS always sends scan requests |
| [Make it play a sound](#make-a-tracker-tag-play-its-sound) | Works | Turned off, because it connects to the tag |

The app keeps the switch and writes it to each board every time the board connects. A manager passes it on to its mesh nodes. USB Wi-Fi adapters and RTL-SDR dongles only receive, whichever way the switch is set.

### Other privacy settings

- After pairing, a board hides its name and changes its Bluetooth address every 5 to 15 minutes. See [Connect your hardware](#connect-your-hardware).
- Boards pick a new random Wi-Fi and mesh MAC each time they boot.
- Mesh encryption (AES-256-GCM) is off by default. You can turn it on in [Mesh](#mesh).
- The app has no analytics or crash reporting. See [Internet services](#internet-services).

## Internet services

The app has no analytics or crash reporting. It connects to a service below only when you use its feature. Detections, sessions and captures stay on the phone until you upload or export them.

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

## Build

You only need this to build the firmware or the app yourself. The web flasher and the release downloads cover normal use.

```bash
pio run -e v3_app_controlled                 # node, XIAO ESP32-S3
pio run -e v3_app_controlled_tdongle_s3      # node, T-Dongle-S3
pio run -e v3_app_controlled_stickc_plus     # node, M5StickC PLUS (also _stickc, _stickc_plus2)
./build_c5.sh                                # node, XIAO ESP32-C5
OUISPY_C5_ENV=v3_app_controlled_tdongle_c5 ./build_c5.sh   # node, T-Dongle-C5
pio run -e v3_node_manager_s3                # manager, XIAO ESP32-S3 (also _s3_devkitc, _xiao_c3, _wroom)
OUISPY_C5_ENV=v3_node_manager_c5 ./build_c5.sh             # manager, XIAO ESP32-C5
```

C5 builds use the pioarduino platform in a separate core dir (`~/.platformio-c5`) via `build_c5.sh`.

```bash
cd companion && flutter pub get && flutter build apk --release   # or ipa / macos
```

Over-the-air updates must be signed with the release key. A board flashed over USB takes any image.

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

## Disclaimer

OUI-APEX is for security research, privacy auditing and education only. By using it, you agree to the following.

- **Your risk:** you use it at your own risk, and you alone are responsible for how you use it.
- **No warranty:** the firmware, the app and the flasher are provided "as is", without warranty of any kind. See [LICENSE](LICENSE).
- **No liability:** the authors and contributors are not liable for any damage or loss from their use, including a board that no longer boots after a flash.
- **Follow the law:** laws on radio monitoring, recording and tracking differ by country and state. Check yours before you scan. Don't use it to track people without their consent, or to get into networks or devices you don't own.
