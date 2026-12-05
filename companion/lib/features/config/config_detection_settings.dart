// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

part of 'device_config.dart';

class _WatchItem {
  const _WatchItem(this.label, this.desc, this.icon,
      {this.bits = 0, this.classes = const {}, this.flock = false, this.drone = false, this.methods, this.watch});
  final String label;
  final String desc;
  final IconData icon;
  final int bits;
  final Set<SignatureClass> classes;
  final bool flock;
  final bool drone;
  final List<String>? methods;
  final String? watch;
}

const _watchGroups = <(String, List<_WatchItem>)>[
  ('SURVEILLANCE', [
    _WatchItem('Flock', 'Flock cameras, Raven gunshot sensors, Penguin and Pigvision', Icons.camera_outdoor,
        flock: true),
    _WatchItem('Other cameras', 'Ring, Nest, Arlo, Hikvision and other security cameras, plus Amazon Sidewalk', Icons.videocam,
        bits: sigCamera, classes: {SignatureClass.surveillance, SignatureClass.camera}),
    _WatchItem('Police & public safety', 'Axon body cams and Tasers, police and fleet vehicle routers', Icons.local_police,
        bits: sigAxon, classes: {SignatureClass.lawEnforcement}),
    _WatchItem('Drones', 'Drones and drone controllers, including Remote ID', Icons.flight,
        bits: sigDrone, classes: {SignatureClass.drone}, drone: true),
    _WatchItem('Drone loitering', 'A drone hovering near you, or its pilot moving toward you', Icons.flight_land,
        watch: 'drone_loiter'),
    _WatchItem('Aircraft circling you', 'A plane or helicopter orbiting you. Needs an RTL-SDR on ADS-B',
        Icons.connecting_airports, watch: 'aircraft_circle'),
  ]),
  ('TRACKERS & WEARABLES', [
    _WatchItem('Trackers', 'AirTags and other tags that could be following you', Icons.track_changes,
        bits: sigTracker, classes: {SignatureClass.finder}),
    _WatchItem('Car following you', 'Tire sensors that travel with you. Needs an RTL-SDR on SCAN with TPMS on', Icons.directions_car,
        watch: 'car_follow'),
    _WatchItem('Crossing your mesh', 'A device moving from one of your nodes to another', Icons.route,
        watch: 'mesh_crossing'),
    _WatchItem('Drone or aircraft in your zone',
        'A drone, its pilot, or an aircraft whose own GPS puts it inside one of your alert zones. Aircraft need an RTL-SDR on ADS-B. Draw zones and pick what each one alerts on with the fence button on the map',
        Icons.flight, watch: 'zone_entry'),
    _WatchItem('Smart glasses', 'Ray-Ban and Oakley Meta camera glasses', Icons.visibility,
        bits: sigGlasses, classes: {SignatureClass.glasses}),
    _WatchItem('Wearable cameras', 'GoPro, Insta360, Snap Spectacles, other camera glasses and PLAUD voice recorders',
        Icons.camera_alt, bits: sigWearable),
    _WatchItem('Vehicles', 'Teslas and Bluetooth OBD-II dongles', Icons.directions_car_filled, bits: sigVehicle),
  ]),
  ('HACKING & ATTACKS', [
    _WatchItem('Hacking tools', 'Flipper Zero, Pwnagotchi and other pentest gear', Icons.bug_report,
        bits: sigFlipper | sigPwnagotchi, classes: {SignatureClass.hacking}),
    _WatchItem('Wi-Fi deauth attacks', 'Someone knocking devices off Wi-Fi or flooding an access point with join requests', Icons.wifi_off, bits: sigDeauth),
    _WatchItem('Wi-Fi beacon floods', 'One radio faking a crowd of Wi-Fi networks', Icons.wifi_channel, bits: sigBeaconFlood),
    _WatchItem('Probe requests', 'Phones calling out for saved Wi-Fi names. Noisy in busy areas', Icons.wifi_find,
        bits: sigProbe, methods: ['probe_ssid']),
    _WatchItem('Rogue access points', 'Evil twins (a copied router address beaconing on two clocks, or an open copy of a locked network) and KARMA APs (one radio answering as many networks). Shares the probe switch', Icons.wifi_tethering_error,
        bits: sigProbe, methods: ['evil_twin', 'karma']),
    _WatchItem('Mesh radios', 'Meshtastic and MeshCore nodes', Icons.hub, bits: sigMesh),
  ]),
];

