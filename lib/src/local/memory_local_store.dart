import 'package:uuid/uuid.dart';

import 'package:pacer/src/aktivitas/activity_model.dart';
import 'package:pacer/src/auth/user_model.dart';
import 'package:pacer/src/challenge/challenge_model.dart';
import 'package:pacer/src/chat/chat_model.dart';
import 'package:pacer/src/leaderboard/leaderboard_model.dart';
import 'package:pacer/src/local/local_helpers.dart';
import 'package:pacer/src/local/local_models.dart';
import 'package:pacer/src/local/local_store.dart';
import 'package:pacer/src/local/swr_helper.dart' show isDemoUserId;
import 'package:pacer/src/notifications/notification_model.dart';
import 'package:pacer/src/teams/team_model.dart';

/// In-memory [LocalStore] fallback used before disk initialization and in
/// widget tests that pump screens without opening SQLite.
class MemoryLocalStore implements LocalStore {
  String? _lastUserId;
  final Map<String, DateTime> _syncMeta = {};
  final Map<String, UserProfile> _profiles = {};
  final Map<String, String> _languages = {};
  final Map<String, String> _emails = {};
  final Map<String, LocalActivity> _activities = {};
  final Map<String, List<RutePoint>> _routes = {};
  final Map<String, ({double jarakM, int waktuS})> _stats = {};
  final Map<String, ({int berjalan, DateTime? terakhir})> _streaks = {};
  final Map<String, Map<String, ({Team team, bool isMine})>> _teams = {};
  final Map<String, List<TeamRosterMember>> _rosters = {};
  final Map<String, List<LocalCoachRow>> _coachRows = {};
  final Map<String, List<Challenge>> _challenges = {};
  final Map<String, Map<String, PartisipasiChallenge>> _participations = {};
  final Map<String, List<AppNotification>> _notifications = {};
  final Map<String, List<Leaderboard>> _leaderboards = {};
  final Map<String, List<({Peringkat entry, String nama})>> _lbEntries = {};
  final Map<String, Set<String>> _lbScopes = {};
  final Map<String, Map<String, LocalChatMessage>> _chats = {};
  final List<OutboxItem> _outbox = [];
  int _nextOutboxId = 1;

  @override
  Future<void> close() async {}

  @override
  Future<String?> getLastUserId() async => _lastUserId;

  @override
  Future<void> setLastUserId(String? userId) async {
    _lastUserId = userId;
  }

  @override
  Future<void> setSyncTimestamp(String key, DateTime at) async {
    _syncMeta[key] = at;
  }

  @override
  Future<DateTime?> getSyncTimestamp(String key) async => _syncMeta[key];

  @override
  Future<void> wipeUserData(String userId) async {
    if (_lastUserId == userId) _lastUserId = null;
    _profiles.remove(userId);
    _languages.remove(userId);
    _emails.remove(userId);
    final removedActivityIds = <String>[
      for (final entry in _activities.entries)
        if (entry.value.activity.userId == userId) entry.key,
    ];
    for (final actId in removedActivityIds) {
      _activities.remove(actId);
      _routes.remove(actId);
      _syncMeta.remove('route_$actId');
    }
    _stats.removeWhere((k, _) => k.startsWith('${userId}_'));
    _streaks.remove(userId);
    _teams.remove(userId);
    _rosters.removeWhere((k, _) => k.startsWith('${userId}_'));
    _coachRows.removeWhere((k, _) => k.startsWith('${userId}_'));
    _challenges.remove(userId);
    _participations.remove(userId);
    _notifications.remove(userId);
    _leaderboards.remove(userId);
    _lbEntries.removeWhere((k, _) => k.startsWith('${userId}_'));
    _lbScopes.removeWhere((k, _) => k.startsWith('${userId}_'));
    _chats.removeWhere((k, _) => k.startsWith('${userId}_'));
    _outbox.removeWhere((o) => o.userId == userId);
    _syncMeta.removeWhere((k, _) => k.contains(userId));
  }

  @override
  Future<UserProfile?> getProfile(String userId) async => _profiles[userId];

  @override
  Future<String?> getLanguage(String userId) async => _languages[userId];

  @override
  Future<String?> getEmail(String userId) async => _emails[userId];

  @override
  Future<void> upsertProfile(
    UserProfile profile, {
    String? language,
    String? email,
  }) async {
    _profiles[profile.id] = profile;
    if (language != null) _languages[profile.id] = language;
    if (email != null) _emails[profile.id] = email;
  }

  @override
  Future<void> queueProfileUpdate(
    String userId,
    Map<String, dynamic> patch,
  ) async {
    _profiles[userId] = applyProfilePatch(_profiles[userId], userId, patch);
    final idx = _outbox.indexWhere(
      (o) =>
          o.userId == userId &&
          o.opType == OutboxOp.updateProfile &&
          o.status == SyncState.pending,
    );
    if (idx >= 0) {
      final merged = {..._outbox[idx].payload, ...patch};
      final old = _outbox[idx];
      _outbox[idx] = OutboxItem(
        id: old.id,
        userId: userId,
        opType: old.opType,
        entityId: old.entityId,
        payload: merged,
        status: SyncState.pending,
        attempts: 0,
        nextRetryAt: null,
        lastError: null,
        createdAt: old.createdAt,
      );
      return;
    }
    _enqueue(
      userId: userId,
      opType: OutboxOp.updateProfile,
      entityId: userId,
      payload: Map<String, dynamic>.from(patch),
    );
  }

