// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ble/ble_permissions.dart';
import 'package:oui_spy/core/ble/gatt_uuids.dart';
import 'package:oui_spy/core/ble/pin_prompt.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/debug_log.dart';
import 'package:oui_spy/core/link/link_net.dart';
import 'package:oui_spy/core/link/usb_autoconnect.dart';
import 'package:oui_spy/core/link/usb_serial.dart';
import 'package:oui_spy/features/config/device_config.dart' show boardDisplayName;
import 'package:oui_spy/features/home/status_bar.dart' show phoneScanIcon;
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/d/d_header.dart';
import 'package:oui_spy/widgets/info_sheet.dart';
import 'package:oui_spy/widgets/node_rename_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class ScanScreen extends ConsumerStatefulWidget {
  const ScanScreen({super.key});

  @override
  ConsumerState<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends ConsumerState<ScanScreen> {
  final Map<String, ScanResult> _results = {};
  final Map<String, ScanResult> _pairedSeen = {};
  bool _scanning = false;
  bool _connecting = false;
  String? _connectingId;
  String? _error;
  String? _pairError;
  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<NodeConnectionState>? _connSub;
  StreamSubscription<List<UsbSerialDevice>>? _usbSub;
  StreamSubscription<NetLinkTarget?>? _netSub;
  List<UsbSerialDevice> _usb = const [];
  NetLinkTarget? _net;
  String? _rememberedMgrId;
  List<({String id, String name})> _paired = const [];
  Map<String, String> _pairedNodes = const {};
  Set<String> _managerNodes = const {};

  Future<void> _loadPaired() async {
    try {
      final paired = await BleManager.pairedBoards();
      final nodes = await BleManager.pairedNodeIds();
      final managers = await BleManager.managerNodeIds();
      if (mounted) {
        setState(() {
          _paired = paired;
          _pairedNodes = nodes;
          _managerNodes = managers;
        });
      }
    } on Exception catch (e) {
      DebugLog.log('SCAN: paired boards: $e');
    }
  }

  Future<void> _loadRememberedManager() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    if (p.getBool('lastPrimaryIsManager') ?? false) {
      setState(() => _rememberedMgrId = p.getString('lastPrimaryDeviceId'));
    }
  }

  @override
  void initState() {
    super.initState();
    final ble = ref.read(bleManagerProvider);
    _loadRememberedManager();
    final paired = _loadPaired();
    final usb = ref.read(usbAutoConnectProvider);
    _usb = usb.attached;
    _usbSub = usb.devices.listen((d) {
      if (mounted) setState(() => _usb = d);
    });
    _net = usb.netTarget;
    _netSub = usb.netTargets.listen((n) {
      if (mounted) setState(() => _net = n);
    });
    usb.refresh();
    _connSub = ble.connectionState.listen((state) {
      if (!mounted) return;
      if (state == NodeConnectionState.ready) {
        context.go('/home');
      } else {
        setState(() {});
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await paired;
      if (mounted) _startScan();
    });
  }

  @override
  void dispose() {
    _connSub?.cancel();
    _usbSub?.cancel();
    _netSub?.cancel();
    _scanSub?.cancel();
    FlutterBluePlus.stopScan();
    super.dispose();
  }

  Future<void> _startScan({bool user = false}) async {
    if (_scanning) return;
    final ble = ref.read(bleManagerProvider);
    final pending = ble.isLinkSetup ||
        ble.currentConnectionState == NodeConnectionState.reconnecting;
    if (pending) {
      if (!user) return;
      DebugLog.log('SCAN: user scan stops the pending connection to ${ble.targetDeviceId}');
      await ble.disconnect();
      if (!mounted) return;
    }

    final perm = await BlePermissions.ensureForScan();
    if (!mounted) return;
    if (perm != BlePermResult.ready) {
      _showPermDialog(perm);
      return;
    }

    _results.clear();
    _pairedSeen.clear();
    _error = null;
    if (user) _pairError = null;
    setState(() => _scanning = true);

    try {
      if (FlutterBluePlus.isScanningNow) {
        await FlutterBluePlus.stopScan();
      }
    } on Exception catch (e) {
      DebugLog.log('SCAN: stopScan pre-clean: $e');
    }

    var adapter = FlutterBluePlus.adapterStateNow;
    if (adapter == BluetoothAdapterState.unknown) {
      try {
        adapter = await FlutterBluePlus.adapterState
            .firstWhere((s) => s != BluetoothAdapterState.unknown)
            .timeout(const Duration(seconds: 2),
                onTimeout: () => FlutterBluePlus.adapterStateNow);
      } on Exception catch (e) {
        DebugLog.log('SCAN: adapter check: $e');
      }
    }
    if (adapter != BluetoothAdapterState.on &&
        adapter != BluetoothAdapterState.unknown) {
      if (mounted) {
        setState(() {
          _error = 'Bluetooth not on ($adapter)';
          _scanning = false;
        });
      }
      return;
    }

    final pairedIds = [for (final b in _paired) b.id];
    _scanSub?.cancel();
    _scanSub = FlutterBluePlus.onScanResults.listen((results) {
      if (!mounted) return;
      setState(() {
        for (final r in results) {
          final id = r.device.remoteId.toString();
          if (pairedIds.contains(id)) {
            _pairedSeen[id] = r;
            final adv = r.advertisementData.advName.toUpperCase();
            final node = _pairedNodes[id];
            if (adv.startsWith('OUI-SPY-') && node != null) {
              final mgr = adv.contains('-MGR');
              final key = AppState.canonicalNodeId(node);
              if (_managerNodes.contains(key) != mgr) {
                _managerNodes = mgr ? {..._managerNodes, key} : ({..._managerNodes}..remove(key));
                unawaited(BleManager.rememberRole(node, mgr));
              }
            }
            continue;
          }
          final name = r.device.platformName.toUpperCase();
          final advName = r.advertisementData.advName.toUpperCase();
          if (name.contains('OUI') || name.contains('SPY') ||
              advName.contains('OUI') || advName.contains('SPY') ||
              r.advertisementData.serviceUuids.contains(GattUuids.service)) {
            _results[r.device.remoteId.toString()] = r;
          }
        }
      });
    }, onError: (e) {
      if (mounted) setState(() { _error = e.toString(); _scanning = false; });
    });

    try {
      await FlutterBluePlus.startScan(
        withServices: pairedIds.isEmpty ? [GattUuids.service] : const [],
        timeout: const Duration(seconds: 15),
        androidUsesFineLocation: false,
      );
    } on FlutterBluePlusException catch (e) {
      DebugLog.log('SCAN: startScan failed: ${e.description}');
      if (mounted) {
        setState(() {
          _error = 'Scan failed: ${e.description}';
          _scanning = false;
        });
      }
      return;
    }

    await FlutterBluePlus.isScanning.where((s) => !s).first;
    if (mounted) setState(() => _scanning = false);
  }

  Future<void> _connectDevice(ScanResult result) async {
    if (_connecting) {
      DebugLog.log('SCAN: tap ignored — connect in flight to $_connectingId');
      return;
    }
    final id = result.device.remoteId.toString();
    setState(() {
      _connecting = true;
      _connectingId = id;
      _pairError = null;
    });

    try {
      await FlutterBluePlus.stopScan();
    } on Exception catch (e) {
      DebugLog.log('SCAN: stopScan: $e');
    }
    _scanSub?.cancel();
    if (mounted) setState(() => _scanning = false);

    final ble = ref.read(bleManagerProvider);
    if (ble.isConnected && ble.targetDeviceId != id) {
      DebugLog.log('SCAN: switching from ${ble.targetDeviceId} to $id');
      await ble.disconnect();
    }

    try {
      await ble.connect(result.device, sessionId: const Uuid().v4());
      if (!ble.isConnected) return;
      DebugLog.log('SCAN: connected to ${result.device.platformName}');
      if (mounted) context.go('/home');
    } on FlutterBluePlusException catch (e) {
      final failure = ble.lastPairingFailure;
      DebugLog.log('SCAN: connect failed: ${e.description}${failure == null ? '' : ' (${failure.name})'}');
      if (mounted) {
        if (failure != null) {
          setState(() => _pairError = failure.messageFor(ios: !Platform.isAndroid));
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Connection failed: ${e.description}'), backgroundColor: AppTheme.error),
          );
        }
        unawaited(_startScan());
      }
    } finally {
      if (mounted) {
        setState(() {
          _connecting = false;
          _connectingId = null;
        });
      }
    }
  }

  Future<void> _connectUsb(UsbSerialDevice device) => _connectLink(device.id, device.vidPid,
      () => ref.read(usbAutoConnectProvider).connect(device, replaceBle: true));

  Future<void> _connectNet(NetLinkTarget target) => _connectLink(target.label, target.label,
      () => ref.read(usbAutoConnectProvider).connectNet(target, replaceBle: true));

  Future<void> _confirmForget(({String id, String name}) b) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Forget ${b.name}?'),
        content: const Text('This phone must pair again. Restart the board first, because it only accepts a new pairing for 2 minutes after power-on.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Forget')),
        ],
      ),
    );
    if (ok != true) return;
    final ble = ref.read(bleManagerProvider);
    if (ble.targetDeviceId == b.id) {
      DebugLog.log('SCAN: forgetting ${b.id} stops its pending connection');
      await ble.disconnect();
    }
    try {
      await BleManager.forgetPaired(b.id);
    } on Exception catch (e) {
      DebugLog.log('SCAN: forget paired: $e');
    }
    await _loadPaired();
  }

  Future<void> _connectPaired(({String id, String name}) b) => _connectLink(
      b.id,
      b.name,
      () => ref.read(bleManagerProvider).connectByIdAndReady(b.id, autoConnect: true),
      failure: '${b.name} did not connect. Restart the board and try again.');

  Future<void> _connectLink(String id, String what, Future<bool> Function() connect, {String? failure}) async {
    if (_connecting) return;
    setState(() {
      _connecting = true;
      _connectingId = id;
    });
    try {
      await FlutterBluePlus.stopScan();
    } on Exception catch (e) {
      DebugLog.log('SCAN: stopScan: $e');
    }
    _scanSub?.cancel();
    final ble = ref.read(bleManagerProvider);
    if (ble.isConnected && ble.targetDeviceId != id) await ble.disconnect();
    final ok = await connect();
    if (!mounted) return;
    setState(() {
      _connecting = false;
      _connectingId = null;
      _scanning = false;
    });
    if (ok) {
      context.go('/home');
    } else {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(failure ?? 'USB connection to $what failed. Check the board runs OUI-SPY firmware with USB support.'),
        backgroundColor: AppTheme.error,
      ));
    }
  }

  Widget _usbTile(UsbSerialDevice d, ResolvedTheme t) => _linkTile(t,
      id: d.id,
      title: d.name.isNotEmpty ? d.name : 'USB serial device',
      subtitle: 'USB  ${d.vidPid}',
      onTap: () => _connectUsb(d));

  Widget _netTile(NetLinkTarget n, ResolvedTheme t) => _linkTile(t,
      id: n.label,
      title: 'OUI-SPY over USB',
      subtitle: 'USB ETHERNET  ${n.label}',
      onTap: () => _connectNet(n));

  Widget _linkTile(ResolvedTheme t,
      {required String id,
      required String title,
      required String subtitle,
      required VoidCallback onTap,
      VoidCallback? onLongPress,
      VoidCallback? onRename,
      IconData icon = Icons.usb,
      bool active = false,
      bool manager = false,
      String busyLabel = 'CONNECTING OVER USB...'}) {
    final busy = _connecting && _connectingId == id;
    return GestureDetector(
      onTap: _connecting ? null : onTap,
      onLongPress: _connecting ? null : onLongPress,
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: busy || active ? AppTheme.accent : t.border),
        ),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: t.surfaceLight,
                borderRadius: BorderRadius.circular(AppRadius.control),
              ),
              child: busy
                  ? Center(child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(color: AppTheme.accent, strokeWidth: 2)))
                  : Icon(icon, color: AppTheme.accent, size: 18),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(color: t.textPrimary, fontSize: 14, fontWeight: FontWeight.w600, fontFamily: AppTheme.mono),
                  ),
                  const SizedBox(height: 2),
                  if (manager) const Padding(padding: EdgeInsets.only(bottom: 3), child: _ManagerTag()),
                  Text(
                    busy ? busyLabel : subtitle,
                    style: TextStyle(color: busy ? AppTheme.accent : t.textDim, fontSize: 10, fontFamily: AppTheme.mono),
                  ),
                ],
              ),
            ),
            if (onRename != null)
              IconButton(
                icon: Icon(Icons.edit_outlined, size: 18, color: t.textSecondary),
                tooltip: 'Rename',
                onPressed: _connecting ? null : onRename,
              ),
          ],
        ),
      ),
    );
  }

  void _showPermDialog(BlePermResult result) {
    final t = AppTheme.of(context);
    final bool servicesOff = result == BlePermResult.locationServicesOff;
    final bool permanently =
        result == BlePermResult.permissionPermanentlyDenied;

    final String title = servicesOff
        ? 'Location Services Off'
        : 'Bluetooth Permission Required';
    final String body = servicesOff
        ? 'Android requires Location Services to be ON to scan for Bluetooth '
            'devices. Enable it, then tap SCAN again.'
        : permanently
            ? 'Bluetooth scanning permission was denied. Open Settings and '
                'allow Nearby devices / Location for OUI-APEX, then tap SCAN again.'
            : 'OUI-APEX needs Bluetooth scanning permission to find your node. '
                'Tap SCAN again and allow it.';
    final String actionLabel =
        servicesOff ? 'ENABLE LOCATION' : 'OPEN SETTINGS';
    final bool showAction = servicesOff || permanently;

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: t.surface,
        title: Text(title,
            style: TextStyle(
                color: t.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w600)),
        content: Text(body,
            style: TextStyle(color: t.textSecondary, fontSize: 13)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('LATER', style: TextStyle(color: t.textDim)),
          ),
          if (showAction)
            TextButton(
              onPressed: () async {
                Navigator.of(ctx).pop();
                if (servicesOff) {
                  await BlePermissions.openLocationSettings();
                } else {
                  await BlePermissions.openAppSettings();
                }
              },
              child: Text(actionLabel,
                  style: TextStyle(color: AppTheme.accent)),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final all = _results.values.toList();
    String displayName(ScanResult r) {
      final adv = r.advertisementData.advName;
      if (adv.isNotEmpty) return adv.toUpperCase();
      return r.device.platformName.toUpperCase();
    }
    bool isMgr(ScanResult r) {
      final adv = r.advertisementData.advName.toUpperCase();
      if (adv.isNotEmpty) return adv.contains('-MGR');
      if (r.device.platformName.toUpperCase().contains('-MGR')) return true;
      final rem = _rememberedMgrId;
      return rem != null && rem == r.device.remoteId.toString();
    }
    final ble = ref.read(bleManagerProvider);
    final ready = ble.currentConnectionState == NodeConnectionState.ready;
    final usbLive = ready && ble.isUsbLinked;
    final liveId = !ready ? null : usbLive ? (ble.usbDevice?.id ?? _net?.label ?? 'USB') : ble.targetDeviceId;
    bool pairedIsMgr(({String id, String name}) b) {
      final adv = _pairedSeen[b.id]?.advertisementData.advName.toUpperCase() ?? '';
      if (adv.startsWith('OUI-SPY-')) return adv.contains('-MGR');
      final n = _pairedNodes[b.id];
      return n != null && _managerNodes.contains(AppState.canonicalNodeId(n));
    }
    final liveIsMgr = liveId != null && !usbLive && ble.isManagerConnected;
    final pairedIds = {for (final b in _paired) b.id};
    final pairedAll = _paired.where((b) => b.id != liveId).toList();
    final mgrPresent = liveIsMgr ||
        all.any((r) => !pairedIds.contains(r.device.remoteId.toString()) && isMgr(r)) ||
        pairedAll.any((b) => pairedIsMgr(b) && _pairedSeen.containsKey(b.id));
    final filtered = mgrPresent ? all.where(isMgr).toList() : all;
    final sorted = filtered.where((r) => !pairedIds.contains(r.device.remoteId.toString())).toList()
      ..sort((a, b) => displayName(a).compareTo(displayName(b)));
    final otherPaired = (mgrPresent ? pairedAll.where(pairedIsMgr).toList() : pairedAll)
      ..sort((a, b) => (_pairedSeen[b.id]?.rssi ?? -999).compareTo(_pairedSeen[a.id]?.rssi ?? -999));
    final otherUsb = _usb.where((d) => d.id != liveId).toList();
    final net = _net?.label == liveId ? null : _net;

    return Scaffold(
      backgroundColor: t.background,
      appBar: AppBar(
        title: const Text('CONNECT'),
        leading: IconButton(icon: const Icon(Icons.arrow_back), onPressed: () => context.go('/home')),
        actions: [
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: 'About',
            onPressed: () => showInfoSheet(context, t, 'Pairing', const [
              'Tap a new board under Found, then enter its PIN when your phone asks. A new board uses 123456. Change it in the board\'s settings under Bluetooth PIN.',
              'A paired board hides its name and refuses phones it does not know.',
              'To pair another phone, restart the board. It accepts a new phone for 2 minutes.',
              'Hold a board to forget it. Tap the pencil to rename it after its first connection.',
            ]),
          ),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          if (_pairError ?? _error case final banner?)
            SliverToBoxAdapter(child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(AppRadius.card),
                  border: Border.all(color: AppTheme.error),
                ),
                child: Text(banner, style: TextStyle(color: AppTheme.error, fontSize: 11, fontFamily: AppTheme.mono)),
              ),
            )),

          if (liveId != null)
            SliverToBoxAdapter(child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('CONNECTED', style: TextStyle(color: t.textDim, fontSize: 10, fontWeight: FontWeight.w600, letterSpacing: 0.8, fontFamily: AppTheme.mono)),
                  const SizedBox(height: 8),
                  _linkTile(t,
                      id: liveId,
                      title: ref.watch(appStateProvider).labelForNode(ble.nodeId),
                      subtitle: '${boardDisplayName(ble.board)} · ${usbLive ? 'USB' : liveId}',
                      icon: usbLive ? Icons.usb : Icons.bluetooth_connected,
                      active: true,
                      manager: liveIsMgr,
                      onTap: () => context.go('/home'),
                      onLongPress: usbLive
                          ? null
                          : () => _confirmForget((id: liveId, name: ref.read(appStateProvider).labelForNode(ble.nodeId))),
                      onRename: AppState.canonicalNodeId(ble.nodeId).isEmpty
                          ? null
                          : () => showNodeRenameDialog(context, ref.read(appStateProvider), ble.nodeId)),
                ],
              ),
            )),

          if (otherUsb.isNotEmpty || net != null)
            SliverToBoxAdapter(child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('USB', style: TextStyle(color: t.textDim, fontSize: 10, fontWeight: FontWeight.w600, letterSpacing: 0.8, fontFamily: AppTheme.mono)),
                  const SizedBox(height: 8),
                  for (final d in otherUsb) _usbTile(d, t),
                  if (net != null) _netTile(net, t),
                ],
              ),
            )),

          if (otherPaired.isNotEmpty)
            SliverToBoxAdapter(child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('PAIRED', style: TextStyle(color: t.textDim, fontSize: 10, fontWeight: FontWeight.w600, letterSpacing: 0.8, fontFamily: AppTheme.mono)),
                  const SizedBox(height: 8),
                  for (final b in otherPaired)
                    _linkTile(t,
                        id: b.id,
                        title: switch (_pairedNodes[b.id]) {
                          final n? => ref.watch(appStateProvider).labelForNode(n),
                          null => b.name,
                        },
                        subtitle: [
                          switch (_pairedSeen[b.id]) {
                            final r? => 'Advertising · ${r.rssi} dBm',
                            null => _scanning ? 'Looking…' : 'Not advertising',
                          },
                          if (!_pairedNodes.containsKey(b.id)) 'Not identified yet',
                          b.id,
                        ].join(' · '),
                        icon: _pairedSeen.containsKey(b.id) ? Icons.bluetooth_searching : Icons.bluetooth_disabled,
                        active: _pairedSeen.containsKey(b.id),
                        manager: pairedIsMgr(b),
                        busyLabel: 'CONNECTING...',
                        onTap: () => _connectPaired(b),
                        onLongPress: () => _confirmForget(b),
                        onRename: switch (_pairedNodes[b.id]) {
                          final n? when AppState.canonicalNodeId(n).isNotEmpty =>
                            () => showNodeRenameDialog(context, ref.read(appStateProvider), n),
                          _ => null,
                        }),
                ],
              ),
            )),

          if (sorted.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Column(
                children: [
                  const Spacer(),
                  const SizedBox(height: 16),
                  _ScanRadar(active: _scanning),
                  const SizedBox(height: 24),
                  const DPageTitle('OUI-APEX'),
                  const SizedBox(height: 8),
                  DEyebrow(_scanning ? 'Searching for nodes...' : 'Scan for nearby nodes to connect'),
                  const SizedBox(height: 28),
                  ElevatedButton(
                    onPressed: _scanning ? null : () => _startScan(user: true),
                    child: Text(_scanning ? 'SCANNING...' : 'Scan for devices'),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: _connecting
                        ? null
                        : () {
                            ref.read(phoneBleSourceProvider).setActive(true);
                            context.go('/home');
                          },
                    icon: Icon(phoneScanIcon, size: 16),
                    label: const Text('Use this device'),
                  ),
                  const SizedBox(height: 16),
                  const Spacer(flex: 2),
                ],
              ),
            )
          else ...[
            SliverToBoxAdapter(child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Row(
                children: [
                  Text(
                    '${sorted.length} FOUND',
                    style: TextStyle(color: t.textDim, fontSize: 10, fontWeight: FontWeight.w600, letterSpacing: 0.8, fontFamily: AppTheme.mono),
                  ),
                  const Spacer(),
                  if (!_scanning)
                    GestureDetector(
                      onTap: () => _startScan(user: true),
                      child: Text('RESCAN', style: TextStyle(color: AppTheme.accent, fontSize: 10, fontWeight: FontWeight.w600, letterSpacing: 0.8, fontFamily: AppTheme.mono)),
                    ),
                  if (_scanning)
                    SizedBox(width: 12, height: 12, child: CircularProgressIndicator(color: AppTheme.accent, strokeWidth: 1.5)),
                ],
              ),
            )),
            const SliverToBoxAdapter(child: SizedBox(height: 8)),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              sliver: SliverList.builder(
                itemCount: sorted.length,
                itemBuilder: (context, index) {
                  final r = sorted[index];
                  final id = r.device.remoteId.toString();
                  final isThisConnecting = _connecting && _connectingId == id;
                  final isOtherConnecting = _connecting && _connectingId != id;
                  final name = r.advertisementData.advName.isNotEmpty
                      ? r.advertisementData.advName
                      : (r.device.platformName.isNotEmpty
                          ? r.device.platformName
                          : (r.advertisementData.serviceUuids.contains(GattUuids.service)
                              ? 'OUI-SPY node'
                              : '(unnamed)'));
                  return GestureDetector(
                    onTap: _connecting ? null : () => _connectDevice(r),
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: t.surface,
                        borderRadius: BorderRadius.circular(AppRadius.card),
                        border: Border.all(
                          color: isThisConnecting
                              ? AppTheme.accent
                              : isOtherConnecting
                                  ? t.border.withValues(alpha: 0.3)
                                  : t.border,
                        ),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: t.surfaceLight,
                              borderRadius: BorderRadius.circular(AppRadius.control),
                            ),
                            child: isThisConnecting
                                ? Center(child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(color: AppTheme.accent, strokeWidth: 2)))
                                : Icon(Icons.bluetooth, color: isOtherConnecting ? t.textDim : AppTheme.accent, size: 18),
                          ),
                          const SizedBox(width: 12),
                          Expanded(child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                name,
                                style: TextStyle(
                                  color: isOtherConnecting ? t.textDim : t.textPrimary,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  fontFamily: AppTheme.mono,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Row(
                                children: [
                                  if (isMgr(r))
                                    const Padding(padding: EdgeInsets.only(right: 6), child: _ManagerTag()),
                                  Text(
                                    isThisConnecting ? 'CONNECTING...' : id,
                                    style: TextStyle(
                                      color: isThisConnecting ? AppTheme.accent : t.textDim,
                                      fontSize: 10,
                                      fontFamily: AppTheme.mono,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 2),
                              Text(
                                pinHintLine,
                                style: TextStyle(color: t.textDim, fontSize: 10, fontFamily: AppTheme.mono),
                              ),
                            ],
                          )),
                          if (!isThisConnecting)
                            _SignalBars(rssi: r.rssi),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ManagerTag extends StatelessWidget {
  const _ManagerTag();

  @override
  Widget build(BuildContext context) => Container(
        key: const Key('manager-tag'),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.chip),
          border: Border.all(color: AppTheme.accent),
        ),
        child: Text('MANAGER',
            style: TextStyle(color: AppTheme.accent, fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 0.4)),
      );
}

