# OUI-APEX v0.7.1

## What's new

This is a small update. Here's what’s new:

- A board plugged into your phone over USB stays connected now. See [USB boards](#usb-boards).
- Nodes with a GPS module show up on the map at their GPS position. See [Node GPS on the map](#node-gps-on-the-map).
- START scans even when location is off. See [Scanning without location](#scanning-without-location).
- Flock OUI-only matches are on by default, and it's one setting now. See [Flock](#flock).

> [!IMPORTANT]
> App and FW need to be updated to v0.7.1:
> - The ESP32-S3 USB fix and node GPS need the new firmware.
> - The app's USB fix works with any firmware. Update from SETTINGS → Node → **Firmware**, or with the [web flasher](https://lukeswitz.github.io/oui-spy-unified-blue/).

### USB boards

When a board missed a reply over USB, the app used to stop talking to it. The board dropped the link a few seconds later, and the connection never came back. Now the app keeps the link alive while it waits, and one missed reply only fails that one command. If the link drops while the app is still setting it up, the app reconnects on its own.

On ESP32-S3 boards, the missed replies came from the board losing some of its USB serial output. This affects the XIAO ESP32-S3 and the S3 DevKitC, as node or manager. The new S3 firmware fixes it, and you need to flash it to get the fix.

This fix doesn't change the C3, C5 or WROOM firmware. The USB testing so far used a Pixel phone, not a Samsung.

### Node GPS Mapping

A node with a GPS module and a fix now shares its position with the manager, and the manager passes it to the app. The map draws GPS nodes with their own markers, and a node you placed by hand keeps its marker too. Triangulation uses a node's GPS position only if you haven't placed it by hand.

The node menu shows a GPS line with the position and altitude, or "No GPS fix in the last 60s". The node doesn't resend a fix that stops updating. Both the node and the manager need the new firmware.

### Scanning without location

If location permission or location services are off, START now scans anyway instead of stopping. The app tells you "Scanning still runs. Nothing shows on the map."

### Flock

**OUI-only matches** is on by default, the same as upstream flock-you. The switch under SETTINGS → Detection & Alerts → **What to Watch For** and **Report OUI-only WiFi hits** under SETTINGS → Node → **Flock Detection** are the same setting now. The app sends it to the board when you connect and whenever you change it.

## Fixes

- Alert notifications no longer repeat words from the title in the line under it.
- On iPhone, the Live Activity now shows the alert icons under the count on the lock screen.
- The WDGWars card shows your total uploads across all your API keys and when you last uploaded, instead of the local Flock camera count.
- A WDGWars upload keeps waiting while the server is still processing it, for up to 10 minutes, instead of giving up after 30 seconds. The result message names the session by its start time.
- On **Detections** → **History**, map pins use the same icons as the main map, and drones show as drone pins. Each pin has a bigger tap area.
- The web flasher now loads esptool-js 0.7.1.