  @override
  Future<void> queueLanguageUpdate(String userId, String langCode) async {
    _languages[userId] = langCode;
    _outbox.removeWhere(
      (o) =>
          o.userId == userId &&
          o.opType == OutboxOp.updateLanguage &&
          o.status == SyncState.pending,
    );
    _enqueue(
      userId: userId,
      opType: OutboxOp.updateLanguage,
      entityId: userId,
      payload: {'language': langCode},
    );
  }

  @override
  Future<void> saveDraftStart({
    required String id,
    required String userId,
    required String jenis,
    required DateTime mulaiAt,
  }) async {
    _activities[id] = LocalActivity(
      activity: Activity(
        id: id,
        userId: userId,
        jenis: jenis,
        mulaiAt: mulaiAt,
        durasiS: 0,
        jarakM: 0,
      ),
      status: RunStatus.draft,
      syncState: SyncState.pending,
      updatedAt: DateTime.now().toUtc(),
    );
    _routes[id] = [];
  }

  @override
  Future<void> checkpointDraft({
    required String id,
    required int elapsedS,
    required double distanceM,
    required List<RutePoint> newPoints,
  }) async {
    final existing = _activities[id];
    if (existing == null || existing.status != RunStatus.draft) return;
    _activities[id] = LocalActivity(
      activity: Activity(
        id: id,
        userId: existing.activity.userId,
        jenis: existing.activity.jenis,
        mulaiAt: existing.activity.mulaiAt,
        durasiS: elapsedS,
        jarakM: distanceM,
      ),
      status: RunStatus.draft,
      syncState: SyncState.pending,
      updatedAt: DateTime.now().toUtc(),
    );
    if (newPoints.isNotEmpty) {
      final list = List<RutePoint>.from(_routes[id] ?? const []);
      for (final p in newPoints) {
        final existingIdx = list.indexWhere((e) => e.urutan == p.urutan);
        if (existingIdx >= 0) {
          list[existingIdx] = p;
        } else {
          list.add(p);
        }
      }
      _routes[id] = list..sort((a, b) => a.urutan.compareTo(b.urutan));
    }
  }

  @override
  Future<void> updateDraftSport(String id, String jenis) async {
    final existing = _activities[id];
    if (existing == null || existing.status != RunStatus.draft) return;
    _activities[id] = LocalActivity(
      activity: existing.activity.copyWith(jenis: jenis),
      status: existing.status,
      syncState: existing.syncState,
      statistikApplied: existing.statistikApplied,
      updatedAt: DateTime.now().toUtc(),
    );
  }

  @override
  Future<ActiveDraftRun?> loadActiveDraft(String userId) async {
    final drafts =
        _activities.values
            .where(
              (a) =>
                  a.activity.userId == userId && a.status == RunStatus.draft,
            )
            .toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (drafts.isEmpty) return null;
    final item = drafts.first;
    final pts = List<RutePoint>.from(_routes[item.activity.id] ?? const []);
    return ActiveDraftRun(
      id: item.activity.id,
      userId: userId,
      jenis: item.activity.jenis,
      mulaiAt: item.activity.mulaiAt ?? DateTime.now().toUtc(),
      elapsedS: item.activity.durasiS ?? 0,
      distanceM: item.activity.jarakM ?? 0,
      points: pts,
    );
  }

  @override
  Future<void> discardDraft(String id) async {
    _activities.remove(id);
    _routes.remove(id);
    _outbox.removeWhere(
      (o) => o.opType == OutboxOp.syncActivity && o.entityId == id,
    );
  }

  @override
  Future<Activity> finalizeRunAtomic({
    required String id,
    required String userId,
    required String jenis,
    required DateTime mulaiAt,
    required DateTime selesaiAt,
    required int durasiS,
    required double jarakM,
    required List<RutePoint> allPoints,
    List<String>? challengeIds,
    String? suggestedSport,
    String? validationStatus,
    int? cadenceSpm,
    Map<String, dynamic>? osMotionSummary,
    int? avgHrBpm,
    int? maxHrBpm,
    String source = ActivitySource.pacer,
    String? sourceApp,
    String? externalId,
  }) async {
    final activity = Activity(
      id: id,
      userId: userId,
      jenis: jenis,
      mulaiAt: mulaiAt.toUtc(),
      selesaiAt: selesaiAt.toUtc(),
      durasiS: durasiS,
      jarakM: jarakM,
      challengeIds: challengeIds,
      suggestedSport: suggestedSport,
      validationStatus: validationStatus,
      cadenceSpm: cadenceSpm,
      osMotionSummary: osMotionSummary,
      avgHrBpm: avgHrBpm,
      maxHrBpm: maxHrBpm,
      source: source,
      sourceApp: sourceApp,
      externalId: externalId,
    );
    _activities[id] = LocalActivity(
      activity: activity,
      status: RunStatus.finished,
      syncState: SyncState.pending,
      statistikApplied: false,
      updatedAt: DateTime.now().toUtc(),
    );
    _routes[id] = List<RutePoint>.from(allPoints);
    _outbox.removeWhere(
      (o) => o.opType == OutboxOp.syncActivity && o.entityId == id,
    );
    _enqueue(
      userId: userId,
      opType: OutboxOp.syncActivity,
      entityId: id,
      payload: activity.toJson(),
    );
    return activity;
  }

