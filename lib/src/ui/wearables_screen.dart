import 'dart:async';

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:pacer/src/auth/auth_repository.dart';
import 'package:pacer/src/demo/pacer_dummy_data.dart';
import 'package:pacer/src/local/swr_helper.dart' show isDemoSession;
import 'package:pacer/src/ui/app_strings.dart';
import 'package:pacer/src/ui/app_theme.dart';
import 'package:pacer/src/ui/format.dart';
import 'package:pacer/src/ui/widgets.dart';
import 'package:pacer/src/wearables/ble_heart_rate_provider.dart';
import 'package:pacer/src/wearables/health_connect_provider.dart';
import 'package:pacer/src/wearables/wearable_models.dart';
import 'package:pacer/src/wearables/wearable_sync_service.dart';

/// Hub for Smartwatch Health Connect bi-directional sync and live BLE
/// Heart Rate monitor pairing (`0x180D`).
class ConnectedDevicesScreen extends StatefulWidget {
  final HealthConnectProvider? healthConnectOverride;
  final BleHeartRateProvider? bleOverride;

  const ConnectedDevicesScreen({
    super.key,
    this.healthConnectOverride,
    this.bleOverride,
  });

  @override
  State<ConnectedDevicesScreen> createState() => _ConnectedDevicesScreenState();
}

class _ConnectedDevicesScreenState extends State<ConnectedDevicesScreen> {
  late HealthConnectProvider _hc;
  late BleHeartRateProvider _ble;

  bool _loading = true;
  bool _isDemo = false;
  bool _syncing = false;
  bool _autoExport = true;
  HealthConnectAvailability _hcAvail = HealthConnectAvailability.notSupported;
  HealthPermissionState _hcPerms = const HealthPermissionState();
  DateTime? _lastSyncAt;
  String? _syncStatusMsg;

  BleHrDevice? _savedBleDevice;
  List<BleHrDevice> _scanResults = const [];
  BleConnectionState _bleState = BleConnectionState.disconnected;
  int? _liveBpm;

  StreamSubscription<List<BleHrDevice>>? _scanSub;
  StreamSubscription<HeartRateSample>? _bpmSub;
  StreamSubscription<BleConnectionState>? _stateSub;

  @override
  void initState() {
    super.initState();
    _initProviders();
  }

  Future<void> _initProviders() async {
    final demo = await isDemoSession();
    final hc = widget.healthConnectOverride ??
        (demo
            ? const DemoHealthConnectProvider()
            : PlatformHealthConnectProvider.platformDefault());
    final ble = widget.bleOverride ?? BleHeartRateManager.instance.provider;

    _hc = hc;
    _ble = ble;
    _bindBleStreams();
    await _loadState(isDemo: demo);
  }

  void _bindBleStreams() {
    _scanSub?.cancel();
    _bpmSub?.cancel();
    _stateSub?.cancel();
    _bleState = _ble.connectionState;
    _liveBpm = _ble.latestBpm;

    _scanSub = _ble.scanResultsStream.listen((devices) {
      if (!mounted) return;
      setState(() => _scanResults = devices);
    });
    _bpmSub = _ble.bpmStream.listen((sample) {
      if (!mounted) return;
      setState(() => _liveBpm = sample.bpm);
    });
    _stateSub = _ble.stateStream.listen((st) {
      if (!mounted) return;
      setState(() {
        _bleState = st;
        if (st == BleConnectionState.disconnected) {
          _liveBpm = null;
        }
      });
    });
  }