const _moreGroups = <(String, List<SignatureClass>)>[
  ('PERSONAL', [
    SignatureClass.wearable,
    SignatureClass.health,
    SignatureClass.audio,
    SignatureClass.phone,
  ]),
  ('HOME', [
    SignatureClass.home,
    SignatureClass.thermostat,
    SignatureClass.lock,
  ]),
  ('VEHICLES & INFRASTRUCTURE', [
    SignatureClass.vehicle,
    SignatureClass.isp,
    SignatureClass.mesh,
    SignatureClass.beacon,
    SignatureClass.signage,
    SignatureClass.other,
  ]),
];

IconData _classIcon(SignatureClass c) => classIcon(c);

void _pushPage(BuildContext context, String title, Widget body) {
  Navigator.of(context).push(MaterialPageRoute(
    builder: (ctx) => Scaffold(
      backgroundColor: AppTheme.of(ctx).background,
      appBar: AppBar(title: Text(title)),
      body: SafeArea(child: SizedBox(width: double.infinity, child: body)),
    ),
  ));
}

enum _DetPart { watch, lists, phone, privacy }

enum _ScanPart { relog, channels, adapters }

enum _HwPart { sound, gps, flock, offline }

class _DetectionSettingsTab extends ConsumerStatefulWidget {
  const _DetectionSettingsTab({required this.part});
  final _DetPart part;

  @override
  ConsumerState<_DetectionSettingsTab> createState() => _DetectionSettingsTabState();
}

