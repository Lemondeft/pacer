import 'package:pacer/src/aktivitas/activity_model.dart';

/// Availability of Google Health Connect on the host device.
enum HealthConnectAvailability { available, notInstalled, notSupported }

/// Current granted permissions snapshot from Health Connect.
class HealthPermissionState {
  final bool hasReadExercise;
  final bool hasReadRoute;
  final bool hasReadHeartRate;
  final bool hasReadDistance;
  final bool hasReadSteps;
  final bool hasWriteExercise;

  const HealthPermissionState({
    this.hasReadExercise = false,
    this.hasReadRoute = false,
    this.hasReadHeartRate = false,
    this.hasReadDistance = false,
    this.hasReadSteps = false,
    this.hasWriteExercise = false,
  });

  bool get canImport => hasReadExercise;
  bool get canExport => hasWriteExercise;

  factory HealthPermissionState.fromMap(Map<dynamic, dynamic> raw) =>
      HealthPermissionState(
        hasReadExercise: raw['readExercise'] == true,
        hasReadRoute: raw['readRoute'] == true,
        hasReadHeartRate: raw['readHeartRate'] == true,
        hasReadDistance: raw['readDistance'] == true,
        hasReadSteps: raw['readSteps'] == true,
        hasWriteExercise: raw['writeExercise'] == true,
      );
}

/// Normalized workout pulled from an external wearable hub (e.g. Health Connect).
class ExternalWorkoutRecord {
  final String externalId;
  final String sourceApp;
  final String sourceLabel;
  final int exerciseTypeRaw;
  final String jenis;
  final DateTime mulaiAt;
  final DateTime selesaiAt;
  final int durasiS;
  final double jarakM;
  final int? avgHrBpm;
  final int? maxHrBpm;
  final int? cadenceSpm;
  final List<RutePoint> routePoints;

  const ExternalWorkoutRecord({
    required this.externalId,
    required this.sourceApp,
    required this.sourceLabel,
    required this.exerciseTypeRaw,
    required this.jenis,
    required this.mulaiAt,
    required this.selesaiAt,
    required this.durasiS,
    required this.jarakM,
    this.avgHrBpm,
    this.maxHrBpm,
    this.cadenceSpm,
    this.routePoints = const [],
  });
}

/// Discovered BLE Heart Rate peripheral.
class BleHrDevice {
  final String id;
  final String name;
  final int rssi;

  const BleHrDevice({
    required this.id,
    required this.name,
    this.rssi = -70,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BleHrDevice && runtimeType == other.runtimeType && id == other.id;

  @override
  int get hashCode => id.hashCode;
}

/// Live link state for a BLE Heart Rate Monitor (`0x180D`).
enum BleConnectionState { disconnected, scanning, connecting, connected }

/// Decoded live heart-rate sample (`0x2A37`).
class HeartRateSample {
  final int bpm;
  final DateTime timestamp;
  final bool? sensorContact;

  const HeartRateSample({
    required this.bpm,
    required this.timestamp,
    this.sensorContact,
  });
}

/// 5-zone aerobic effort model computed from live BPM and optional age.
class HrZone {
  final int zone;
  final String labelEn;
  final String labelId;

  const HrZone({
    required this.zone,
    required this.labelEn,
    required this.labelId,
  });

  String label(bool en) => en ? labelEn : labelId;

  static HrZone fromBpm(int bpm, {int? ageYears}) {
    final maxHr = (ageYears != null && ageYears >= 10 && ageYears <= 95)
        ? (220 - ageYears).toDouble()
        : 190.0;
    final pct = bpm / maxHr;
    if (pct < 0.60) {
      return const HrZone(zone: 1, labelEn: 'Warm Up', labelId: 'Pemanasan');
    }
    if (pct < 0.70) {
      return const HrZone(zone: 2, labelEn: 'Easy', labelId: 'Santai');
    }
    if (pct < 0.80) {
      return const HrZone(zone: 3, labelEn: 'Aerobic', labelId: 'Aerobik');
    }
    if (pct < 0.90) {
      return const HrZone(zone: 4, labelEn: 'Threshold', labelId: 'Ambang');
    }
    return const HrZone(zone: 5, labelEn: 'Peak', labelId: 'Maksimal');
  }
}

/// Maps Android `ExerciseSessionRecord` integer type constants to Pacer `jenis`.
///
/// Reference Health Connect `ExerciseSessionRecord` constants:
/// - 8 = `EXERCISE_TYPE_BIKING`, 9 = `EXERCISE_TYPE_BIKING_STATIONARY`
/// - 37 = `EXERCISE_TYPE_HIKING`, 79 = `EXERCISE_TYPE_WALKING`
/// - 56 = `EXERCISE_TYPE_RUNNING`, 57 = `EXERCISE_TYPE_RUNNING_TREADMILL`
/// Unsupported types (yoga, swimming, strength, etc.) return `null`.
String? mapHealthConnectExerciseType(int hcType, {double? avgSpeedKmh}) {
  switch (hcType) {
    case 56:
    case 57:
      if (avgSpeedKmh != null && avgSpeedKmh > 0 && avgSpeedKmh < 8.5) {
        return 'joging';
      }
      return 'lari';
    case 79:
    case 37:
      return 'berjalan';
    case 8:
    case 9:
      return 'bersepeda';
    default:
      return null;
  }
}

/// Maps common smartwatch companion package IDs to user-friendly labels.
String friendlySourceAppName(String? rawPackageOrLabel) {
  final raw = (rawPackageOrLabel ?? '').trim();
  if (raw.isEmpty) return 'Health Connect';
  final lower = raw.toLowerCase();
  if (lower.contains('shealth') || lower.contains('samsung')) {
    return 'Samsung Health';
  }
  if (lower == 'com.google.android.apps.fitness' ||
      lower.contains('google.fit')) {
    return 'Google Fit';
  }
  if (lower.contains('fitbit')) return 'Fitbit';
  if (lower.contains('garmin')) return 'Garmin Connect';
  if (lower.contains('xiaomi') || lower.contains('mi.health')) {
    return 'Mi Fitness';
  }
  if (lower.contains('huami') || lower.contains('zepp')) return 'Zepp';
  if (lower.contains('huawei')) return 'Huawei Health';
  if (lower.contains('polar')) return 'Polar Flow';
  if (lower.contains('coros')) return 'COROS';
  if (lower.contains('strava')) return 'Strava';
  if (lower == 'dev.lemondeft.pacer') return 'Pacer';
  if (!raw.contains('.')) return raw;
  final seg = raw.split('.').last.trim();
  if (seg.isEmpty) return 'Health Connect';
  return '${seg[0].toUpperCase()}${seg.substring(1)}';
}
