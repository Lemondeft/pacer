import 'dart:async';

import 'package:pacer/src/aktivitas/activity_model.dart';
import 'package:pacer/src/cache/pacer_cache.dart';
import 'package:pacer/src/demo/pacer_dummy_data.dart';
import 'package:pacer/src/local/local_store.dart';
import 'package:pacer/src/local/swr_helper.dart' show isDemoUserId;
import 'package:pacer/src/sync/connectivity_service.dart';
import 'package:pacer/src/sync/sync_engine.dart';
import 'package:pacer/src/wearables/health_connect_provider.dart';
import 'package:pacer/src/wearables/wearable_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// Summary of one Health Connect → Pacer sync pass.
class WearableImportSummary {
  final int imported;
  final int enriched;
  final int skipped;
  final DateTime syncedAt;

  const WearableImportSummary({
    required this.imported,
    required this.enriched,
    required this.skipped,
    required this.syncedAt,
  });

  bool get hasChanges => imported > 0 || enriched > 0;
}

/// Coordinates Health Connect workout import, overlap HR enrichment, and
/// optional auto-export back to Health Connect for Pacer-recorded runs.
class WearableSyncService {
  static const String pacerPackageName = 'dev.lemondeft.pacer';
  static const String _prefAutoExport = 'pacer.hc.auto_export';
  static const String _prefLastSyncAt = 'pacer.hc.last_sync_at';

  final HealthConnectProvider _provider;
  final LocalStore? _storeOverride;
  final SyncEngine? _syncOverride;

  WearableSyncService({
    HealthConnectProvider? provider,
    LocalStore? store,
    SyncEngine? sync,
  }) : _provider = provider ?? PlatformHealthConnectProvider.platformDefault(),
       _storeOverride = store,
       _syncOverride = sync;

  LocalStore get _store => _storeOverride ?? LocalStore.instance;
  SyncEngine get _sync => _syncOverride ?? SyncEngine.instance;

  static Future<bool> isAutoExportEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_prefAutoExport) ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> setAutoExportEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefAutoExport, enabled);
    } catch (_) {}
  }

  static Future<DateTime?> getLastSyncAt() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefLastSyncAt);
      return raw == null ? null : DateTime.tryParse(raw)?.toUtc();
    } catch (_) {
      return null;
    }
  }

  /// Imports smartwatch workouts recorded since the previous sync watermark
  /// (with a 2-hour overlap buffer) or [lookback] on first sync.
  Future<WearableImportSummary> syncFromHealthConnect({
    required String userId,
    Duration lookback = const Duration(days: 14),
    bool isDemo = false,
  }) async {
    final now = DateTime.now().toUtc();
    final lastSync = await getLastSyncAt();
    final since = lastSync != null
        ? lastSync.subtract(const Duration(hours: 2))
        : now.subtract(lookback);

    final records = await _provider.readRecentWorkouts(
      since: since,
      until: now,
    );

    var imported = 0;
    var enriched = 0;
    var skipped = 0;

    for (final r in records) {
      if (r.sourceApp == pacerPackageName || r.durasiS < 30) {
        skipped++;
        continue;
      }

      final existingExt = await _store.findActivityByExternalId(
        userId,
        ActivitySource.healthConnect,
        r.externalId,
      );
      if (existingExt != null) {
        skipped++;
        continue;
      }

      final overlap = await _store.findOverlappingActivity(
        userId,
        r.mulaiAt,
        r.selesaiAt,
      );
      if (overlap != null) {
        final needsAvg = r.avgHrBpm != null && overlap.avgHrBpm == null;
        final needsMax = r.maxHrBpm != null && overlap.maxHrBpm == null;
        if (needsAvg || needsMax) {
          await _store.enrichActivityHeartRate(
            overlap.id,
            avgHrBpm: r.avgHrBpm,
            maxHrBpm: r.maxHrBpm,
            sourceApp: overlap.sourceApp ?? r.sourceLabel,
          );
          if (isDemo || isDemoUserId(userId)) {
            PacerDummyData.enrichDemoActivityHeartRate(
              overlap.id,
              avgHrBpm: r.avgHrBpm,
              maxHrBpm: r.maxHrBpm,
            );
          }
          enriched++;
        } else {
          skipped++;
        }
        continue;
      }

      final newId = const Uuid().v4();
      final reboundPoints = <RutePoint>[
        for (var i = 0; i < r.routePoints.length; i++)
          RutePoint(
            aktivitasId: newId,
            urutan: i,
            lat: r.routePoints[i].lat,
            lng: r.routePoints[i].lng,
            elevasiM: r.routePoints[i].elevasiM,
            kecepatanMs: r.routePoints[i].kecepatanMs,
            direkamAt: r.routePoints[i].direkamAt,
            hrBpm: r.routePoints[i].hrBpm,
          ),
      ];

      final saved = await _store.finalizeRunAtomic(
        id: newId,
        userId: userId,
        jenis: r.jenis,
        mulaiAt: r.mulaiAt,
        selesaiAt: r.selesaiAt,
        durasiS: r.durasiS,
        jarakM: r.jarakM,
        allPoints: reboundPoints,
        cadenceSpm: r.cadenceSpm,
        avgHrBpm: r.avgHrBpm,
        maxHrBpm: r.maxHrBpm,
        source: ActivitySource.healthConnect,
        sourceApp: r.sourceLabel,
        externalId: r.externalId,
      );

      if (isDemo || isDemoUserId(userId)) {
        PacerDummyData.recordDemoActivity(saved, routePoints: reboundPoints);
      }
      imported++;
    }

    if (imported > 0 || enriched > 0) {
      PacerCache.instance.invalidatePrefix('activities_');
      PacerCache.instance.invalidatePrefix('streak_');
      PacerCache.instance.invalidatePrefix('leaderboard_');
      PacerCache.instance.invalidatePrefix('statistik_');
      if (!isDemo && !isDemoUserId(userId)) {
        await _sync.refreshCounts(userId: userId);
        if (ConnectivityService.instance.value) {
          unawaited(_sync.triggerSync(userId: userId));
        }
      }
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefLastSyncAt, now.toIso8601String());
    } catch (_) {}

    return WearableImportSummary(
      imported: imported,
      enriched: enriched,
      skipped: skipped,
      syncedAt: now,
    );
  }

  /// Exports a finished Pacer-recorded workout to Health Connect when the user
  /// enabled Auto-Export and granted write permission. Never throws.
  Future<bool> exportToHealthConnectIfEnabled({
    required Activity activity,
    required List<RutePoint> routePoints,
    required int caloriesKcal,
  }) async {
    if (activity.source != ActivitySource.pacer) return false;
    try {
      if (!await isAutoExportEnabled()) return false;
      final avail = await _provider.checkAvailability();
      if (avail != HealthConnectAvailability.available) return false;
      final perms = await _provider.getGrantedPermissions();
      if (!perms.canExport) return false;
      return await _provider.writeWorkout(
        activity: activity,
        routePoints: routePoints,
        caloriesKcal: caloriesKcal,
      );
    } catch (_) {
      return false;
    }
  }
}