  @override
  Future<Activity?> findActivityByExternalId(
    String userId,
    String source,
    String externalId,
  ) async {
    for (final item in _activities.values) {
      final a = item.activity;
      if (a.userId == userId &&
          a.source == source &&
          a.externalId == externalId) {
        return a;
      }
    }
    return null;
  }

  @override
  Future<Activity?> findOverlappingActivity(
    String userId,
    DateTime startUtc,
    DateTime endUtc, {
    double minOverlapRatio = 0.6,
  }) async {
    final startMs = startUtc.toUtc().millisecondsSinceEpoch;
    final endMs = endUtc.toUtc().millisecondsSinceEpoch;
    if (endMs <= startMs) return null;
    final durNewMs = endMs - startMs;
    for (final item in _activities.values) {
      if (item.status != RunStatus.finished) continue;
      final a = item.activity;
      if (a.userId != userId || a.mulaiAt == null || a.selesaiAt == null) {
        continue;
      }
      final aStartMs = a.mulaiAt!.toUtc().millisecondsSinceEpoch;
      final aEndMs = a.selesaiAt!.toUtc().millisecondsSinceEpoch;
      if (aEndMs <= aStartMs) continue;
      final overlapMs =
          (endMs < aEndMs ? endMs : aEndMs) -
          (startMs > aStartMs ? startMs : aStartMs);
      if (overlapMs <= 0) continue;
      final minDurMs = durNewMs < (aEndMs - aStartMs)
          ? durNewMs
          : (aEndMs - aStartMs);
      if (overlapMs / minDurMs >= minOverlapRatio) return a;
    }
    return null;
  }

  @override
  Future<void> enrichActivityHeartRate(
    String aktivitasId, {
    int? avgHrBpm,
    int? maxHrBpm,
    String? sourceApp,
  }) async {
    final existing = _activities[aktivitasId];
    if (existing == null) return;
    final updated = existing.activity.copyWith(
      avgHrBpm: avgHrBpm ?? existing.activity.avgHrBpm,
      maxHrBpm: maxHrBpm ?? existing.activity.maxHrBpm,
      sourceApp: sourceApp ?? existing.activity.sourceApp,
    );
    final isDemo = isDemoUserId(updated.userId);
    _activities[aktivitasId] = LocalActivity(
      activity: updated,
      status: existing.status,
      syncState: isDemo ? existing.syncState : SyncState.pending,
      statistikApplied: existing.statistikApplied,
      updatedAt: DateTime.now().toUtc(),
    );
    if (!isDemo) {
      _outbox.removeWhere(
        (o) =>
            o.opType == OutboxOp.syncActivity &&
            o.entityId == aktivitasId &&
            o.status == SyncState.pending,
      );
      _enqueue(
        userId: updated.userId,
        opType: OutboxOp.syncActivity,
        entityId: aktivitasId,
        payload: updated.toJson(),
      );
    }
  }

  @override
  Future<LocalActivity?> getActivity(String id) async => _activities[id];

  @override
  Future<void> updateActivityValidation(
    String id, {
    String? jenis,
    String? suggestedSport,
    bool clearSuggestedSport = false,
    String? validationStatus,
    int? cadenceSpm,
  }) async {
    final existing = _activities[id];
    if (existing == null) return;
    final updated = existing.activity.copyWith(
      jenis: jenis,
      suggestedSport: suggestedSport,
      clearSuggestedSport: clearSuggestedSport,
      validationStatus: validationStatus,
      cadenceSpm: cadenceSpm,
    );
    _activities[id] = LocalActivity(
      activity: updated,
      status: existing.status,
      syncState: existing.syncState,
      statistikApplied: existing.statistikApplied,
      updatedAt: DateTime.now().toUtc(),
    );
    for (var i = 0; i < _outbox.length; i++) {
      final item = _outbox[i];
      if (item.opType == OutboxOp.syncActivity &&
          item.entityId == id &&
          item.status == SyncState.pending) {
        _outbox[i] = OutboxItem(
          id: item.id,
          userId: item.userId,
          opType: item.opType,
          entityId: item.entityId,
          payload: updated.toJson(),
          status: item.status,
          attempts: item.attempts,
          nextRetryAt: item.nextRetryAt,
          lastError: item.lastError,
          createdAt: item.createdAt,
        );
      }
    }
  }

  @override
  Future<List<LocalActivity>> listActivities(
    String userId, {
    int limit = 50,
  }) async {
    final list =
        _activities.values
            .where(
              (a) =>
                  a.activity.userId == userId && a.status == RunStatus.finished,
            )
            .toList()
          ..sort((a, b) {
            final am = a.activity.mulaiAt ?? DateTime.fromMillisecondsSinceEpoch(0);
            final bm = b.activity.mulaiAt ?? DateTime.fromMillisecondsSinceEpoch(0);
            return bm.compareTo(am);
          });
    if (list.length <= limit) return list;
    return list.sublist(0, limit);
  }

