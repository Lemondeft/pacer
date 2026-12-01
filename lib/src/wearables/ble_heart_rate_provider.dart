import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:pacer/src/wearables/wearable_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Decodes a standard Bluetooth SIG Heart Rate Measurement (`0x2A37`) packet.
///
/// Format:
/// - Byte 0 (`flags`): bit 0 = BPM format (`0` = UINT8, `1` = UINT16 LE);
///   bits 1..2 = sensor contact status (`3` = detected, `2` = not detected).
HeartRateSample? decodeBleHeartRatePacket(List<int> bytes, {DateTime? now}) {
  if (bytes.length < 2) return null;
  final flags = bytes[0];
  final isUint16 = (flags & 0x01) != 0;
  final int bpm;
  if (isUint16) {
    if (bytes.length < 3) return null;
    bpm = (bytes[1] & 0xFF) | ((bytes[2] & 0xFF) << 8);
  } else {
    bpm = bytes[1] & 0xFF;
  }
  if (bpm < 30 || bpm > 240) return null;
  final contactBits = (flags >> 1) & 0x03;
  final bool? sensorContact = switch (contactBits) {
    3 => true,
    2 => false,
    _ => null,
  };
  return HeartRateSample(
    bpm: bpm,
    timestamp: (now ?? DateTime.now()).toUtc(),
    sensorContact: sensorContact,
  );
}

/// Platform boundary for live Bluetooth Low Energy Heart Rate monitors (`0x180D`).
abstract class BleHeartRateProvider {
  bool get isSupported;
  BleConnectionState get connectionState;
  BleHrDevice? get connectedDevice;
  int? get latestBpm;

  Stream<List<BleHrDevice>> get scanResultsStream;
  Stream<HeartRateSample> get bpmStream;
  Stream<BleConnectionState> get stateStream;

  Future<bool> ensureBluetoothPermissions();
  Future<void> startScan({Duration timeout = const Duration(seconds: 10)});
  Future<void> stopScan();
  Future<bool> connect(BleHrDevice device);
  Future<void> disconnect();
  void dispose() {}
}

/// Safe fallback for Linux desktop, Web, and unit tests.
class NoopBleHeartRateProvider implements BleHeartRateProvider {
  @override
  bool get isSupported => false;

  @override
  BleConnectionState get connectionState => BleConnectionState.disconnected;

  @override
  BleHrDevice? get connectedDevice => null;

  @override
  int? get latestBpm => null;

  @override
  Stream<List<BleHrDevice>> get scanResultsStream => const Stream.empty();

  @override
  Stream<HeartRateSample> get bpmStream => const Stream.empty();

  @override
  Stream<BleConnectionState> get stateStream => const Stream.empty();

  @override
  Future<bool> ensureBluetoothPermissions() async => false;

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 10),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<bool> connect(BleHrDevice device) async => false;

  @override
  Future<void> disconnect() async {}

  @override
  void dispose() {}
}

/// Native Android BLE GATT Heart Rate bridge (`com.example.pacer/ble_hr`).
class PlatformBleHeartRateProvider implements BleHeartRateProvider {
  static const MethodChannel _method = MethodChannel('com.example.pacer/ble_hr');
  static const EventChannel _scanChannel = EventChannel(
    'com.example.pacer/ble_hr/scan',
  );
  static const EventChannel _bpmChannel = EventChannel(
    'com.example.pacer/ble_hr/bpm',
  );
  static const EventChannel _stateChannel = EventChannel(
    'com.example.pacer/ble_hr/state',
  );

  static const String _prefDeviceId = 'pacer.ble_hr.last_device_id';
  static const String _prefDeviceName = 'pacer.ble_hr.last_device_name';

  BleConnectionState _state = BleConnectionState.disconnected;
  BleHrDevice? _connectedDevice;
  int? _latestBpm;

  final StreamController<List<BleHrDevice>> _scanController =
      StreamController<List<BleHrDevice>>.broadcast();
  final StreamController<HeartRateSample> _bpmController =
      StreamController<HeartRateSample>.broadcast();
  final StreamController<BleConnectionState> _stateController =
      StreamController<BleConnectionState>.broadcast();

  StreamSubscription<dynamic>? _scanSub;
  StreamSubscription<dynamic>? _bpmSub;
  StreamSubscription<dynamic>? _stateSub;
  bool _streamsBound = false;