class _DetectionSettingsTabState extends ConsumerState<_DetectionSettingsTab> {
  Future<void> _setPhoneScan(bool on) async {
    ref.read(phoneBleSourceProvider).setActive(on);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final watchlist = ref.watch(watchlistProvider);
    final sigMask = ref.watch(detectorSigMaskProvider);
    final notif = ref.watch(notificationServiceProvider);
    final ignore = ref.watch(ignoreListProvider);
    final phoneScan = ref.watch(phoneBleSourceProvider).active;
    final targets = watchlist.entries.length;
    final ignoring = ignore.entries.where((e) => e.enabled).length;
    final trustedCount = ref.watch(trustedNetworksProvider).networks.length;
    final userSigCount = ref.watch(userSignaturesProvider).items.length;
    final setsOn = ref.watch(signatureSetsProvider).enabledCount;
    final watch = ref.watch(phoneWatchProvider);
    final moreClasses = [for (final (_, cs) in _moreGroups) ...cs];
    final moreOn = moreClasses.where(notif.classAlerts.contains).length;

    final watchAlerts = ref.watch(watchAlertsProvider);

    bool isOn(_WatchItem w) =>
        (w.watch != null && watchAlerts.isOn(w.watch!)) ||
        (sigMask & w.bits) != 0 ||
        w.classes.any(notif.classAlerts.contains) ||
        (w.flock && notif.flockEnabled) ||
        (w.drone && notif.droneEnabled);

    void setOn(_WatchItem w, bool v) {
      if (w.watch != null) watchAlerts.set(w.watch!, v);
      final sig = ref.read(detectorSigMaskProvider.notifier);
      for (final b in [
        sigTracker, sigFlipper, sigDeauth, sigProbe, sigPwnagotchi, sigGlasses, sigAxon, sigCamera, sigMesh,
        sigBeaconFlood, sigWearable, sigVehicle, sigDrone,
      ]) {
        if (w.bits & b != 0) sig.setBit(b, v);
      }
      for (final c in w.classes) {
        notif.setClassAlert(c, v);
      }
      if (w.flock) notif.setFlockEnabled(v);
      if (w.drone) notif.setDroneEnabled(v);
    }

    List<String> muteKeys(_WatchItem w) => [
          for (final c in w.classes) c.name,
          if (w.flock) 'flock',
          if (w.drone) 'drone',
          if (w.bits & sigBeaconFlood != 0) 'beacon_flood',
          if (w.methods case final ms?)
            for (final m in ms) 'det:$m'
          else
            for (final e in detectorMethodsByBit.entries)
              if (w.bits & e.key != 0)
                for (final m in e.value) 'det:$m',
        ];

    final part = widget.part;
    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      children: [
        if (part == _DetPart.watch) ...[
        Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(left: 2),
                child: Text('Choose what OUI-APEX watches for.',
                    style: TextStyle(color: t.textDim, fontSize: 12, height: 1.3)),
              ),
            ),
            IconButton(
              icon: Icon(Icons.info_outline, size: 18, color: t.textSecondary),
              visualDensity: VisualDensity.compact,
              tooltip: 'About detection & alerts',
              onPressed: () => showInfoSheet(context, t, 'Detection & Alerts', const [
                'A switch turns a type on. A find gives a notification and a pin on the map.',
                'Tap the bell on a row to log that type without notifying.',
              ]),
            ),
          ],
        ),
        _InfoHeader(
          label: 'Alert threshold',
          lines: const [
            'Board detector hits report how strong the evidence is: trackers, cameras, police gear, smart glasses, mesh radios and others. Flock hits are not affected.',
            'Suspected: one weak signal, such as a vendor OUI or a tracker seen for seconds.',
            'High: one specific signal. Verified: two independent signals.',
            'Hits below the threshold are still logged. Suspected hits arrive silently.',
          ],
        ),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<int>(
            segments: const [
              ButtonSegment(value: 0, label: Text('All')),
              ButtonSegment(value: NotificationService.confHigh, label: Text('High+')),
              ButtonSegment(value: NotificationService.confVerified, label: Text('Verified')),
            ],
            selected: {notif.minDetectorConfidence <= NotificationService.confSuspected ? 0 : notif.minDetectorConfidence},
            showSelectedIcon: false,
            onSelectionChanged: (s) => notif.setMinDetectorConfidence(s.first),
          ),
        ),
        const SizedBox(height: 12),
        for (final (title, items) in _watchGroups) ...[
          ConfigSectionHeader(label: title, topPadding: 6),
          for (final w in items) ...[
            ConfigToggleRow(
              icon: w.icon,
              label: w.label,
              subtitle: w.desc,
              color: AppTheme.detector,
              value: isOn(w),
              onChanged: (v) => setOn(w, v),
              notify: w.watch != null || !notif.isMuted(muteKeys(w)),
              onNotify: w.watch != null ? null : (v) => notif.setMuted(muteKeys(w), !v),
            ),
            if (w.flock && isOn(w))
              _SubItem(
                child: ConfigToggleRow(
                  icon: Icons.fingerprint,
                  label: 'OUI-only matches',
                  subtitle: 'Flag as Suspected. More false positives.',
                  color: AppTheme.error,
                  value: notif.flockOuiOnly,
                  onChanged: notif.setFlockOuiOnly,
                ),
              ),
          ],
          const SizedBox(height: 12),
        ],
        ConfigActionRow(
          icon: Icons.tune,
          label: 'More device types',
          subtitle: moreOn == 0 ? 'Phones, home gear, vehicles, routers and more' : '$moreOn on',
          color: AppTheme.detector,
          onTap: () => _pushPage(context, 'More Device Types', const _MoreTypesPage()),
        ),
        ],
        if (part == _DetPart.privacy) ...[
        _InfoHeader(
          label: 'Radio privacy',
          lines: const [
            'A Wi-Fi probe request is a short message that asks every nearby network to answer.',
            'A Bluetooth scan request asks a device to send more about itself, such as its name.',
            'The app keeps this switch and writes it to your board each time the board connects. A manager passes it to its mesh nodes, so every board uses the app setting.',
            'USB Wi-Fi adapters and SDR dongles only receive, with the switch on or off.',
          ],
        ),
        ConfigToggleRow(
          icon: Icons.hearing,
          label: 'Receive only',
          subtitle: (ref.watch(rxOnlyProvider) ?? false)
              ? 'On: boards, mesh nodes and this phone only listen'
              : 'Off: boards and this phone send probe and scan requests',
          color: AppTheme.detector,
          value: ref.watch(rxOnlyProvider) ?? false,
          onChanged: (v) => ref.read(rxOnlyProvider.notifier).set(v),
        ),
        _RxOnlyEffects(on: ref.watch(rxOnlyProvider) ?? false),
        const SizedBox(height: 20),
        _InfoHeader(
          label: 'Privacy screen',
          lines: const [
            'Shows only the first two MAC bytes and the first three characters of names and SSIDs in detection lists, detail sheets, map lists and Devices.',
            'Display only. The database, exports and uploads keep full values, and Copy copies the real value.',
          ],
        ),
        ConfigToggleRow(
          icon: Icons.visibility_off,
          label: 'Mask identifiers on screen',
          subtitle: 'Hides most of each MAC, name and SSID',
          color: AppTheme.detector,
          value: ref.watch(privacyScreenProvider),
          onChanged: (v) => ref.read(privacyScreenProvider.notifier).set(v),
        ),
        ],
        if (part == _DetPart.lists) ...[
        ConfigActionRow(
          icon: Icons.list_alt,
          label: 'Watchlist',
          subtitle: targets == 0
              ? 'Specific devices to alert on · add or import'
              : '$targets device${targets == 1 ? '' : 's'} · add or import',
          color: AppTheme.detector,
          onTap: () => _pushPage(context, 'Watchlist', const SingleChildScrollView(child: WatchlistPanel())),
        ),
        ConfigActionRow(
          icon: Icons.fingerprint,
          label: 'My signatures',
          subtitle: userSigCount == 0
              ? 'Made from devices in DEVICES'
              : '$userSigCount saved · made from devices in DEVICES',
          color: AppTheme.detector,
          onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const UserSignaturesScreen())),
        ),
        ConfigActionRow(
          icon: Icons.library_books_outlined,
          label: 'Signature sets',
          subtitle: setsOn == 0
              ? 'Built-in catalog · add online or your own sets'
              : '$setsOn extra set${setsOn == 1 ? '' : 's'} on',
          color: AppTheme.detector,
          onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SignatureSetsScreen())),
        ),
        ConfigActionRow(
          icon: Icons.wifi_lock,
          label: 'Trusted networks',
          subtitle: trustedCount == 0
              ? 'Your Wi-Fi names · warns on lookalikes'
              : '$trustedCount network${trustedCount == 1 ? '' : 's'} · warns on lookalikes',
          color: AppTheme.detector,
          onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const TrustedNetworksScreen())),
        ),
        ConfigActionRow(
          icon: Icons.shield_outlined,
          label: 'Ignore list',
          subtitle: ignoring == 0
              ? 'Devices to never log or alert on'
              : '$ignoring ignored · never logged or alerted',
          color: AppTheme.accent,
          onTap: () => _pushPage(context, 'Ignore List', const SingleChildScrollView(child: _IgnoreListTab())),
        ),
        ConfigActionRow(
          icon: Icons.manage_search,
          label: 'Search all captures',
          subtitle: 'Counts, GPS coverage and a search over every stored session and import, on this phone only',
          color: AppTheme.detector,
          onTap: () => context.push('/analysis'),
        ),
        ],
        if (part == _DetPart.phone) ...[
        ConfigToggleRow(
          icon: Icons.bluetooth_searching,
          label: 'Also scan with this phone',
          subtitle: "Uses this phone's Bluetooth to find nearby devices too, in addition to your OUI-SPY board",
          color: AppTheme.detector,
          value: phoneScan,
          onChanged: _setPhoneScan,
        ),
        if (phoneScan && ref.watch(phoneBleSourceProvider).blockedByRxOnly)
          _SubItem(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('Paused by Receive only. iOS sends scan requests whenever an app scans.',
                  style: TextStyle(color: t.textDim, fontSize: 13)),
            ),
          ),
        if (PhoneWatch.supported) ...[
          ConfigToggleRow(
            icon: Icons.cell_tower,
            label: 'Cell network watch',
            subtitle: 'Warns on a drop to 2G or 3G, or a new tower at a known place',
            color: AppTheme.detector,
            value: watch.cellOn,
            onChanged: watch.setCell,
          ),
          ConfigToggleRow(
            icon: Icons.gps_off,
            label: 'GPS spoofing & jamming',
            subtitle: 'Warns when GPS looks faked or jammed',
            color: AppTheme.detector,
            value: watch.gpsOn,
            onChanged: watch.setGps,
          ),
        ],
        ],
        const SizedBox(height: 20),
      ],
    );
  }
}