  @override
  Future<void> mergeRemoteActivities(
    String userId,
    List<Activity> remote, {
    bool pruneDeleted = false,
    int? pageLimit,
  }) async {
    final pendingDeleteIds = {
      for (final o in _outbox)
        if (o.userId == userId &&
            o.opType == OutboxOp.deleteActivity &&
            o.status == SyncState.pending)
          o.entityId,
    };
    final remoteIds = <String>{for (final a in remote) a.id};
    for (final a in remote) {
      if (pendingDeleteIds.contains(a.id)) continue;
      final existing = _activities[a.id];
      if (existing != null &&
          (existing.syncState != SyncState.synced ||
              existing.status == RunStatus.draft)) {
        continue;
      }
      _activities[a.id] = LocalActivity(
        activity: a,
        status: a.selesaiAt == null && existing?.status == RunStatus.draft
            ? RunStatus.draft
            : RunStatus.finished,
        syncState: SyncState.synced,
        statistikApplied: true,
        updatedAt: DateTime.now().toUtc(),
      );
    }
    if (pruneDeleted) {
      final isCompleteList = pageLimit == null || remote.length < pageLimit;
      DateTime? oldestRemoteMulai;
      if (!isCompleteList) {
        for (final a in remote) {
          final m = a.mulaiAt?.toUtc();
          if (m == null) continue;
          if (oldestRemoteMulai == null || m.isBefore(oldestRemoteMulai)) {
            oldestRemoteMulai = m;
          }
        }
      }
      final staleIds = <String>[];
      for (final entry in _activities.entries) {
        final local = entry.value;
        if (local.activity.userId != userId) continue;
        if (local.syncState != SyncState.synced ||
            local.status == RunStatus.draft) {
          continue;
        }
        if (remoteIds.contains(entry.key)) continue;
        if (!isCompleteList) {
          if (oldestRemoteMulai == null) continue;
          final localMulai = local.activity.mulaiAt?.toUtc();
          if (localMulai == null || localMulai.isBefore(oldestRemoteMulai)) {
            continue;
          }
        }
        staleIds.add(entry.key);
      }
      for (final id in staleIds) {
        _activities.remove(id);
        _routes.remove(id);
      }
    }
  }

  @override
  Future<void> deleteActivityLocal(String id) async {
    final existing = _activities.remove(id);
    _routes.remove(id);
    _outbox.removeWhere(
      (o) => o.opType == OutboxOp.syncActivity && o.entityId == id,
    );
    if (existing != null &&
        existing.status == RunStatus.finished &&
        existing.syncState == SyncState.synced) {
      await _applyChallengeDelta(
        existing.activity.userId,
        existing.activity,
        sign: -1,
      );
    }
  }

  @override
  Future<void> queueDeleteActivityLocal(String userId, String id) async {
    final demo = isDemoUserId(userId);
    final hadPendingCreate = _outbox.any(
      (o) =>
          o.userId == userId &&
          o.opType == OutboxOp.syncActivity &&
          o.entityId == id &&
          o.status == SyncState.pending,
    );
    final existing = _activities[id];
    final wasSynced = existing == null || existing.syncState == SyncState.synced;
    await deleteActivityLocal(id);
    if (!demo && !hadPendingCreate && wasSynced) {
      _outbox.removeWhere(
        (o) =>
            o.userId == userId &&
            o.opType == OutboxOp.deleteActivity &&
            o.entityId == id &&
            o.status == SyncState.pending,
      );
      _enqueue(
        userId: userId,
        opType: OutboxOp.deleteActivity,
        entityId: id,
        payload: {'id': id},
      );
    }
  }

  @override
  Future<List<RutePoint>> getRoutePoints(String aktivitasId) async =>
      List<RutePoint>.from(_routes[aktivitasId] ?? const []);

  @override
  Future<void> saveRoutePoints(
    String aktivitasId,
    List<RutePoint> points,
  ) async {
    if (points.isEmpty) return;
    _routes[aktivitasId] = List<RutePoint>.from(points);
  }

  @override
  Future<void> saveStatistikBaseline(
    String userId,
    String periode,
    double jarakM,
    int waktuS,
  ) async {
    _stats['${userId}_$periode'] = (jarakM: jarakM, waktuS: waktuS);
  }

  @override
  Future<({double jarakM, int waktuS})?> getStatistikEffective(
    String userId,
    String periode,
  ) async {
    return computeEffectiveStatistik(
      baseline: _stats['${userId}_$periode'],
      activities: _activities.values
          .where((a) => a.activity.userId == userId)
          .toList(),
      periode: periode,
    );
  }

  @override
  Future<void> saveStreakBaseline(
    String userId,
    int berjalan,
    DateTime? terakhir,
  ) async {
    _streaks[userId] = (berjalan: berjalan, terakhir: terakhir);
  }

  @override
  Future<({int berjalan, DateTime? terakhir})?> getStreakEffective(
    String userId,
  ) async {
    return computeEffectiveStreak(
      baseline: _streaks[userId],
      activities: _activities.values
          .where((a) => a.activity.userId == userId)
          .toList(),
    );
  }

  @override
  Future<void> saveTeams(
    String userId,
    List<Team> teams, {
    required bool isMine,
    bool replaceAll = false,
  }) async {
    final map = _teams.putIfAbsent(userId, () => {});
    if (replaceAll) {
      final keepIds = teams.map((t) => t.id).toSet();
      map.removeWhere((id, _) => !keepIds.contains(id));
    }
    if (isMine) {
      final mineIds = teams.map((t) => t.id).toSet();
      for (final entry in map.entries.toList()) {
        if (!mineIds.contains(entry.key) && entry.value.isMine) {
          map[entry.key] = (team: entry.value.team, isMine: false);
        }
      }
    }
    for (final t in teams) {
      final prev = map[t.id];
      final merged = t.memberCount != null || prev?.team.memberCount == null
          ? t
          : t.copyWith(memberCount: prev!.team.memberCount);
      map[t.id] = (team: merged, isMine: isMine || (prev?.isMine ?? false));
    }
  }

