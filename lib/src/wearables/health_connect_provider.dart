import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:pacer/src/aktivitas/activity_model.dart';
import 'package:pacer/src/wearables/wearable_models.dart';

/// Platform boundary for Android Health Connect workout sync.
abstract class HealthConnectProvider {
  Future<HealthConnectAvailability> checkAvailability();
  Future<void> openHealthConnectSettings();
  Future<HealthPermissionState> getGrantedPermissions();
  Future<HealthPermissionState> requestPermissions({bool includeWrite = true});
  Future<List<ExternalWorkoutRecord>> readRecentWorkouts({
    required DateTime since,
    DateTime? until,
  });
  Future<bool> writeWorkout({
    required Activity activity,
    required List<RutePoint> routePoints,
    required int caloriesKcal,
  });
}

/// Safe fallback for Linux desktop, Web, and unit/widget tests.
class NoopHealthConnectProvider implements HealthConnectProvider {
  const NoopHealthConnectProvider();

  @override
  Future<HealthConnectAvailability> checkAvailability() async =>
      HealthConnectAvailability.notSupported;

  @override
  Future<void> openHealthConnectSettings() async {}

  @override
  Future<HealthPermissionState> getGrantedPermissions() async =>
      const HealthPermissionState();

  @override
  Future<HealthPermissionState> requestPermissions({
    bool includeWrite = true,
  }) async => const HealthPermissionState();

  @override
  Future<List<ExternalWorkoutRecord>> readRecentWorkouts({
    required DateTime since,
    DateTime? until,
  }) async => const [];

  @override
  Future<bool> writeWorkout({
    required Activity activity,
    required List<RutePoint> routePoints,
    required int caloriesKcal,
  }) async => false;
}

/// Android Health Connect implementation via `com.example.pacer/health_connect`.
class PlatformHealthConnectProvider implements HealthConnectProvider {
  static const MethodChannel _channel = MethodChannel(
    'com.example.pacer/health_connect',
  );