class _RxOnlyEffects extends StatelessWidget {
  const _RxOnlyEffects({required this.on});
  final bool on;

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final lines = <(IconData, String)>[
      (Icons.wifi, on
          ? 'Boards send no Wi-Fi probe requests. A probe request asks every nearby network to answer.'
          : 'While wardriving, boards send Wi-Fi probe requests from a random address. A probe request asks every nearby network to answer.'),
      (Icons.bluetooth, on
          ? 'Boards send no Bluetooth scan requests, so some devices show no name.'
          : 'Boards send Bluetooth scan requests. A scan request asks a device for more about itself, such as its name.'),
      (Icons.watch, on
          ? 'Boards do not connect to nearby Apple devices, so an Apple Watch can show as an Apple device.'
          : 'Boards connect for a moment to each nearby Apple device to read its model, such as Watch6,1 for an Apple Watch.'),
      if (Platform.isIOS)
        (Icons.phone_iphone, on
            ? 'This iPhone stops scanning, because iOS always sends scan requests.'
            : 'This iPhone scans with Bluetooth while Also scan with this phone is on.')
      else
        (Icons.phone_android, on
            ? 'This phone starts no Wi-Fi or Bluetooth scans. It only sees devices that other apps find.'
            : 'This phone runs its own Wi-Fi and Bluetooth scans while phone scanning is on.'),
      (Icons.volume_off, on
          ? 'Make it play a sound, on a tracker tag\'s details, is off because it connects to the tag.'
          : 'Make it play a sound, on a tracker tag\'s details, has the board connect to the tag and ring it.'),
      (Icons.hub, 'Your mesh nodes get this setting from the manager.'),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 10, 2, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(on ? 'While on' : 'While off',
              style: TextStyle(color: t.textSecondary, fontSize: 14, fontWeight: FontWeight.w600)),
          for (final (icon, s) in lines)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(icon, size: 18, color: t.textDim),
                  const SizedBox(width: 12),
                  Expanded(child: Text(s, style: TextStyle(color: t.textSecondary, fontSize: 14, height: 1.3))),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _SubItem extends StatelessWidget {
  const _SubItem({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.only(left: 36), child: child);
}

class _InfoHeader extends StatelessWidget {
  const _InfoHeader({required this.label, required this.lines});
  final String label;
  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 6),
      child: DSectionHeader(
        label: label,
        trailing: IconButton(
          icon: Icon(Icons.info_outline, size: 18, color: t.textSecondary),
          tooltip: 'About $label',
          visualDensity: VisualDensity.compact,
          onPressed: () => showInfoSheet(context, t, label, lines),
        ),
      ),
    );
  }
}

class _MoreTypesPage extends ConsumerWidget {
  const _MoreTypesPage();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notif = ref.watch(notificationServiceProvider);
    final t = AppTheme.of(context);
    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 12, left: 2),
          child: Text(
            'Everyday devices. Most people leave these off.',
            style: TextStyle(color: t.textDim, fontSize: 12),
          ),
        ),
        for (final (title, classes) in _moreGroups) ...[
          ConfigSectionHeader(label: title, topPadding: 8),
          for (final c in classes)
            ConfigToggleRow(
              icon: _classIcon(c),
              label: c.label,
              color: AppTheme.detector,
              value: notif.classAlerts.contains(c),
              onChanged: (v) => notif.setClassAlert(c, v),
              notify: !notif.mutedAlerts.contains(c.name),
              onNotify: (v) => notif.setMuted([c.name], !v),
            ),
        ],
        const SizedBox(height: 20),
      ],
    );
  }
}