  @override
  Future<List<Team>> getTeams(String userId, {bool mineOnly = false}) async {
    final entries = (_teams[userId]?.values ?? const [])
        .where((e) => !mineOnly || e.isMine)
        .map((e) => e.team)
        .toList()
      ..sort(
        (a, b) => (b.createdAt ?? DateTime(0)).compareTo(
          a.createdAt ?? DateTime(0),
        ),
      );
    return entries;
  }

  @override
  Future<Team?> getTeam(String userId, String teamId) async =>
      _teams[userId]?[teamId]?.team;

  @override
  Future<void> deleteTeamLocal(String userId, String teamId) async {
    _teams[userId]?.remove(teamId);
    _rosters.remove('${userId}_$teamId');
  }

  @override
  Future<void> setTeamMembershipLocal(
    String userId,
    String teamId, {
    bool? isMine,
    int memberCountDelta = 0,
  }) async {
    final existing = _teams[userId]?[teamId];
    if (existing == null) return;
    final currentCount = existing.team.memberCount;
    final nextCount = currentCount == null
        ? null
        : (currentCount + memberCountDelta).clamp(0, 1000000);
    _teams[userId]![teamId] = (
      team: existing.team.copyWith(
        memberCount: nextCount,
        clearExpiresAt: nextCount != null && nextCount >= 2,
      ),
      isMine: isMine ?? existing.isMine,
    );
  }

  @override
  Future<void> saveTeamRoster(
    String userId,
    String teamId,
    List<TeamRosterMember> roster,
  ) async {
    _rosters['${userId}_$teamId'] = List.of(roster);
  }

  @override
  Future<List<TeamRosterMember>>
  getTeamRoster(String userId, String teamId) async =>
      List.of(_rosters['${userId}_$teamId'] ?? const []);

  @override
  Future<void> saveCoachRows(
    String userId,
    String teamId,
    String? challengeId,
    List<LocalCoachRow> rows,
  ) async {
    _coachRows['${userId}_${teamId}_${challengeId ?? ''}'] = List.of(rows);
  }

  @override
  Future<List<LocalCoachRow>?> getCoachRows(
    String userId,
    String teamId,
    String? challengeId,
  ) async {
    final hit = _coachRows['${userId}_${teamId}_${challengeId ?? ''}'];
    return hit == null ? null : List.of(hit);
  }

  @override
  Future<void> saveChallenges(String userId, List<Challenge> challenges) async {
    _challenges[userId] = List.of(challenges);
  }

  @override
  Future<List<Challenge>> getChallenges(String userId) async =>
      List.of(_challenges[userId] ?? const []);

  @override
  Future<void> saveParticipations(
    String userId,
    List<PartisipasiChallenge> list,
  ) async {
    final map = <String, PartisipasiChallenge>{
      for (final p in list)
        p.challengeId: PartisipasiChallenge(
          id: p.id,
          challengeId: p.challengeId,
          userId: p.userId,
          progressNilai: p.progressNilai,
          berhasil: p.berhasil,
          isActive: p.berhasil ? false : p.isActive,
          createdAt: p.createdAt,
        ),
    };
    final newJoinIds = <String>[];
    final sortedOutbox = _outbox.where((o) => o.userId == userId).toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    for (final o in sortedOutbox) {
      if (o.opType == OutboxOp.joinChallenge) {
        final rawCreated = o.payload['created_at'] as String?;
        if (!map.containsKey(o.entityId)) {
          newJoinIds.add(o.entityId);
          map[o.entityId] = PartisipasiChallenge(
            id: o.payload['id'] as String? ?? o.entityId,
            challengeId: o.entityId,
            userId: userId,
            isActive: true,
            createdAt: rawCreated != null
                ? DateTime.parse(rawCreated)
                : o.createdAt,
          );
        }
      } else if (o.opType == OutboxOp.leaveChallenge) {
        map.remove(o.entityId);
      }
    }
    _participations[userId] = map;
    for (final cid in newJoinIds) {
      _applyActivationSlot(userId, cid);
    }
    for (final o in sortedOutbox) {
      if (o.opType == OutboxOp.activateChallenge &&
          o.status != SyncState.synced) {
        _applyActivationSlot(userId, o.entityId);
      }
    }
  }

  @override
  Future<List<PartisipasiChallenge>> getParticipations(String userId) async {
    final baselines = _participations[userId]?.values.toList() ?? const [];
    if (baselines.isEmpty) return const [];
    final effective = computeEffectiveParticipations(
      baselines: baselines,
      challenges: await getChallenges(userId),
      activities: _activities.values
          .where((a) => a.activity.userId == userId)
          .toList(),
    );
    effective.sort(
      (a, b) =>
          (b.createdAt ?? DateTime(0)).compareTo(a.createdAt ?? DateTime(0)),
    );
    return effective;
  }

  @override
  Future<PartisipasiChallenge> queueJoinChallenge(
    String userId,
    String challengeId,
  ) async {
    final p = PartisipasiChallenge(
      id: const Uuid().v4(),
      challengeId: challengeId,
      userId: userId,
      createdAt: DateTime.now().toUtc(),
    );
    _participations.putIfAbsent(userId, () => {})[challengeId] = p;
    _applyActivationSlot(userId, challengeId);
    _outbox.removeWhere(
      (o) =>
          o.userId == userId &&
          (o.opType == OutboxOp.leaveChallenge ||
              o.opType == OutboxOp.joinChallenge) &&
          o.entityId == challengeId &&
          o.status == SyncState.pending,
    );
    _enqueue(
      userId: userId,
      opType: OutboxOp.joinChallenge,
      entityId: challengeId,
      payload: {
        'id': p.id,
        'challenge_id': challengeId,
        'created_at': p.createdAt!.toIso8601String(),
      },
    );
    return p;
  }

