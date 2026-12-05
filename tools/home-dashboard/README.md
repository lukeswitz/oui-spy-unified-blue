# OUI-APEX Home Dashboard

The home dashboard is a web page that runs on your computer and shows an OUI-APEX mesh live. It reads one board over USB, lists every node in the mesh, puts the nodes on a map, and keeps a searchable history of every detection. Nothing leaves your computer unless you switch on a link to a TAK server, Reticulum or a Meshtastic radio, or an online map layer.

It is based on the OUI-SPY Mesh dashboard in [colonelpanichacks/ouispy-detector](https://github.com/colonelpanichacks/ouispy-detector) (`home-dashboard/`), written by Colonel Panic and released under the MIT license. The web page, the history database, the map, the drone tracker and the position model come from that project. The board link, the node commands, the access control and the TAK, Reticulum and Meshtastic links are new. The upstream license is in [LICENSE](LICENSE) and the notice is in [companion/NOTICE](../../companion/NOTICE).

## Run it

You need Python 3.9 or newer and a terminal. Run these from this folder.

```bash
cd tools/home-dashboard
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/python ouispymesh.py
```

On Windows, use `py -m venv .venv`, then `.venv\Scripts\pip install -r requirements.txt` and `.venv\Scripts\python ouispymesh.py`.

Open <http://127.0.0.1:5077>. Plug in a board that runs OUI-APEX firmware. The dashboard finds it by its USB vendor ID (`0x303A`, Espressif) and asks it to identify itself. A board from another project is released after 3 seconds and skipped for a minute.

Opening the port never resets the board. The dashboard does not set the DTR and RTS lines one at a time, which would pulse the reset pin on a native USB ESP32.

| Option | What it does |
|---|---|
| *(none)* | Reads a board on USB. Listens on this computer only. |
| `--demo` | Shows a simulated five-node mesh with a day of history and a Remote ID drone flying a loop. Uses its own database and needs no hardware. |
| `--demo-center LAT,LON` | Sets where the demo mesh sits on the map. |
| `--demo-showcase` | Uses sample data that is safe to screenshot. |
| `--serial PORT` | Reads one port, such as `/dev/cu.usbmodem1101` or `COM5`. `--serial off` turns USB off. `--serial tcp:192.0.2.5` reads the board's USB network port (default port 4700). |
| `--mqtt HOST[:PORT]` | Subscribes to detections that nodes publish over MQTT. The password comes from `OUISPY_MQTT_PASSWORD`. |
| `--lan` | Lets other devices open the dashboard. Every device except this computer must give the access token. |
| `--new-token` | Makes a new access token, prints it once, and exits. |
| `--advertise` | With `--lan`, announces the dashboard on your network as `_ouispy._tcp` so the OUI-APEX app can find it. |
| `--prewarm-tiles` | Downloads satellite map tiles around your nodes in the background. Off by default. |
| `--download-lookups` | Downloads the public IEEE vendor list and Bluetooth SIG name lists once. Off by default. |
| `--port`, `--host`, `--db` | Set the port (default 5077), the bind address (default `127.0.0.1`) and the database file. |

On Linux, add yourself to the serial group once with `sudo usermod -aG dialout $USER` (`uucp` on Arch), then log out and back in.

## Who can open it

The dashboard can reboot nodes, so it is private by default.

- It listens on `127.0.0.1`. Only this computer reaches it.
- `--lan` is the only way to listen on other interfaces. Once you use it, every device except this computer needs the access token.
- The first `--lan` run makes the token and prints it once. Only its SHA-256 is saved, in `~/.config/ouispy/dashboard_token.sha256` with mode `0600`. If you lose the token, run `--new-token`.
- Open `http://HOST:5077/?token=TOKEN` once. The browser keeps the token in a cookie and removes it from the address.
- A request counts as coming from this computer only when it arrives from a loopback address and its `Host` header is `localhost`, `127.0.0.1` or `[::1]` with the dashboard's port. A web page that points its own name at `127.0.0.1` fails that test, so it needs the token like any other device.
- When the dashboard listens on this computer only, it refuses any other `Host` header. It also refuses a change that comes from another web site.
- The link is plain HTTP. Use `--lan` on a network you trust, or put an HTTPS proxy or a VPN in front of it.
- Nothing starts by itself. There is no launch agent, service or scheduled task. If you want one, write it yourself and stop it before you flash a board.
- Passwords are never stored in the database. See [MQTT](#mqtt).
- Other web sites can't load the dashboard inside a frame, and the page runs only its own scripts.
- Leaflet and the Socket.IO client are included, so the page loads no third-party scripts. Map tiles are the one thing that goes online, and only when you look at an online layer.

## How it reads the board

The board sends its data over a framed link: the same Bluetooth characteristics the app uses, carried over USB serial or the USB network port (`src/usb_link.cpp`). Each frame starts with `A5 5A`, then a type, an id, a length, the payload and a CRC-16. The dashboard sends a hello, reads the device information, and subscribes to two characteristics:

| Characteristic | What the dashboard does with it |
|---|---|
| Detection events | Decodes each detection, adds it to the history, and sends Remote ID drones to the drone tracker. |
| Mesh status | Builds the node list, the signal between nodes, each node's firmware, board, uptime and filter counts. |

It pings the board every second, because the board drops the link after 4 seconds of silence. It asks every node for its status when it connects and then every 120 seconds (**Settings** → **Alerts & Map** → **Read node settings every**).

If the board you plugged in is a manager, it is the home node. If it is a plain node, the dashboard shows the mesh from that node's side.

## What you can do

<p align="center"><img width="720" src="../../docs/screenshots/dashboard/overview.jpg" alt="The dashboard in demo mode: fleet, map, live detections and history" /></p>

- **Fleet.** Every node with its role, online or offline state, last seen time, signal to the home node, firmware, board and uptime. The home node panel shows its peers, uptime, packets sent and received, and free memory.
- **Map.** Drag a node to place it, or use **Place on map**. Lines join nodes and show the signal in dBm. A red badge counts each node's detections in the last 15 minutes.
- **Detections and devices.** Live feed, a 24 hour chart, a device list with first and last seen, best signal and which nodes heard it, names and notes for devices and nodes, and CSV and JSON export.
- **Drones.** Remote ID drones with their flight track, pilot position and an optional FAA registry lookup (you press the button).<br><img width="600" src="../../docs/screenshots/dashboard/drones.jpg" alt="Drones tab with a live drone card, its height, speed, heading and pilot distance" />
- **Zones.** Press **Zones** on the map, then draw a **Circle** or a **Shape**. An **Alert me** zone alerts when a drone or its pilot is inside, by the position the drone sends. A **Hide it** zone mutes the nodes placed inside it. Click a zone to rename it, turn it off or pick what it alerts on.
- **Metrics.** Detections over time, vendors, nodes and signal strength.<br><img width="600" src="../../docs/screenshots/dashboard/metrics.jpg" alt="Metrics tab: detections, unique and new devices, active nodes and charts" />
- **Console.** A log of what the board and the dashboard did. The board has no text console, so there is no command box.
- **Node commands.** In the node drawer or on the **Fleet Control** tab: **Read status**, **Identify** and **Reboot**, to one node or to all. A status read finishes when the node answers. **Identify** and **Reboot** finish when the board accepts the command, because the node does not confirm them. Each job says which one it was.<br><img width="600" src="../../docs/screenshots/dashboard/fleetctl.jpg" alt="Fleet Control tab: read all, identify all, reboot all remotes, and each node's firmware, filters and uptime" />
- **Settings.** Serial port, MQTT, TAK server, Reticulum, Meshtastic, map layer, notifications, and how many days to keep history (0 keeps everything, and old rows are pruned hourly).<br><img width="600" src="../../docs/screenshots/dashboard/settings.jpg" alt="Settings tab: USB serial, MQTT, TAK server, Reticulum and Meshtastic" />

Filters, presets, buzzer and LED, radio channel, firmware updates and the fleet key are not available here. The firmware has no remote control for them from a computer, so you set them in the OUI-APEX app. Their controls are hidden. A request for one of them is refused with that message.

## Links to other systems

The dashboard owns these links. The OUI-APEX app shows them and switches them on and off (**Settings** → **Data** → **Home dashboard**). Each one is off until you enable it.

### MQTT

MQTT carries detections from nodes that are on Wi-Fi into the dashboard. You set the broker, port, user, topic filter (default `+/detection`) and TLS in **Settings** → **MQTT**.

The dashboard does not store the password and never reads one from a path. Set `OUISPY_MQTT_PASSWORD` in the environment before you start the dashboard. A settings request that contains a `password` or `password_file` field is refused.

### TAK server

The dashboard sends Cursor-on-Target events to a TAK server every 10 seconds: each node that has a map position and is online, each live Remote ID drone, and each drone's pilot. The events expire after 60 seconds.

| Setting | Meaning | Default |
|---|---|---|
| `host`, `port` | The TAK server's address. | none, 8087 |
| `proto` | `tcp`, `udp` or `tls`. | `tcp` |
| `callsign` | Prefix for node names. | `OUISPY` |
| `ca_file`, `cert_file`, `key_file` | Names of PEM files for `tls`. Put the files in `~/.config/ouispy/tak/`. A name that points outside that folder is refused. The key file must not need a passphrase. | none |

You set them in **Settings** → **TAK server**. `GET /api/tak` returns `enabled`, `state` (`off`, `connecting`, `connected` or `error`), `host`, `proto`, `port`, `callsign`, `sent`, `last` and `error`.

### Reticulum

The dashboard sends alerts as LXMF messages over Reticulum. It needs two packages that are not in `requirements.txt`: `pip install rns lxmf`. If they are missing, the link reports that.

Its identity is kept in `~/.config/ouispy/reticulum_identity` with mode `0600`. The dashboard's own address is shown under **Settings** → **Reticulum** and in the app. You list the addresses that should receive alerts (32 hex digits each), and choose which alerts to send: new devices, drones, lost nodes, and zones. Alerts of one kind are at least 10 seconds apart.

`GET /api/rns` returns `enabled`, `state`, `address`, `sent`, `failed`, `queued` and `error`.

### Meshtastic

The dashboard sends alerts as text messages through a Meshtastic radio that is plugged into this computer by USB or reachable on the network, and lists the text messages that radio hears. It needs nothing beyond `requirements.txt` (`pyserial` opens the serial port). It does not use the `meshtastic` Python package: it speaks the radio's client stream itself (`mt_codec.py`), written from the public field numbers in `mesh.proto`, `channel.proto` and `portnums.proto`.

Set it up in **Settings** → **Meshtastic**, or in the app under **Meshtastic settings**, then save and press **Send a test**.

| Setting | Meaning | Default |
|---|---|---|
| Radio port | A serial port such as `/dev/ttyUSB0`, `/dev/cu.usbmodem1101` or `COM5`, or `tcp:HOST[:PORT]` for a radio on the network (port 4403). It cannot be the port the board uses. | none |
| Channel | The channel to send on, picked from the channels the radio reports. | 1 |
| Also send to | Up to four node ids like `!0a1b2c3d`. Each message also goes to each of them as a direct message. | none |
| Events | Which alerts to send: **New devices** (a batch a minute), **Drones** (when one is first heard), **Lost nodes** (a lost node seen again), **Nodes** (joining and dropping) and **Zones** (a drone or pilot inside an alert zone). | all off |

The link is off until you enable it, and every event is off until you tick it.

Meshtastic airtime is shared by every radio in range, so the dashboard spaces its messages out:

- Each event type sends at most one message a minute. Events that arrive in between are batched into it, and the same item twice reads `item x2`.
- There are at least 20 seconds between any two packets, and a direct message to a recipient is a packet of its own.
- A message is at most 200 bytes. What does not fit ends as `(+N more)`. An event waits at most 10 minutes, and each type keeps at most 50.
- Messages carry a short description, not MAC addresses.

The dashboard never sends on a channel that has no key of its own (the public default channel that any radio in range can read). It tells you instead.

The inbox keeps the last 50 text messages the radio heard, in memory only: nothing is written to disk, and a restart empties it. A message from the mesh is shown as text and never run.

The port and the channel can be set only through the settings API, which asks other devices for the access token like everything else, and a serial name must be `/dev/tty*`, `/dev/cu.*` or `COMn`. Nothing else is opened. While the link is up it sends a keep-alive every 60 seconds.

`GET /api/meshtastic` returns `config`, `enabled`, `state` (`off`, `connecting`, `connected`, `retrying` or `error`), `error`, `radio`, `radio_name`, `channel_name`, `channels`, `sent`, `failed`, `queued`, `heard`, `last` and `inbox`. `POST /api/meshtastic/test` queues the test message with the saved settings, or says why it cannot.

## History

Detections and sightings are stored in `ouispy.db` next to the program, or in `ouispy-demo.db` for `--demo`. Set **Keep history for** to a number of days to prune older rows, or to 0 to keep everything. **Clear detection history** deletes every detection and keeps devices, names, groups and drones.

## Tests

```bash
python3 -m unittest discover -s tests
```

The tests need only the Python standard library, plus Flask for the web routes (those tests are skipped without it). They cover the link framing, the detection and mesh status decoders, the live feed against a fake board, node commands, the access token, the TAK link against a local server, the Reticulum link against a stand-in library and the Meshtastic link against a stand-in radio: the handshake, the channel list, the text packet bytes, batching and the rate limit, and the settings routes refusing a request without the token. The Meshtastic link has not been run against a real radio.

## Disclaimer

For research purposes only. Use it at your own risk and follow your local laws. The software is provided as is, with no warranty.
