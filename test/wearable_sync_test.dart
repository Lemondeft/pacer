import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:pacer/src/aktivitas/activity_model.dart';
import 'package:pacer/src/demo/pacer_dummy_data.dart';
import 'package:pacer/src/local/local_store.dart';
import 'package:pacer/src/local/memory_local_store.dart';
import 'package:pacer/src/local/sqlite_local_store.dart';
import 'package:pacer/src/tracking/motion_sensors.dart';
import 'package:pacer/src/tracking/recorder.dart';
import 'package:pacer/src/wearables/ble_heart_rate_provider.dart';
import 'package:pacer/src/wearables/health_connect_provider.dart';
import 'package:pacer/src/wearables/wearable_models.dart';
import 'package:pacer/src/wearables/wearable_sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeHealthConnectProvider implements HealthConnectProvider {
  final List<ExternalWorkoutRecord> records;
  final bool writable;
  Activity? lastWrittenActivity;
  List<RutePoint> lastWrittenPoints = const [];

  _FakeHealthConnectProvider({
    this.records = const [],
    this.writable = true,
  });

  @override
  Future<HealthConnectAvailability> checkAvailability() async =>
      HealthConnectAvailability.available;

  @override
  Future<void> openHealthConnectSettings() async {}

  @override
  Future<HealthPermissionState> getGrantedPermissions() async =>
      HealthPermissionState(
        hasReadExercise: true,
        hasReadRoute: true,
        hasReadHeartRate: true,
        hasReadDistance: true,
        hasReadSteps: true,
        hasWriteExercise: writable,
      );

  @override
  Future<HealthPermissionState> requestPermissions({
    bool includeWrite = true,
  }) => getGrantedPermissions();

  @override
  Future<List<ExternalWorkoutRecord>> readRecentWorkouts({
    required DateTime since,
    DateTime? until,
  }) async => records;

  @override
  Future<bool> writeWorkout({
    required Activity activity,
    required List<RutePoint> routePoints,
    required int caloriesKcal,
  }) async {
    if (!writable) return false;
    lastWrittenActivity = activity;
    lastWrittenPoints = routePoints;
    return true;
  }
}

class _FakeBleHrProvider implements BleHeartRateProvider {
  final _bpmCtrl = StreamController<HeartRateSample>.broadcast();
  final _stateCtrl = StreamController<BleConnectionState>.broadcast();
  final _scanCtrl = StreamController<List<BleHrDevice>>.broadcast();
  int? _latestBpm;

  @override
  bool get isSupported => true;

  @override
  BleConnectionState get connectionState => BleConnectionState.connected;

  @override
  BleHrDevice? get connectedDevice =>
      const BleHrDevice(id: 'AA:BB:CC:DD', name: 'Test Strap');

  @override
  int? get latestBpm => _latestBpm;

  @override
  Stream<List<BleHrDevice>> get scanResultsStream => _scanCtrl.stream;

  @override
  Stream<HeartRateSample> get bpmStream => _bpmCtrl.stream;

  @override
  Stream<BleConnectionState> get stateStream => _stateCtrl.stream;

  void emitBpm(int bpm) {
    _latestBpm = bpm;
    _bpmCtrl.add(
      HeartRateSample(
        bpm: bpm,
        timestamp: DateTime.now().toUtc(),
        sensorContact: true,
      ),
    );
  }