  @override
  Future<List<PartisipasiChallenge>> queueActivateChallenge(
    String userId,
    String challengeId,
  ) async {
    _applyActivationSlot(userId, challengeId);
    _outbox.removeWhere(
      (o) =>
          o.userId == userId &&
          o.opType == OutboxOp.activateChallenge &&
          o.entityId == challengeId &&
          o.status == SyncState.pending,
    );
    _enqueue(
      userId: userId,
      opType: OutboxOp.activateChallenge,
      entityId: challengeId,
      payload: {'challenge_id': challengeId},
    );
    return getParticipations(userId);
  }

  void _applyActivationSlot(String userId, String challengeId) {
    final map = _participations[userId];
    if (map == null) return;
    final target = map[challengeId];
    if (target == null || target.berhasil) return;
    final isTeamById = {
      for (final c in _challenges[userId] ?? const <Challenge>[])
        c.id: c.isTeamChallenge,
    };
    final targetIsTeam = isTeamById[challengeId] ?? false;
    for (final entry in map.entries.toList()) {
      final p = entry.value;
      if (p.challengeId == challengeId) {
        map[entry.key] = PartisipasiChallenge(
          id: p.id,
          challengeId: p.challengeId,
          userId: p.userId,
          progressNilai: p.progressNilai,
          berhasil: false,
          isActive: true,
          createdAt: p.createdAt,
        );
      } else if (!p.berhasil &&
          (isTeamById[p.challengeId] ?? false) == targetIsTeam &&
          p.isActive) {
        map[entry.key] = PartisipasiChallenge(
          id: p.id,
          challengeId: p.challengeId,
          userId: p.userId,
          progressNilai: p.progressNilai,
          berhasil: false,
          isActive: false,
          createdAt: p.createdAt,
        );
      }
    }
  }

  @override
  Future<void> applySyncedActivityChallengeDelta(
    String userId,
    Activity activity,
  ) => _applyChallengeDelta(userId, activity, sign: 1);

  Future<void> _applyChallengeDelta(
    String userId,
    Activity activity, {
    required int sign,
  }) async {
    final map = _participations[userId];
    if (map == null || map.isEmpty) return;
    final chalMap = {for (final c in await getChallenges(userId)) c.id: c};
    for (final entry in map.entries.toList()) {
      map[entry.key] = applyActivityDeltaToBaseline(
        baseline: entry.value,
        challenge: chalMap[entry.key],
        activity: activity,
        sign: sign,
      );
    }
  }

  @override
  Future<void> queueLeaveChallenge(String userId, String challengeId) async {
    _participations[userId]?.remove(challengeId);
    final hadPendingJoin = _outbox.any(
      (o) =>
          o.userId == userId &&
          o.opType == OutboxOp.joinChallenge &&
          o.entityId == challengeId &&
          o.status == SyncState.pending,
    );
    _outbox.removeWhere(
      (o) =>
          o.userId == userId &&
          (o.opType == OutboxOp.joinChallenge ||
              o.opType == OutboxOp.leaveChallenge) &&
          o.entityId == challengeId &&
          o.status == SyncState.pending,
    );
    if (!hadPendingJoin) {
      _enqueue(
        userId: userId,
        opType: OutboxOp.leaveChallenge,
        entityId: challengeId,
        payload: {'challenge_id': challengeId},
      );
    }
  }

  @override
  Future<void> saveLeaderboards(
    String userId,
    List<Leaderboard> boards,
  ) async {
    _leaderboards[userId] = List.of(boards);
  }

  @override
  Future<List<Leaderboard>> getLeaderboards(String userId) async =>
      List.of(_leaderboards[userId] ?? const []);

  @override
  Future<void> saveLeaderboardEntries(
    String userId,
    String leaderboardId,
    List<({Peringkat entry, String nama})> entries,
  ) async {
    _lbEntries['${userId}_$leaderboardId'] = List.of(entries);
  }

  @override
  Future<List<({Peringkat entry, String nama})>> getLeaderboardEntries(
    String userId,
    String leaderboardId,
  ) async => List.of(_lbEntries['${userId}_$leaderboardId'] ?? const []);

  @override
  Future<void> saveLeaderboardScope(
    String userId,
    String scope,
    Set<String> userIds,
  ) async {
    _lbScopes['${userId}_$scope'] = Set.of(userIds);
  }

  @override
  Future<Set<String>?> getLeaderboardScope(String userId, String scope) async {
    final hit = _lbScopes['${userId}_$scope'];
    return hit == null ? null : Set.of(hit);
  }

  @override
  Future<void> mergeChatMessages(
    String userId,
    String teamId,
    List<ChatMessage> remote,
  ) async {
    final deletedIds = {
      for (final o in _outbox)
        if (o.userId == userId &&
            o.opType == OutboxOp.deleteChat &&
            o.status == SyncState.pending)
          o.entityId,
    };
    final key = '${userId}_$teamId';
    final map = _chats.putIfAbsent(key, () => {});
    for (final m in remote) {
      if (deletedIds.contains(m.id)) continue;
      map[m.id] = LocalChatMessage(message: m, syncState: SyncState.synced);
    }
  }