  Future<void> _loadState({bool? isDemo}) async {
    final demo = isDemo ?? _isDemo;
    final avail = await _hc.checkAvailability();
    final perms = avail == HealthConnectAvailability.available
        ? await _hc.getGrantedPermissions()
        : const HealthPermissionState();
    final autoExp = await WearableSyncService.isAutoExportEnabled();
    final lastSync = await WearableSyncService.getLastSyncAt();
    final savedBle = await PlatformBleHeartRateProvider.loadLastSavedDevice();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _isDemo = demo;
      _hcAvail = avail;
      _hcPerms = perms;
      _autoExport = autoExp;
      _lastSyncAt = lastSync;
      _savedBleDevice = savedBle;
    });
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    _bpmSub?.cancel();
    _stateSub?.cancel();
    super.dispose();
  }

  Future<void> _connectHealthConnect() async {
    if (_hcAvail == HealthConnectAvailability.notInstalled) {
      await _hc.openHealthConnectSettings();
      return;
    }
    final perms = await _hc.requestPermissions(includeWrite: true);
    if (!mounted) return;
    setState(() => _hcPerms = perms);
  }

  Future<void> _syncNow() async {
    if (_syncing) return;
    setState(() {
      _syncing = true;
      _syncStatusMsg = null;
    });
    try {
      final uid = _isDemo
          ? PacerDummyData.demoUserId
          : (await AuthRepository().resolveUserId() ?? '');
      if (uid.isEmpty) {
        if (mounted) {
          setState(() => _syncStatusMsg = S.errSaveFailed);
        }
        return;
      }
      final svc = WearableSyncService(provider: _hc);
      final summary = await svc.syncFromHealthConnect(
        userId: uid,
        isDemo: _isDemo,
      );
      if (!mounted) return;
      setState(() {
        _lastSyncAt = summary.syncedAt;
        _syncStatusMsg = S.watchSyncSummary(
          summary.imported,
          summary.enriched,
          summary.skipped,
        );
      });
    } catch (_) {
      if (mounted) {
        setState(() => _syncStatusMsg = S.errSaveFailed);
      }
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _toggleAutoExport(bool next) async {
    await WearableSyncService.setAutoExportEnabled(next);
    if (mounted) setState(() => _autoExport = next);
  }

  Future<void> _startBleScan() async {
    if (_isDemo && !_ble.isSupported) {
      final sim = SimulatedBleHeartRateProvider();
      BleHeartRateManager.instance.setProvider(sim);
      _ble = sim;
      _bindBleStreams();
    }
    final ok = await _ble.ensureBluetoothPermissions();
    if (!ok) return;
    await _ble.startScan();
    if (!mounted) return;
    setState(() => _bleState = _ble.connectionState);
  }

  Future<void> _connectDemoWatch() async {
    final sim = SimulatedBleHeartRateProvider();
    BleHeartRateManager.instance.setProvider(sim);
    _ble = sim;
    _bindBleStreams();
    await sim.connect(SimulatedBleHeartRateProvider.demoWatch);
    if (mounted) {
      setState(() {
        _bleState = _ble.connectionState;
        _liveBpm = _ble.latestBpm;
      });
    }
  }

  Future<void> _connectBleDevice(BleHrDevice device) async {
    final ok = await _ble.connect(device);
    if (!mounted) return;
    setState(() {
      _bleState = ok
          ? BleConnectionState.connected
          : BleConnectionState.disconnected;
      if (ok) _savedBleDevice = device;
    });
  }

  Future<void> _disconnectBle() async {
    await _ble.disconnect();
    if (mounted) {
      setState(() {
        _bleState = BleConnectionState.disconnected;
        _liveBpm = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = PacerScheme.of(context);
    return Scaffold(
      backgroundColor: scheme.scaffold,
      body: SafeArea(
        child: ResponsiveScroll(
          maxWidth: 720,
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 48),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const PageHeader(),
              const SizedBox(height: 16),
              Text(S.smartwatchTitle, style: PacerText.pageTitleOf(context)),
              const SizedBox(height: 6),
              Text(S.smartwatchSubtitle, style: PacerText.cardSubOf(context)),
              const SizedBox(height: 20),
              if (_loading)
                const Center(
                  child: Padding(
                    padding: EdgeInsets.all(32),
                    child: CircularProgressIndicator(),
                  ),
                )
              else ...[
                if (_isDemo) ...[
                  _buildDemoNotice(scheme),
                  const SizedBox(height: 16),
                ],
                _buildHealthConnectCard(context, scheme),
                const SizedBox(height: 16),
                _buildBleCard(context, scheme),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDemoNotice(PacerScheme scheme) {
    return PacerSurface(
      radius: PacerRadii.md,
      padding: const EdgeInsets.all(14),
      borderColor: scheme.brandAccent.withValues(alpha: 0.45),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.watch_outlined, color: scheme.brandAccent, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              S.healthConnectDemoNote,
              style: TextStyle(fontSize: 12.5, color: scheme.ink),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHealthConnectCard(BuildContext context, PacerScheme scheme) {
    final statusLabel = switch (_hcAvail) {
      HealthConnectAvailability.available => S.healthConnectAvailable,
      HealthConnectAvailability.notInstalled => S.healthConnectNotInstalled,
      HealthConnectAvailability.notSupported => S.healthConnectUnsupported,
    };
    final statusColor = switch (_hcAvail) {
      HealthConnectAvailability.available => PacerColors.chipGreen,
      HealthConnectAvailability.notInstalled => PacerColors.streakAmber,
      HealthConnectAvailability.notSupported => scheme.muted,
    };

    return PacerSurface(
      radius: PacerRadii.lg,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: scheme.brandAccent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  Icons.health_and_safety_outlined,
                  color: scheme.brandAccent,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      S.healthConnectTitle,
                      style: PacerText.cardTitleOf(context),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      statusLabel,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: statusColor,
                      ),
                    ),
                  ],
                ),
              ),
              if (_hcAvail != HealthConnectAvailability.notSupported)
                TextButton(
                  onPressed: _connectHealthConnect,
                  child: Text(
                    _hcAvail == HealthConnectAvailability.notInstalled
                        ? S.installHealthConnect
                        : (_hcPerms.canImport
                            ? S.manageHcPermissions
                            : S.connectHealthConnect),
                  ),
                ),
            ],
          ),
          if (_lastSyncAt != null) ...[
            const SizedBox(height: 10),
            Text(
              S.lastSyncedLabel(fmtDate(_lastSyncAt)),
              style: PacerText.cardSubOf(context),
            ),
          ],
          if (_syncStatusMsg != null) ...[
            const SizedBox(height: 10),
            Text(
              _syncStatusMsg!,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: PacerColors.chipGreen,
              ),
            ),
          ],
          if (_hcAvail == HealthConnectAvailability.available) ...[
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _syncing
                    ? null
                    : (_hcPerms.canImport ? _syncNow : _connectHealthConnect),
                icon: _syncing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.sync_rounded, size: 18),
                label: Text(
                  _syncing
                      ? S.syncingWatch
                      : (_isDemo
                          ? S.simulateWatchSync
                          : (_hcPerms.canImport
                              ? S.syncWatchNow
                              : S.connectHealthConnect)),
                ),
              ),
            ),
            const SizedBox(height: 8),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              value: _autoExport,
              onChanged: _toggleAutoExport,
              title: Text(
                S.autoExportHealthConnect,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                S.autoExportHealthConnectDesc,
                style: TextStyle(fontSize: 12, color: scheme.muted),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBleCard(BuildContext context, PacerScheme scheme) {
    final connected = _bleState == BleConnectionState.connected;
    final scanning = _bleState == BleConnectionState.scanning;
    final dev = _ble.connectedDevice;
    final hrZone = _liveBpm == null ? null : HrZone.fromBpm(_liveBpm!);

    return PacerSurface(
      radius: PacerRadii.lg,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: PacerColors.errorRed.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(
                  Icons.favorite_outline_rounded,
                  color: PacerColors.errorRed,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(S.bleHrTitle, style: PacerText.cardTitleOf(context)),
                    const SizedBox(height: 2),
                    Text(S.bleHrSubtitle, style: PacerText.cardSubOf(context)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (connected && dev != null) ...[
            PacerSurface(
              radius: PacerRadii.md,
              padding: const EdgeInsets.all(12),
              borderColor: PacerColors.chipGreen.withValues(alpha: 0.5),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          dev.name,
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: scheme.ink,
                          ),
                        ),
                        Text(
                          hrZone != null
                              ? '${S.connectedLabel} • Z${hrZone.zone} ${hrZone.label(langNotifier.value == Lang.en)}'
                              : S.connectedLabel,
                          style: TextStyle(fontSize: 12, color: scheme.muted),
                        ),
                      ],
                    ),
                  ),
                  if (_liveBpm != null) ...[
                    Text(
                      '$_liveBpm ${S.bpmUnit}',
                      style: GoogleFonts.spaceGrotesk(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: PacerColors.errorRed,
                      ),
                    ),
                    const SizedBox(width: 10),
                  ],
                  TextButton(
                    onPressed: _disconnectBle,
                    child: Text(S.disconnectLabel),
                  ),
                ],
              ),
            ),
          ] else if (_isDemo) ...[
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _connectDemoWatch,
                icon: const Icon(Icons.bluetooth_connected_rounded, size: 18),
                label: Text(S.simulateBleWatch),
              ),
            ),
          ] else if (!_ble.isSupported) ...[
            Text(S.bleUnsupportedHint, style: PacerText.cardSubOf(context)),
          ] else ...[
            if (_savedBleDevice != null && !scanning) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.bluetooth_searching_rounded),
                title: Text(_savedBleDevice!.name),
                subtitle: Text(S.reconnectLastSensor),
                trailing: TextButton(
                  onPressed: () => _connectBleDevice(_savedBleDevice!),
                  child: Text(S.connectLabel),
                ),
              ),
            ],
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: scanning ? _ble.stopScan : _startBleScan,
                icon: Icon(
                  scanning ? Icons.stop_rounded : Icons.bluetooth_searching,
                  size: 18,
                ),
                label: Text(scanning ? S.stopScan : S.scanHrSensors),
              ),
            ),
            if (scanning) ...[
              const SizedBox(height: 8),
              Text(S.scanningHrSensors, style: PacerText.cardSubOf(context)),
            ],
            for (final d in _scanResults)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.monitor_heart_outlined),
                title: Text(d.name),
                subtitle: Text('${d.rssi} dBm'),
                trailing: FilledButton.tonal(
                  onPressed: () => _connectBleDevice(d),
                  child: Text(S.connectLabel),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
