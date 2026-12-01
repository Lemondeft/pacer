package com.example.pacer

import android.content.Intent
import android.net.Uri
import androidx.activity.result.ActivityResultLauncher
import androidx.health.connect.client.HealthConnectClient
import androidx.health.connect.client.PermissionController
import androidx.health.connect.client.permission.HealthPermission
import androidx.health.connect.client.records.DistanceRecord
import androidx.health.connect.client.records.ExerciseRoute
import androidx.health.connect.client.records.ExerciseRouteResult
import androidx.health.connect.client.records.ExerciseSessionRecord
import androidx.health.connect.client.records.HeartRateRecord
import androidx.health.connect.client.records.StepsRecord
import androidx.health.connect.client.records.TotalCaloriesBurnedRecord
import androidx.health.connect.client.records.metadata.Metadata
import androidx.health.connect.client.request.AggregateRequest
import androidx.health.connect.client.request.ReadRecordsRequest
import androidx.health.connect.client.time.TimeRangeFilter
import androidx.health.connect.client.units.Energy
import androidx.health.connect.client.units.Length
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.time.Instant
import java.time.ZoneId
import kotlin.math.roundToInt

/**
 * Android Health Connect (`androidx.health.connect:connect-client:1.1.0`) bridge
 * for importing smartwatch workouts, GPS routes, heart rate, and cadence into
 * Pacer and exporting Pacer sessions back to Health Connect.
 */