  @override
  Future<List<LocalChatMessage>> getChatMessages(
    String userId,
    String teamId, {
    int limit = 100,
  }) async {
    final list = (_chats['${userId}_$teamId']?.values.toList() ?? const [])
      ..sort(
        (a, b) => (a.message.createdAt ?? DateTime(0)).compareTo(
          b.message.createdAt ?? DateTime(0),
        ),
      );
    if (list.length <= limit) return list;
    return list.sublist(list.length - limit);
  }

  @override
  Future<LocalChatMessage> queueChatMessage({
    required String id,
    required String teamId,
    required String userId,
    required String userNama,
    required String body,
    DateTime? createdAt,
  }) async {
    final demo = isDemoUserId(userId);
    final msg = LocalChatMessage(
      message: ChatMessage(
        id: id,
        teamId: teamId,
        userId: userId,
        userNama: userNama,
        body: body.trim(),
        createdAt: (createdAt ?? DateTime.now()).toUtc(),
      ),
      syncState: demo ? SyncState.synced : SyncState.pending,
    );
    _chats.putIfAbsent('${userId}_$teamId', () => {})[id] = msg;
    if (!demo) {
      _enqueue(
        userId: userId,
        opType: OutboxOp.sendChat,
        entityId: id,
        payload: {'id': id, 'team_id': teamId, 'body': body.trim()},
      );
    }
    return msg;
  }

  @override
  Future<void> markChatMessageSynced(
    String userId,
    String tempId,
    ChatMessage serverMsg,
  ) async {
    final map = _chats['${userId}_${serverMsg.teamId}'];
    if (map != null) {
      final old = map.remove(tempId);
      map[serverMsg.id] = LocalChatMessage(
        message: ChatMessage(
          id: serverMsg.id,
          teamId: serverMsg.teamId,
          userId: serverMsg.userId,
          userNama: serverMsg.userNama.isNotEmpty
              ? serverMsg.userNama
              : (old?.message.userNama ?? ''),
          body: serverMsg.body,
          createdAt: serverMsg.createdAt,
        ),
        syncState: SyncState.synced,
      );
    }
  }

  @override
  Future<void> deleteChatMessageLocal(
    String userId,
    String messageId, {
    bool queueRemoteDelete = true,
  }) async {
    final demo = isDemoUserId(userId);
    final hadPendingSend = _outbox.any(
      (o) =>
          o.userId == userId &&
          o.opType == OutboxOp.sendChat &&
          o.entityId == messageId &&
          o.status == SyncState.pending,
    );
    _outbox.removeWhere(
      (o) =>
          o.userId == userId &&
          o.opType == OutboxOp.sendChat &&
          o.entityId == messageId,
    );
    LocalChatMessage? removed;
    for (final entry in _chats.entries) {
      if (!entry.key.startsWith('${userId}_')) continue;
      final hit = entry.value.remove(messageId);
      if (hit != null) removed = hit;
    }
    final wasSynced = removed == null || removed.syncState == SyncState.synced;
    if (queueRemoteDelete && !demo && !hadPendingSend && wasSynced) {
      _outbox.removeWhere(
        (o) =>
            o.userId == userId &&
            o.opType == OutboxOp.deleteChat &&
            o.entityId == messageId &&
            o.status == SyncState.pending,
      );
      _enqueue(
        userId: userId,
        opType: OutboxOp.deleteChat,
        entityId: messageId,
        payload: {'id': messageId},
      );
    }
  }

  @override
  Future<List<OutboxItem>> getDueOutboxItems(
    String userId,
    DateTime now,
  ) async {
    return _outbox
        .where(
          (o) =>
              o.userId == userId &&
              o.status == SyncState.pending &&
              (o.nextRetryAt == null || !o.nextRetryAt!.isAfter(now)),
        )
        .toList()
      ..sort((a, b) => a.id.compareTo(b.id));
  }

  @override
  Future<List<OutboxItem>> getAllOutboxItems(String userId) async =>
      _outbox.where((o) => o.userId == userId).toList()
        ..sort((a, b) => a.id.compareTo(b.id));

  @override
  Future<int> getPendingOutboxCount(String userId) async => _outbox
      .where((o) => o.userId == userId && o.status != SyncState.synced)
      .length;

  @override
  Future<void> markOutboxSynced(
    int outboxId, {
    String? syncedActivityId,
    String? periode,
    double? baselineJarakM,
    int? baselineWaktuS,
    int? baselineStreak,
    DateTime? baselineStreakLast,
    bool markStatistikAppliedOnly = false,
    double? deltaJarakM,
    int? deltaWaktuS,
  }) async {
    final idx = _outbox.indexWhere((o) => o.id == outboxId);
    final item = idx >= 0 ? _outbox[idx] : null;
    if (syncedActivityId != null && _activities.containsKey(syncedActivityId)) {
      final old = _activities[syncedActivityId]!;
      if (markStatistikAppliedOnly) {
        _activities[syncedActivityId] = LocalActivity(
          activity: old.activity,
          status: old.status,
          syncState: SyncState.pending,
          statistikApplied: true,
          updatedAt: DateTime.now().toUtc(),
        );
        if (periode != null && item != null) {
          final key = '${item.userId}_$periode';
          final cur = _stats[key] ?? (jarakM: 0.0, waktuS: 0);
          _stats[key] = (
            jarakM: cur.jarakM + (deltaJarakM ?? 0),
            waktuS: cur.waktuS + (deltaWaktuS ?? 0),
          );
        }
        return;
      }
      _activities[syncedActivityId] = LocalActivity(
        activity: old.activity,
        status: old.status,
        syncState: SyncState.synced,
        statistikApplied: true,
        updatedAt: DateTime.now().toUtc(),
      );
      if (periode != null &&
          baselineJarakM != null &&
          baselineWaktuS != null) {
        _stats['${old.activity.userId}_$periode'] = (
          jarakM: baselineJarakM,
          waktuS: baselineWaktuS,
        );
      }
      if (baselineStreak != null) {
        _streaks[old.activity.userId] = (
          berjalan: baselineStreak,
          terakhir: baselineStreakLast,
        );
      }
    }
    if (idx >= 0) _outbox.removeAt(idx);
  }