  @override
  Future<bool> ensureBluetoothPermissions() async => true;

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 10),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<bool> connect(BleHrDevice device) async => true;

  @override
  Future<void> disconnect() async {}

  @override
  void dispose() {
    _bpmCtrl.close();
    _stateCtrl.close();
    _scanCtrl.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('Wearable Models & BLE Packet Decoder', () {
    test('Activity and RutePoint round-trip wearable fields cleanly', () {
      final t0 = DateTime.utc(2026, 12, 1, 6, 0, 0);
      final t1 = t0.add(const Duration(minutes: 30));

      final plainPhone = Activity(
        id: 'act-phone',
        userId: 'u-1',
        jenis: 'lari',
        mulaiAt: t0,
        selesaiAt: t1,
        durasiS: 1800,
        jarakM: 5000,
      );
      final plainJson = plainPhone.toJson();
      expect(plainJson.containsKey('avg_hr_bpm'), isFalse);
      expect(plainJson.containsKey('source'), isFalse);
      expect(plainJson.containsKey('external_id'), isFalse);

      final watchAct = Activity(
        id: 'act-watch',
        userId: 'u-1',
        jenis: 'lari',
        mulaiAt: t0,
        selesaiAt: t1,
        durasiS: 1800,
        jarakM: 5200,
        avgHrBpm: 155,
        maxHrBpm: 178,
        source: ActivitySource.healthConnect,
        sourceApp: 'Samsung Health',
        externalId: 'hc-123',
      );
      final round = Activity.fromJson(watchAct.toJson());
      expect(round.avgHrBpm, 155);
      expect(round.maxHrBpm, 178);
      expect(round.source, ActivitySource.healthConnect);
      expect(round.sourceApp, 'Samsung Health');
      expect(round.externalId, 'hc-123');
      expect(round.isWearableImported, isTrue);

      final pt = RutePoint(
        aktivitasId: 'act-watch',
        urutan: 0,
        lat: -6.2,
        lng: 106.8,
        hrBpm: 162,
      );
      expect(RutePoint.fromJson(pt.toJson()).hrBpm, 162);
    });

    test('decodeBleHeartRatePacket parses 8-bit, 16-bit, and contact status', () {
      final s8 = decodeBleHeartRatePacket([0x06, 148]);
      expect(s8?.bpm, 148);
      expect(s8?.sensorContact, isTrue);

      // UINT16 bit0=1, contact off bit1..2=2 -> 0x05, LE 184 (0xB8, 0x00)
      final s16 = decodeBleHeartRatePacket([0x05, 0xB8, 0x00]);
      expect(s16?.bpm, 184);
      expect(s16?.sensorContact, isFalse);

      expect(decodeBleHeartRatePacket([0x00, 12]), isNull);
      expect(decodeBleHeartRatePacket([0x01, 0x50]), isNull);
    });

    test('mapHealthConnectExerciseType maps supported workout types only', () {
      expect(mapHealthConnectExerciseType(56, avgSpeedKmh: 11.0), 'lari');
      expect(mapHealthConnectExerciseType(57, avgSpeedKmh: 7.4), 'joging');
      expect(mapHealthConnectExerciseType(79), 'berjalan');
      expect(mapHealthConnectExerciseType(8), 'bersepeda');
      expect(mapHealthConnectExerciseType(83), isNull); // yoga skipped
    });
  });

  group('SqliteLocalStore v6 -> v7 Upgrade & Dedup Helpers', () {
    test('upgrades v6 DB cleanly and supports externalId + overlap HR enrichment', () async {
      final tmpDir = Directory.systemTemp.createTempSync('pacer_v7_test_');
      addTearDown(() {
        try {
          tmpDir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final dbFile = '${tmpDir.path}/v6_upgrade.db';
      final v6Db = await databaseFactoryFfi.openDatabase(
        dbFile,
        options: OpenDatabaseOptions(
          version: 6,
          onCreate: (db, _) async {
            await db.execute('''
              CREATE TABLE profiles (
                id TEXT PRIMARY KEY,
                nama TEXT,
                peran TEXT NOT NULL DEFAULT 'user',
                lahir TEXT,
                jenis_kelamin TEXT,
                tinggi_cm REAL,
                berat_kg REAL,
                region TEXT,
                language TEXT,
                email TEXT,
                updated_at TEXT NOT NULL
              )
            ''');
            await db.execute('''
              CREATE TABLE activities (
                id TEXT PRIMARY KEY,
                user_id TEXT NOT NULL,
                jenis TEXT NOT NULL,
                mulai_at TEXT NOT NULL,
                selesai_at TEXT,
                durasi_s INTEGER,
                jarak_m REAL,
                challenge_ids_json TEXT,
                suggested_sport TEXT,
                validation_status TEXT,
                cadence_spm INTEGER,
                os_motion_summary_json TEXT,
                status TEXT NOT NULL,
                sync_state TEXT NOT NULL,
                statistik_applied INTEGER NOT NULL DEFAULT 0,
                updated_at TEXT NOT NULL
              )
            ''');
            await db.execute('''
              CREATE TABLE route_points (
                aktivitas_id TEXT NOT NULL,
                urutan INTEGER NOT NULL,
                lat REAL NOT NULL,
                lng REAL NOT NULL,
                elevasi_m REAL,
                kecepatan_ms REAL,
                direkam_at TEXT,
                PRIMARY KEY (aktivitas_id, urutan)
              )
            ''');
            await db.execute('''
              CREATE TABLE sync_outbox (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id TEXT NOT NULL,
                op_type TEXT NOT NULL,
                entity_id TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT 'pending',
                attempts INTEGER NOT NULL DEFAULT 0,
                next_retry_at TEXT,
                last_error TEXT,
                created_at TEXT NOT NULL
              )
            ''');
          },
        ),
      );
      await v6Db.close();

      // Open with SqliteLocalStore v7 on the exact upgraded file.
      final store = await SqliteLocalStore.open(
        factory: databaseFactoryFfi,
        path: dbFile,
      );
      addTearDown(store.close);

      final start = DateTime.utc(2026, 12, 1, 7, 0);
      final end = start.add(const Duration(minutes: 20));
      await store.finalizeRunAtomic(
        id: 'phone-run-1',
        userId: 'u-1',
        jenis: 'lari',
        mulaiAt: start,
        selesaiAt: end,
        durasiS: 1200,
        jarakM: 3500,
        allPoints: [
          RutePoint(
            aktivitasId: 'phone-run-1',
            urutan: 0,
            lat: -6.2,
            lng: 106.8,
            hrBpm: 151,
          ),
        ],
        avgHrBpm: 150,
        maxHrBpm: 170,
        source: ActivitySource.healthConnect,
        sourceApp: 'Garmin Connect',
        externalId: 'garmin-abc',
      );

      final foundByExt = await store.findActivityByExternalId(
        'u-1',
        ActivitySource.healthConnect,
        'garmin-abc',
      );
      expect(foundByExt?.id, 'phone-run-1');
      expect(foundByExt?.avgHrBpm, 150);

      final overlap = await store.findOverlappingActivity(
        'u-1',
        start.add(const Duration(minutes: 1)),
        end.add(const Duration(minutes: 1)),
      );
      expect(overlap?.id, 'phone-run-1');

      await store.enrichActivityHeartRate(
        'phone-run-1',
        avgHrBpm: 158,
        maxHrBpm: 181,
      );
      final updated = await store.getActivity('phone-run-1');
      expect(updated?.activity.avgHrBpm, 158);
      expect(updated?.activity.maxHrBpm, 181);
      final outbox = await store.getAllOutboxItems('u-1');
      expect(outbox, hasLength(1));
      final pts = await store.getRoutePoints('phone-run-1');
      expect(pts.single.hrBpm, 151);
    });
  });

  group('WearableSyncService Import, Dedup & Overlap HR Merge', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      PacerDummyData.resetDemoTeams();
    });

    test('imports new watch sessions, skips Pacer origin, deduplicates repeated syncs, and enriches overlapping phone run', () async {
      final store = MemoryLocalStore();
      final now = DateTime.now().toUtc();
      final phoneStart = now.subtract(const Duration(hours: 2));
      final phoneEnd = phoneStart.add(const Duration(minutes: 30));

      // Existing Pacer-recorded run with no HR yet.
      await store.finalizeRunAtomic(
        id: 'existing-phone-run',
        userId: 'u-1',
        jenis: 'lari',
        mulaiAt: phoneStart,
        selesaiAt: phoneEnd,
        durasiS: 1800,
        jarakM: 5000,
        allPoints: const [],
      );

      final hcProvider = _FakeHealthConnectProvider(
        records: [
          // Should skip (Pacer's own export)
          ExternalWorkoutRecord(
            externalId: 'own-1',
            sourceApp: WearableSyncService.pacerPackageName,
            sourceLabel: 'Pacer',
            exerciseTypeRaw: 56,
            jenis: 'lari',
            mulaiAt: now.subtract(const Duration(hours: 5)),
            selesaiAt: now.subtract(const Duration(hours: 4, minutes: 30)),
            durasiS: 1800,
            jarakM: 4000,
          ),
          // Should merge HR onto existing-phone-run (overlap > 60%)
          ExternalWorkoutRecord(
            externalId: 'watch-overlap-1',
            sourceApp: 'com.sec.android.app.shealth',
            sourceLabel: 'Samsung Health',
            exerciseTypeRaw: 56,
            jenis: 'lari',
            mulaiAt: phoneStart.add(const Duration(minutes: 1)),
            selesaiAt: phoneEnd,
            durasiS: 1740,
            jarakM: 4950,
            avgHrBpm: 157,
            maxHrBpm: 179,
          ),
          // Brand-new indoor watch workout (no GPS route)
          ExternalWorkoutRecord(
            externalId: 'watch-new-1',
            sourceApp: 'com.garmin.android.apps.connectmobile',
            sourceLabel: 'Garmin Connect',
            exerciseTypeRaw: 57,
            jenis: 'joging',
            mulaiAt: now.subtract(const Duration(hours: 10)),
            selesaiAt: now.subtract(const Duration(hours: 9, minutes: 35)),
            durasiS: 1500,
            jarakM: 3200,
            avgHrBpm: 141,
            maxHrBpm: 162,
            cadenceSpm: 164,
          ),
        ],
      );

      final svc = WearableSyncService(provider: hcProvider, store: store);
      final pass1 = await svc.syncFromHealthConnect(
        userId: 'u-1',
        isDemo: true,
      );
      expect(pass1.imported, 1);
      expect(pass1.enriched, 1);
      expect(pass1.skipped, 1);

      final enriched = await store.getActivity('existing-phone-run');
      expect(enriched?.activity.avgHrBpm, 157);
      expect(enriched?.activity.maxHrBpm, 179);

      final imported = await store.findActivityByExternalId(
        'u-1',
        ActivitySource.healthConnect,
        'watch-new-1',
      );
      expect(imported, isNotNull);
      expect(imported!.sourceApp, 'Garmin Connect');
      expect(imported.avgHrBpm, 141);

      // Second sync skips duplicate without adding extra row.
      final pass2 = await svc.syncFromHealthConnect(
        userId: 'u-1',
        isDemo: true,
      );
      expect(pass2.imported, 0);
      expect(pass2.enriched, 0);
    });
  });

  group('RunRecorder Live BLE Heart Rate Integration', () {
    test('records live BPM stream into RunSummary, RutePoints, and exports to Health Connect', () async {
      SharedPreferences.setMockInitialValues({'pacer.hc.auto_export': true});
      final prevStore = LocalStore.instance;
      final store = MemoryLocalStore();
      LocalStore.instance = store;
      addTearDown(() => LocalStore.instance = prevStore);

      final ble = _FakeBleHrProvider();
      final hc = _FakeHealthConnectProvider(writable: true);

      final recorder = RunRecorder(
        store: store,
        userIdProvider: () async => 'u-live',
        sensors: const NoopMotionSensorProvider(),
        hrProvider: ble,
        healthConnectProvider: hc,
        enableGpsStream: false,
      );
      addTearDown(() {
        recorder.dispose();
        ble.dispose();
      });

      await recorder.start('lari');
      expect(recorder.started, isTrue);

      ble.emitBpm(145);
      ble.emitBpm(165);
      await Future<void>.delayed(Duration.zero);
      expect(recorder.liveHrBpm, 165);

      final t0 = DateTime.now().toUtc();
      recorder.recordPositionForTest(
        Position(
          latitude: -6.2296,
          longitude: 106.8294,
          timestamp: t0,
          accuracy: 5,
          altitude: 10,
          altitudeAccuracy: 3,
          heading: 0,
          headingAccuracy: 5,
          speed: 3.1,
          speedAccuracy: 0.5,
        ),
      );

      final summary = await recorder.finish();
      expect(summary, isNotNull);
      expect(summary!.avgHrBpm, 155);
      expect(summary.maxHrBpm, 165);
      expect(summary.points.single.hrBpm, 165);

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(hc.lastWrittenActivity?.id, summary.aktivitasId);
    });
  });
}