class HealthConnectBridge(private val activity: FlutterFragmentActivity) {
    companion object {
        private const val CHANNEL = "com.example.pacer/health_connect"
        private const val PROVIDER_PACKAGE = "com.google.android.apps.healthdata"
        private const val PERM_READ_ROUTE = "android.permission.health.READ_EXERCISE_ROUTES"
        private const val PERM_WRITE_ROUTE = "android.permission.health.WRITE_EXERCISE_ROUTE"
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var pendingPermResult: MethodChannel.Result? = null

    private val readPermissions: Set<String> = setOf(
        HealthPermission.getReadPermission(ExerciseSessionRecord::class),
        HealthPermission.getReadPermission(DistanceRecord::class),
        HealthPermission.getReadPermission(StepsRecord::class),
        HealthPermission.getReadPermission(HeartRateRecord::class),
        PERM_READ_ROUTE
    )

    private val writePermissions: Set<String> = setOf(
        HealthPermission.getWritePermission(ExerciseSessionRecord::class),
        HealthPermission.getWritePermission(DistanceRecord::class),
        HealthPermission.getWritePermission(HeartRateRecord::class),
        HealthPermission.getWritePermission(TotalCaloriesBurnedRecord::class),
        PERM_WRITE_ROUTE
    )

    // Registered during Activity construction (before Lifecycle.State.STARTED).
    private val permissionLauncher: ActivityResultLauncher<Set<String>> =
        activity.registerForActivityResult(
            PermissionController.createRequestPermissionResultContract()
        ) { granted ->
            val pending = pendingPermResult
            pendingPermResult = null
            pending?.success(permissionMap(granted))
        }

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "checkAvailability" -> result.success(checkAvailability())
                "openHealthConnectSettings" -> {
                    openSettings()
                    result.success(null)
                }
                "getGrantedPermissions" -> handleGetPermissions(result)
                "requestPermissions" -> {
                    val includeWrite = call.argument<Boolean>("includeWrite") ?: true
                    handleRequestPermissions(includeWrite, result)
                }
                "readRecentWorkouts" -> {
                    val sinceIso = call.argument<String>("sinceIso")
                    val untilIso = call.argument<String>("untilIso")
                    handleReadRecentWorkouts(sinceIso, untilIso, result)
                }
                "writeWorkout" -> {
                    @Suppress("UNCHECKED_CAST")
                    val args = call.arguments as? Map<String, Any?>
                    handleWriteWorkout(args, result)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun checkAvailability(): String {
        return when (HealthConnectClient.getSdkStatus(activity, PROVIDER_PACKAGE)) {
            HealthConnectClient.SDK_AVAILABLE -> "available"
            HealthConnectClient.SDK_UNAVAILABLE_PROVIDER_UPDATE_REQUIRED -> "not_installed"
            else -> "not_supported"
        }
    }

    private fun clientOrNull(): HealthConnectClient? {
        if (checkAvailability() != "available") return null
        return try {
            HealthConnectClient.getOrCreate(activity)
        } catch (_: Exception) {
            null
        }
    }

    private fun openSettings() {
        val status = HealthConnectClient.getSdkStatus(activity, PROVIDER_PACKAGE)
        val intent = if (status == HealthConnectClient.SDK_UNAVAILABLE_PROVIDER_UPDATE_REQUIRED) {
            Intent(
                Intent.ACTION_VIEW,
                Uri.parse("market://details?id=$PROVIDER_PACKAGE")
            ).setPackage("com.android.vending")
        } else {
            Intent(HealthConnectClient.ACTION_HEALTH_CONNECT_SETTINGS)
        }
        try {
            activity.startActivity(intent)
        } catch (_: Exception) {
            try {
                activity.startActivity(
                    Intent(
                        Intent.ACTION_VIEW,
                        Uri.parse("https://play.google.com/store/apps/details?id=$PROVIDER_PACKAGE")
                    )
                )
            } catch (_: Exception) {}
        }
    }

    private fun permissionMap(granted: Set<String>): Map<String, Boolean> {
        return mapOf(
            "readExercise" to granted.contains(HealthPermission.getReadPermission(ExerciseSessionRecord::class)),
            "readRoute" to granted.contains(PERM_READ_ROUTE),
            "readHeartRate" to granted.contains(HealthPermission.getReadPermission(HeartRateRecord::class)),
            "readDistance" to granted.contains(HealthPermission.getReadPermission(DistanceRecord::class)),
            "readSteps" to granted.contains(HealthPermission.getReadPermission(StepsRecord::class)),
            "writeExercise" to granted.contains(HealthPermission.getWritePermission(ExerciseSessionRecord::class))
        )
    }

    private fun handleGetPermissions(result: MethodChannel.Result) {
        val client = clientOrNull()
        if (client == null) {
            result.success(permissionMap(emptySet()))
            return
        }
        scope.launch {
            val map = try {
                val granted = client.permissionController.getGrantedPermissions()
                permissionMap(granted)
            } catch (_: Exception) {
                permissionMap(emptySet())
            }
            withContext(Dispatchers.Main) { result.success(map) }
        }
    }

    private fun handleRequestPermissions(includeWrite: Boolean, result: MethodChannel.Result) {
        val client = clientOrNull()
        if (client == null || pendingPermResult != null) {
            result.success(permissionMap(emptySet()))
            return
        }
        pendingPermResult = result
        val requested = if (includeWrite) readPermissions + writePermissions else readPermissions
        try {
            permissionLauncher.launch(requested)
        } catch (_: Exception) {
            pendingPermResult = null
            result.success(permissionMap(emptySet()))
        }
    }

    private fun handleReadRecentWorkouts(
        sinceIso: String?,
        untilIso: String?,
        result: MethodChannel.Result
    ) {
        val client = clientOrNull()
        if (client == null) {
            result.success(emptyList<Map<String, Any?>>())
            return
        }
        val since = try {
            if (sinceIso != null) Instant.parse(sinceIso) else Instant.now().minusSeconds(14L * 86400L)
        } catch (_: Exception) {
            Instant.now().minusSeconds(14L * 86400L)
        }
        val until = try {
            if (untilIso != null) Instant.parse(untilIso) else Instant.now()
        } catch (_: Exception) {
            Instant.now()
        }

        scope.launch {
            val sessionsOut = ArrayList<Map<String, Any?>>()
            try {
                val granted = client.permissionController.getGrantedPermissions()
                val canReadDist = granted.contains(HealthPermission.getReadPermission(DistanceRecord::class))
                val canReadHr = granted.contains(HealthPermission.getReadPermission(HeartRateRecord::class))
                val canReadSteps = granted.contains(HealthPermission.getReadPermission(StepsRecord::class))
                val canReadRoute = granted.contains(PERM_READ_ROUTE)

                var pageToken: String? = null
                do {
                    val response = client.readRecords(
                        ReadRecordsRequest(
                            recordType = ExerciseSessionRecord::class,
                            timeRangeFilter = TimeRangeFilter.between(since, until),
                            pageToken = pageToken
                        )
                    )
                    for (rec in response.records) {
                        val origin = rec.metadata.dataOrigin.packageName
                        if (origin == activity.packageName) continue
                        val start = rec.startTime
                        val end = rec.endTime
                        val durasiS = (end.epochSecond - start.epochSecond).toInt().coerceAtLeast(0)
                        if (durasiS < 30) continue

                        var jarakM = 0.0
                        var avgHrBpm: Int? = null
                        var maxHrBpm: Int? = null
                        var cadenceSpm: Int? = null

                        val metrics = buildSet {
                            if (canReadDist) add(DistanceRecord.DISTANCE_TOTAL)
                            if (canReadHr) {
                                add(HeartRateRecord.BPM_AVG)
                                add(HeartRateRecord.BPM_MAX)
                            }
                            if (canReadSteps) add(StepsRecord.COUNT_TOTAL)
                        }
                        if (metrics.isNotEmpty()) {
                            try {
                                val agg = client.aggregate(
                                    AggregateRequest(
                                        metrics = metrics,
                                        timeRangeFilter = TimeRangeFilter.between(start, end)
                                    )
                                )
                                jarakM = agg[DistanceRecord.DISTANCE_TOTAL]?.inMeters ?: 0.0
                                avgHrBpm = agg[HeartRateRecord.BPM_AVG]?.toInt()
                                maxHrBpm = agg[HeartRateRecord.BPM_MAX]?.toInt()
                                val stepsTotal = agg[StepsRecord.COUNT_TOTAL]
                                if (stepsTotal != null && stepsTotal > 0 && durasiS > 0) {
                                    cadenceSpm = ((stepsTotal.toDouble() / (durasiS / 60.0)).roundToInt())
                                        .coerceIn(20, 260)
                                }
                            } catch (_: Exception) {}
                        }

                        val routeOut = ArrayList<Map<String, Any?>>()
                        if (canReadRoute) {
                            val routeRes = rec.exerciseRouteResult
                            if (routeRes is ExerciseRouteResult.Data) {
                                for (pt in routeRes.exerciseRoute.route) {
                                    routeOut.add(
                                        mapOf(
                                            "lat" to pt.latitude,
                                            "lng" to pt.longitude,
                                            "elevasiM" to pt.altitude?.inMeters,
                                            "direkamAt" to pt.time.toString()
                                        )
                                    )
                                }
                            }
                        }

                        sessionsOut.add(
                            mapOf(
                                "externalId" to rec.metadata.id,
                                "sourceApp" to origin,
                                "exerciseType" to rec.exerciseType,
                                "mulaiAt" to start.toString(),
                                "selesaiAt" to end.toString(),
                                "durasiS" to durasiS,
                                "jarakM" to jarakM,
                                "avgHrBpm" to avgHrBpm,
                                "maxHrBpm" to maxHrBpm,
                                "cadenceSpm" to cadenceSpm,
                                "routePoints" to routeOut
                            )
                        )
                    }
                    pageToken = response.pageToken
                } while (pageToken != null)
            } catch (_: Exception) {
                // Non-fatal soft return so partial reads/UI stay responsive.
            }
            withContext(Dispatchers.Main) { result.success(sessionsOut) }
        }
    }

    private fun handleWriteWorkout(args: Map<String, Any?>?, result: MethodChannel.Result) {
        val client = clientOrNull()
        if (client == null || args == null) {
            result.success(false)
            return
        }
        val startStr = args["mulaiIso"] as? String
        val endStr = args["selesaiIso"] as? String
        val clientRecordId = args["id"] as? String
        if (startStr == null || endStr == null) {
            result.success(false)
            return
        }
        val start = try { Instant.parse(startStr) } catch (_: Exception) {
            result.success(false)
            return
        }
        val end = try { Instant.parse(endStr) } catch (_: Exception) {
            result.success(false)
            return
        }
        if (!end.isAfter(start)) {
            result.success(false)
            return
        }

        val zoneOffset = ZoneId.systemDefault().rules.getOffset(start)
        val jenis = args["jenis"] as? String ?: "lari"
        val exerciseType = when (jenis) {
            "bersepeda" -> ExerciseSessionRecord.EXERCISE_TYPE_BIKING
            "berjalan" -> ExerciseSessionRecord.EXERCISE_TYPE_WALKING
            else -> ExerciseSessionRecord.EXERCISE_TYPE_RUNNING
        }
        val jarakM = (args["jarakM"] as? Number)?.toDouble() ?: 0.0
        val calories = (args["caloriesKcal"] as? Number)?.toDouble() ?: 0.0
        val avgHr = (args["avgHrBpm"] as? Number)?.toLong()
        val maxHr = (args["maxHrBpm"] as? Number)?.toLong()
        @Suppress("UNCHECKED_CAST")
        val rawPts = args["routePoints"] as? List<Map<String, Any?>> ?: emptyList()

        scope.launch {
            val ok = try {
                val granted = client.permissionController.getGrantedPermissions()
                val canWriteExercise = granted.contains(HealthPermission.getWritePermission(ExerciseSessionRecord::class))
                if (!canWriteExercise) {
                    withContext(Dispatchers.Main) { result.success(false) }
                    return@launch
                }
                val canWriteRoute = granted.contains(PERM_WRITE_ROUTE)
                val canWriteDist = granted.contains(HealthPermission.getWritePermission(DistanceRecord::class))
                val canWriteCal = granted.contains(HealthPermission.getWritePermission(TotalCaloriesBurnedRecord::class))
                val canWriteHr = granted.contains(HealthPermission.getWritePermission(HeartRateRecord::class))

                val phoneDevice = androidx.health.connect.client.records.metadata.Device(
                    type = androidx.health.connect.client.records.metadata.Device.TYPE_PHONE
                )
                val meta = if (clientRecordId != null) {
                    Metadata.activelyRecorded(
                        clientRecordId = clientRecordId,
                        device = phoneDevice
                    )
                } else {
                    Metadata.activelyRecorded(device = phoneDevice)
                }

                val routeLocations = ArrayList<ExerciseRoute.Location>()
                val hrSamples = ArrayList<HeartRateRecord.Sample>()
                for (pt in rawPts) {
                    val lat = (pt["lat"] as? Number)?.toDouble() ?: continue
                    val lng = (pt["lng"] as? Number)?.toDouble() ?: continue
                    val ptIso = pt["direkamIso"] as? String
                    val rawTime = try {
                        if (ptIso != null) Instant.parse(ptIso) else start
                    } catch (_: Exception) {
                        start
                    }
                    // Health Connect enforces strict [startTime, endTime] bounds on route/HR points.
                    val clampedTime = when {
                        rawTime.isBefore(start) -> start
                        rawTime.isAfter(end) -> end
                        else -> rawTime
                    }
                    val altMeters = (pt["elevasiM"] as? Number)?.toDouble()
                    if (canWriteRoute) {
                        routeLocations.add(
                            ExerciseRoute.Location(
                                time = clampedTime,
                                latitude = lat,
                                longitude = lng,
                                altitude = altMeters?.let { Length.meters(it) }
                            )
                        )
                    }
                    val ptHr = (pt["hrBpm"] as? Number)?.toLong()
                    if (canWriteHr && ptHr != null && ptHr in 30L..240L) {
                        hrSamples.add(HeartRateRecord.Sample(time = clampedTime, beatsPerMinute = ptHr))
                    }
                }

                val recordsToInsert = ArrayList<androidx.health.connect.client.records.Record>()
                recordsToInsert.add(
                    ExerciseSessionRecord(
                        startTime = start,
                        startZoneOffset = zoneOffset,
                        endTime = end,
                        endZoneOffset = zoneOffset,
                        exerciseType = exerciseType,
                        title = "Pacer ${jenis.replaceFirstChar { it.uppercase() }}",
                        exerciseRoute = if (canWriteRoute && routeLocations.isNotEmpty()) {
                            ExerciseRoute(routeLocations)
                        } else {
                            null
                        },
                        metadata = meta
                    )
                )
                if (canWriteDist && jarakM > 0) {
                    recordsToInsert.add(
                        DistanceRecord(
                            startTime = start,
                            startZoneOffset = zoneOffset,
                            endTime = end,
                            endZoneOffset = zoneOffset,
                            distance = Length.meters(jarakM),
                            metadata = meta
                        )
                    )
                }
                if (canWriteCal && calories > 0) {
                    recordsToInsert.add(
                        TotalCaloriesBurnedRecord(
                            startTime = start,
                            startZoneOffset = zoneOffset,
                            endTime = end,
                            endZoneOffset = zoneOffset,
                            energy = Energy.kilocalories(calories),
                            metadata = meta
                        )
                    )
                }
                if (canWriteHr) {
                    if (hrSamples.isEmpty() && avgHr != null && avgHr in 30L..240L) {
                        hrSamples.add(HeartRateRecord.Sample(time = start, beatsPerMinute = avgHr))
                        if (maxHr != null && maxHr in 30L..240L && end.isAfter(start)) {
                            hrSamples.add(HeartRateRecord.Sample(time = end, beatsPerMinute = maxHr))
                        }
                    }
                    if (hrSamples.isNotEmpty()) {
                        recordsToInsert.add(
                            HeartRateRecord(
                                startTime = start,
                                startZoneOffset = zoneOffset,
                                endTime = end,
                                endZoneOffset = zoneOffset,
                                samples = hrSamples,
                                metadata = meta
                            )
                        )
                    }
                }

                client.insertRecords(recordsToInsert)
                true
            } catch (_: Exception) {
                false
            }
            withContext(Dispatchers.Main) { result.success(ok) }
        }
    }

    fun dispose() {
        scope.cancel()
    }
}