  @override
  Future<void> markOutboxRetry(
    int outboxId, {
    required int attempts,
    required DateTime nextRetryAt,
    required String error,
  }) async {
    final idx = _outbox.indexWhere((o) => o.id == outboxId);
    if (idx < 0) return;
    final old = _outbox[idx];
    _outbox[idx] = OutboxItem(
      id: old.id,
      userId: old.userId,
      opType: old.opType,
      entityId: old.entityId,
      payload: old.payload,
      status: SyncState.pending,
      attempts: attempts,
      nextRetryAt: nextRetryAt,
      lastError: error,
      createdAt: old.createdAt,
    );
  }

  @override
  Future<void> markOutboxFailed(
    int outboxId, {
    required String error,
    String? entityActivityId,
    String? entityUserId,
    String? entityChatId,
  }) async {
    final idx = _outbox.indexWhere((o) => o.id == outboxId);
    if (idx >= 0) {
      final old = _outbox[idx];
      _outbox[idx] = OutboxItem(
        id: old.id,
        userId: old.userId,
        opType: old.opType,
        entityId: old.entityId,
        payload: old.payload,
        status: SyncState.failed,
        attempts: old.attempts + 1,
        nextRetryAt: null,
        lastError: error,
        createdAt: old.createdAt,
      );
    }
    if (entityActivityId != null && _activities.containsKey(entityActivityId)) {
      final old = _activities[entityActivityId]!;
      _activities[entityActivityId] = LocalActivity(
        activity: old.activity,
        status: old.status,
        syncState: SyncState.failed,
        statistikApplied: old.statistikApplied,
        updatedAt: DateTime.now().toUtc(),
      );
    }
    if (entityChatId != null && entityUserId != null) {
      for (final map in _chats.values) {
        if (map.containsKey(entityChatId)) {
          final old = map[entityChatId]!;
          map[entityChatId] = LocalChatMessage(
            message: old.message,
            syncState: SyncState.failed,
          );
        }
      }
    }
  }

  @override
  Future<void> retryFailedOutboxItems(String userId) async {
    for (var i = 0; i < _outbox.length; i++) {
      final o = _outbox[i];
      if (o.userId == userId && o.status == SyncState.failed) {
        _outbox[i] = OutboxItem(
          id: o.id,
          userId: o.userId,
          opType: o.opType,
          entityId: o.entityId,
          payload: o.payload,
          status: SyncState.pending,
          attempts: 0,
          nextRetryAt: null,
          lastError: null,
          createdAt: o.createdAt,
        );
        if (o.opType == OutboxOp.syncActivity &&
            _activities.containsKey(o.entityId)) {
          final old = _activities[o.entityId]!;
          _activities[o.entityId] = LocalActivity(
            activity: old.activity,
            status: old.status,
            syncState: SyncState.pending,
            statistikApplied: old.statistikApplied,
            updatedAt: DateTime.now().toUtc(),
          );
        }
      }
    }
  }

  @override
  Future<void> saveNotifications(
    String userId,
    List<AppNotification> items,
  ) async {
    _notifications[userId] = List<AppNotification>.of(items);
  }

  @override
  Future<List<AppNotification>> getNotifications(String userId) async {
    final list = List<AppNotification>.of(_notifications[userId] ?? const []);
    list.sort(
      (a, b) =>
          (b.createdAt ?? DateTime(0)).compareTo(a.createdAt ?? DateTime(0)),
    );
    return list;
  }

  @override
  Future<void> markNotificationReadLocal(
    String userId,
    String notificationId,
  ) async {
    final list = _notifications[userId];
    if (list == null) return;
    for (var i = 0; i < list.length; i++) {
      if (list[i].id == notificationId) {
        list[i] = list[i].copyWith(isRead: true);
      }
    }
  }

  @override
  Future<void> markAllNotificationsReadLocal(String userId) async {
    final list = _notifications[userId];
    if (list == null) return;
    for (var i = 0; i < list.length; i++) {
      list[i] = list[i].copyWith(isRead: true);
    }
  }

  @override
  Future<void> deleteNotificationLocal(
    String userId,
    String notificationId,
  ) async {
    _notifications[userId]?.removeWhere((n) => n.id == notificationId);
  }

  @override
  Future<void> clearNotificationsLocal(String userId) async {
    _notifications[userId]?.clear();
  }

  void _enqueue({
    required String userId,
    required String opType,
    required String entityId,
    required Map<String, dynamic> payload,
  }) {
    if (isDemoUserId(userId)) return;
    _outbox.add(
      OutboxItem(
        id: _nextOutboxId++,
        userId: userId,
        opType: opType,
        entityId: entityId,
        payload: payload,
        status: SyncState.pending,
        attempts: 0,
        nextRetryAt: null,
        lastError: null,
        createdAt: DateTime.now().toUtc(),
      ),
    );
  }
}