  PlatformBleHeartRateProvider();

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  bool get isSupported => _isAndroid;

  @override
  BleConnectionState get connectionState => _state;

  @override
  BleHrDevice? get connectedDevice => _connectedDevice;

  @override
  int? get latestBpm => _latestBpm;

  @override
  Stream<List<BleHrDevice>> get scanResultsStream {
    _bindStreams();
    return _scanController.stream;
  }

  @override
  Stream<HeartRateSample> get bpmStream {
    _bindStreams();
    return _bpmController.stream;
  }

  @override
  Stream<BleConnectionState> get stateStream {
    _bindStreams();
    return _stateController.stream;
  }

  void _bindStreams() {
    if (_streamsBound || !_isAndroid) return;
    try {
      // EventChannel.receiveBroadcastStream().listen resolves ServicesBinding
      // lazily inside onListen; verify binding exists first so headless unit
      // tests without WidgetsFlutterBinding never throw asynchronously.
      ServicesBinding.instance;
      _scanSub = _scanChannel.receiveBroadcastStream().listen((raw) {
        if (raw is! List) return;
        final devices = <BleHrDevice>[];
        for (final item in raw) {
          if (item is! Map) continue;
          final id = (item['id'] as String? ?? '').trim();
          if (id.isEmpty) continue;
          final name = (item['name'] as String? ?? '').trim();
          devices.add(
            BleHrDevice(
              id: id,
              name: name.isEmpty ? 'HR Sensor ($id)' : name,
              rssi: (item['rssi'] as num?)?.toInt() ?? -70,
            ),
          );
        }
        _scanController.add(devices);
      }, onError: (_) {});

      _bpmSub = _bpmChannel.receiveBroadcastStream().listen((raw) {
        if (raw is! Map) return;
        final bpm = (raw['bpm'] as num?)?.toInt();
        if (bpm == null || bpm < 30 || bpm > 240) return;
        _latestBpm = bpm;
        final tsMs = (raw['timestampMs'] as num?)?.toInt();
        final sample = HeartRateSample(
          bpm: bpm,
          timestamp: tsMs != null
              ? DateTime.fromMillisecondsSinceEpoch(tsMs, isUtc: true)
              : DateTime.now().toUtc(),
          sensorContact: raw['contact'] as bool?,
        );
        _bpmController.add(sample);
      }, onError: (_) {});

      _stateSub = _stateChannel.receiveBroadcastStream().listen((raw) {
        final s = raw?.toString() ?? 'disconnected';
        _state = switch (s) {
          'scanning' => BleConnectionState.scanning,
          'connecting' => BleConnectionState.connecting,
          'connected' => BleConnectionState.connected,
          _ => BleConnectionState.disconnected,
        };
        if (_state == BleConnectionState.disconnected) {
          _connectedDevice = null;
          _latestBpm = null;
        }
        _stateController.add(_state);
      }, onError: (_) {});
      _streamsBound = true;
    } catch (_) {
      // Safe fallback in unit tests before ServicesBinding is initialized.
    }
  }

  static Future<BleHrDevice?> loadLastSavedDevice() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final id = prefs.getString(_prefDeviceId);
      if (id == null || id.isEmpty) return null;
      final name = prefs.getString(_prefDeviceName) ?? 'HR Sensor';
      return BleHrDevice(id: id, name: name);
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveLastDevice(BleHrDevice device) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefDeviceId, device.id);
      await prefs.setString(_prefDeviceName, device.name);
    } catch (_) {}
  }

  @override
  Future<bool> ensureBluetoothPermissions() async {
    if (!_isAndroid) return false;
    try {
      final ok = await _method.invokeMethod<bool>('ensurePermissions');
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (!_isAndroid) return;
    try {
      await _method.invokeMethod<void>('startScan', {
        'timeoutMs': timeout.inMilliseconds,
      });
    } catch (_) {}
  }

  @override
  Future<void> stopScan() async {
    if (!_isAndroid) return;
    try {
      await _method.invokeMethod<void>('stopScan');
    } catch (_) {}
  }

  @override
  Future<bool> connect(BleHrDevice device) async {
    if (!_isAndroid) return false;
    try {
      _connectedDevice = device;
      final ok = await _method.invokeMethod<bool>('connect', {
        'deviceId': device.id,
        'deviceName': device.name,
      });
      if (ok == true) {
        await _saveLastDevice(device);
        return true;
      }
      _connectedDevice = null;
      return false;
    } catch (_) {
      _connectedDevice = null;
      return false;
    }
  }

  @override
  Future<void> disconnect() async {
    if (!_isAndroid) return;
    try {
      await _method.invokeMethod<void>('disconnect');
    } catch (_) {}
    _connectedDevice = null;
    _latestBpm = null;
    _state = BleConnectionState.disconnected;
    _stateController.add(_state);
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    _bpmSub?.cancel();
    _stateSub?.cancel();
    _scanController.close();
    _bpmController.close();
    _stateController.close();
  }
}