  static HealthConnectProvider platformDefault() {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      return PlatformHealthConnectProvider();
    }
    return const NoopHealthConnectProvider();
  }

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  Future<HealthConnectAvailability> checkAvailability() async {
    if (!_isAndroid) return HealthConnectAvailability.notSupported;
    try {
      final raw = await _channel.invokeMethod<String>('checkAvailability');
      return switch (raw) {
        'available' => HealthConnectAvailability.available,
        'not_installed' => HealthConnectAvailability.notInstalled,
        _ => HealthConnectAvailability.notSupported,
      };
    } catch (_) {
      return HealthConnectAvailability.notSupported;
    }
  }

  @override
  Future<void> openHealthConnectSettings() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('openHealthConnectSettings');
    } catch (_) {}
  }

  @override
  Future<HealthPermissionState> getGrantedPermissions() async {
    if (!_isAndroid) return const HealthPermissionState();
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'getGrantedPermissions',
      );
      return raw == null
          ? const HealthPermissionState()
          : HealthPermissionState.fromMap(raw);
    } catch (_) {
      return const HealthPermissionState();
    }
  }

  @override
  Future<HealthPermissionState> requestPermissions({
    bool includeWrite = true,
  }) async {
    if (!_isAndroid) return const HealthPermissionState();
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'requestPermissions',
        {'includeWrite': includeWrite},
      );
      return raw == null
          ? const HealthPermissionState()
          : HealthPermissionState.fromMap(raw);
    } catch (_) {
      return const HealthPermissionState();
    }
  }

  @override
  Future<List<ExternalWorkoutRecord>> readRecentWorkouts({
    required DateTime since,
    DateTime? until,
  }) async {
    if (!_isAndroid) return const [];
    try {
      final end = (until ?? DateTime.now()).toUtc();
      final rawList = await _channel.invokeListMethod<dynamic>(
        'readRecentWorkouts',
        {
          'sinceIso': since.toUtc().toIso8601String(),
          'untilIso': end.toIso8601String(),
        },
      );
      if (rawList == null) return const [];
      final out = <ExternalWorkoutRecord>[];
      for (final item in rawList) {
        if (item is! Map) continue;
        final m = Map<String, dynamic>.from(item);
        final start = DateTime.tryParse(m['mulaiAt'] as String? ?? '');
        final finish = DateTime.tryParse(m['selesaiAt'] as String? ?? '');
        final extId = (m['externalId'] as String? ?? '').trim();
        if (start == null || finish == null || extId.isEmpty) continue;
        final rawType = (m['exerciseType'] as num?)?.toInt() ?? 56;
        final durasiS = (m['durasiS'] as num?)?.toInt() ??
            finish.difference(start).inSeconds.clamp(0, 86400);
        final jarakM = (m['jarakM'] as num?)?.toDouble() ?? 0.0;
        final avgSpeedKmh =
            durasiS > 0 && jarakM > 0 ? (jarakM / durasiS) * 3.6 : null;
        final mappedJenis = mapHealthConnectExerciseType(
          rawType,
          avgSpeedKmh: avgSpeedKmh,
        );
        if (mappedJenis == null) continue;

        final rawPts = m['routePoints'];
        final routePoints = <RutePoint>[];
        if (rawPts is List) {
          for (var i = 0; i < rawPts.length; i++) {
            final pt = rawPts[i];
            if (pt is! Map) continue;
            final lat = (pt['lat'] as num?)?.toDouble();
            final lng = (pt['lng'] as num?)?.toDouble();
            if (lat == null || lng == null || !isValidLatLng(lat, lng)) {
              continue;
            }
            routePoints.add(
              RutePoint(
                aktivitasId: extId,
                urutan: i,
                lat: lat,
                lng: lng,
                elevasiM: (pt['elevasiM'] as num?)?.toDouble(),
                direkamAt: DateTime.tryParse(pt['direkamAt'] as String? ?? ''),
                hrBpm: (pt['hrBpm'] as num?)?.toInt(),
              ),
            );
          }
        }

        final sourceApp = (m['sourceApp'] as String? ?? '').trim();
        out.add(
          ExternalWorkoutRecord(
            externalId: extId,
            sourceApp: sourceApp,
            sourceLabel: friendlySourceAppName(sourceApp),
            exerciseTypeRaw: rawType,
            jenis: mappedJenis,
            mulaiAt: start.toUtc(),
            selesaiAt: finish.toUtc(),
            durasiS: durasiS,
            jarakM: jarakM,
            avgHrBpm: (m['avgHrBpm'] as num?)?.toInt(),
            maxHrBpm: (m['maxHrBpm'] as num?)?.toInt(),
            cadenceSpm: (m['cadenceSpm'] as num?)?.toInt(),
            routePoints: routePoints,
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<bool> writeWorkout({
    required Activity activity,
    required List<RutePoint> routePoints,
    required int caloriesKcal,
  }) async {
    if (!_isAndroid) return false;
    final start = activity.mulaiAt;
    final end = activity.selesaiAt;
    if (start == null || end == null || !end.isAfter(start)) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('writeWorkout', {
        'id': activity.id,
        'jenis': activity.jenis,
        'mulaiIso': start.toUtc().toIso8601String(),
        'selesaiIso': end.toUtc().toIso8601String(),
        'jarakM': activity.jarakM ?? 0.0,
        'caloriesKcal': caloriesKcal,
        'avgHrBpm': activity.avgHrBpm,
        'maxHrBpm': activity.maxHrBpm,
        'routePoints': [
          for (final p in routePoints)
            {
              'lat': p.lat,
              'lng': p.lng,
              'elevasiM': p.elevasiM,
              'direkamIso': p.direkamAt?.toUtc().toIso8601String(),
              'hrBpm': p.hrBpm,
            },
        ],
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }
}

/// Deterministic smartwatch fixtures for Demo Mode and offline walkthroughs.
class DemoHealthConnectProvider implements HealthConnectProvider {
  const DemoHealthConnectProvider();

  @override
  Future<HealthConnectAvailability> checkAvailability() async =>
      HealthConnectAvailability.available;

  @override
  Future<void> openHealthConnectSettings() async {}

  @override
  Future<HealthPermissionState> getGrantedPermissions() async =>
      const HealthPermissionState(
        hasReadExercise: true,
        hasReadRoute: true,
        hasReadHeartRate: true,
        hasReadDistance: true,
        hasReadSteps: true,
        hasWriteExercise: true,
      );

  @override
  Future<HealthPermissionState> requestPermissions({
    bool includeWrite = true,
  }) => getGrantedPermissions();

  @override
  Future<List<ExternalWorkoutRecord>> readRecentWorkouts({
    required DateTime since,
    DateTime? until,
  }) async {
    final now = DateTime.now().toUtc();
    final runStart = now.subtract(const Duration(hours: 4, minutes: 32));
    final runEnd = runStart.add(const Duration(minutes: 31, seconds: 10));
    final walkStart = now.subtract(const Duration(hours: 20, minutes: 15));
    final walkEnd = walkStart.add(const Duration(minutes: 25));

    const pts = <RutePoint>[
      RutePoint(aktivitasId: 'demo-hc-run-1', urutan: 0, lat: -6.1753, lng: 106.8271, hrBpm: 138),
      RutePoint(aktivitasId: 'demo-hc-run-1', urutan: 1, lat: -6.1741, lng: 106.8286, hrBpm: 151),
      RutePoint(aktivitasId: 'demo-hc-run-1', urutan: 2, lat: -6.1726, lng: 106.8301, hrBpm: 162),
      RutePoint(aktivitasId: 'demo-hc-run-1', urutan: 3, lat: -6.1709, lng: 106.8318, hrBpm: 171),
    ];

    return [
      ExternalWorkoutRecord(
        externalId: 'demo-hc-samsung-run-1',
        sourceApp: 'com.sec.android.app.shealth',
        sourceLabel: 'Samsung Health',
        exerciseTypeRaw: 56,
        jenis: 'lari',
        mulaiAt: runStart,
        selesaiAt: runEnd,
        durasiS: 1870,
        jarakM: 5120,
        avgHrBpm: 156,
        maxHrBpm: 176,
        cadenceSpm: 171,
        routePoints: [
          for (var i = 0; i < pts.length; i++)
            RutePoint(
              aktivitasId: pts[i].aktivitasId,
              urutan: pts[i].urutan,
              lat: pts[i].lat,
              lng: pts[i].lng,
              hrBpm: pts[i].hrBpm,
              direkamAt: runStart.add(Duration(minutes: i * 9)),
            ),
        ],
      ),
      ExternalWorkoutRecord(
        externalId: 'demo-hc-garmin-treadmill-1',
        sourceApp: 'com.garmin.android.apps.connectmobile',
        sourceLabel: 'Garmin Connect',
        exerciseTypeRaw: 57,
        jenis: 'joging',
        mulaiAt: walkStart,
        selesaiAt: walkEnd,
        durasiS: 1500,
        jarakM: 3100,
        avgHrBpm: 142,
        maxHrBpm: 158,
        cadenceSpm: 160,
        routePoints: const [],
      ),
    ];
  }

  @override
  Future<bool> writeWorkout({
    required Activity activity,
    required List<RutePoint> routePoints,
    required int caloriesKcal,
  }) async => true;
}