class _ScanRadar extends StatefulWidget {
  const _ScanRadar({required this.active});
  final bool active;
  @override
  State<_ScanRadar> createState() => _ScanRadarState();
}

class _ScanRadarState extends State<_ScanRadar> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(seconds: 3))..repeat();
  }
  @override
  void dispose() { _ctrl.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        final v = widget.active ? (0.5 + 0.5 * (1.0 - (2.0 * (_ctrl.value - 0.5)).abs())) : 0.5;
        return SizedBox(
          width: 96,
          height: 96,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: 96,
                height: 96,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: AppTheme.accent.withValues(alpha: 0.15 + v * 0.15)),
                ),
              ),
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: AppTheme.accent.withValues(alpha: 0.1 + v * 0.1)),
                ),
              ),
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppTheme.accent,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SignalBars extends StatelessWidget {
  const _SignalBars({required this.rssi});
  final int rssi;
  @override
  Widget build(BuildContext context) {
    final bars = rssi > -50 ? 4 : rssi > -65 ? 3 : rssi > -80 ? 2 : 1;
    final color = rssi > -60 ? AppTheme.success : rssi > -75 ? AppTheme.warning : AppTheme.error;
    final t = AppTheme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: List.generate(4, (i) {
        final h = 4.0 + i * 3.5;
        return Container(
          width: 3,
          height: h,
          margin: const EdgeInsets.only(left: 2),
          color: i < bars ? color : t.border,
        );
      }),
    );
  }
}