/// Simulated BLE Heart Rate watch/strap stream for Demo Mode presentations.
class SimulatedBleHeartRateProvider implements BleHeartRateProvider {
  BleConnectionState _state = BleConnectionState.disconnected;
  BleHrDevice? _device;
  int? _latestBpm;
  Timer? _timer;
  int _tick = 0;

  final _scanCtrl = StreamController<List<BleHrDevice>>.broadcast();
  final _bpmCtrl = StreamController<HeartRateSample>.broadcast();
  final _stateCtrl = StreamController<BleConnectionState>.broadcast();

  static const BleHrDevice demoWatch = BleHrDevice(
    id: 'DEMO:HR:WATCH',
    name: 'Galaxy Watch / Polar HR (Demo)',
    rssi: -54,
  );

  @override
  bool get isSupported => true;

  @override
  BleConnectionState get connectionState => _state;

  @override
  BleHrDevice? get connectedDevice => _device;

  @override
  int? get latestBpm => _latestBpm;

  @override
  Stream<List<BleHrDevice>> get scanResultsStream => _scanCtrl.stream;

  @override
  Stream<HeartRateSample> get bpmStream => _bpmCtrl.stream;

  @override
  Stream<BleConnectionState> get stateStream => _stateCtrl.stream;

  @override
  Future<bool> ensureBluetoothPermissions() async => true;

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    _state = BleConnectionState.scanning;
    _stateCtrl.add(_state);
    _scanCtrl.add(const [demoWatch]);
  }

  @override
  Future<void> stopScan() async {
    if (_state == BleConnectionState.scanning) {
      _state = BleConnectionState.disconnected;
      _stateCtrl.add(_state);
    }
  }

  @override
  Future<bool> connect(BleHrDevice device) async {
    _timer?.cancel();
    _device = device;
    _state = BleConnectionState.connected;
    _latestBpm = 142;
    _stateCtrl.add(_state);
    _bpmCtrl.add(
      HeartRateSample(
        bpm: _latestBpm!,
        timestamp: DateTime.now().toUtc(),
        sensorContact: true,
      ),
    );
    _timer = Timer.periodic(const Duration(seconds: 2), (_) {
      _tick++;
      // Natural aerobic wave 142..162 BPM.
      _latestBpm = 148 + ((_tick % 7) * 2) - 4;
      _bpmCtrl.add(
        HeartRateSample(
          bpm: _latestBpm!,
          timestamp: DateTime.now().toUtc(),
          sensorContact: true,
        ),
      );
    });
    return true;
  }

  @override
  Future<void> disconnect() async {
    _timer?.cancel();
    _timer = null;
    _device = null;
    _latestBpm = null;
    _state = BleConnectionState.disconnected;
    _stateCtrl.add(_state);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _scanCtrl.close();
    _bpmCtrl.close();
    _stateCtrl.close();
  }
}

/// Shared coordinator so Connected Devices UI and RunTrackerScreen use the
/// exact same active [BleHeartRateProvider] connection.
class BleHeartRateManager {
  BleHeartRateManager._();

  static final BleHeartRateManager instance = BleHeartRateManager._();

  BleHeartRateProvider _provider =
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
      ? PlatformBleHeartRateProvider()
      : NoopBleHeartRateProvider();

  BleHeartRateProvider get provider => _provider;

  void setProvider(BleHeartRateProvider provider) {
    if (identical(_provider, provider)) return;
    _provider = provider;
  }

  void resetToPlatformDefault() {
    _provider = (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
        ? PlatformBleHeartRateProvider()
        : NoopBleHeartRateProvider();
  }
}
