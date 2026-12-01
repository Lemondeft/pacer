package com.example.pacer

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

/**
 * Native Android BLE GATT Heart Rate Profile (`0x180D` / `0x2A37`) bridge for
 * smartwatches in HR Broadcast mode and standard BLE heart rate straps.
 */
class BleHeartRateBridge(private val activity: FlutterFragmentActivity) {
    companion object {
        private const val METHOD_CHANNEL = "com.example.pacer/ble_hr"
        private const val SCAN_CHANNEL = "com.example.pacer/ble_hr/scan"
        private const val BPM_CHANNEL = "com.example.pacer/ble_hr/bpm"
        private const val STATE_CHANNEL = "com.example.pacer/ble_hr/state"
        const val BLE_PERMISSION_REQUEST_CODE = 4203

        private val HR_SERVICE_UUID = UUID.fromString("0000180D-0000-1000-8000-00805F9B34FB")
        private val HR_MEASUREMENT_UUID = UUID.fromString("00002A37-0000-1000-8000-00805F9B34FB")
        private val CCCD_UUID = UUID.fromString("00002902-0000-1000-8000-00805F9B34FB")
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var scanSink: EventChannel.EventSink? = null
    private var bpmSink: EventChannel.EventSink? = null
    private var stateSink: EventChannel.EventSink? = null

    private var pendingPermResult: MethodChannel.Result? = null
    private var pendingConnectResult: MethodChannel.Result? = null

    private var bluetoothGatt: BluetoothGatt? = null
    private var activeScanner: BluetoothLeScanner? = null
    private var activeScanCallback: ScanCallback? = null
    private var scanTimeoutRunnable: Runnable? = null
    private val discoveredDevices = LinkedHashMap<String, Map<String, Any>>()

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, METHOD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "ensurePermissions" -> handleEnsurePermissions(result)
                "startScan" -> {
                    val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong() ?: 10_000L)
                        .coerceIn(2_000L, 20_000L)
                    startScan(timeoutMs)
                    result.success(null)
                }
                "stopScan" -> {
                    stopScan()
                    result.success(null)
                }
                "connect" -> {
                    val deviceId = call.argument<String>("deviceId")
                    if (deviceId.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        connectDevice(deviceId, result)
                    }
                }
                "disconnect" -> {
                    disconnect()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(messenger, SCAN_CHANNEL).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                scanSink = events
            }

            override fun onCancel(arguments: Any?) {
                scanSink = null
            }
        })

        EventChannel(messenger, BPM_CHANNEL).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                bpmSink = events
            }

            override fun onCancel(arguments: Any?) {
                bpmSink = null
            }
        })

        EventChannel(messenger, STATE_CHANNEL).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                stateSink = events
            }

            override fun onCancel(arguments: Any?) {
                stateSink = null
            }
        })
    }

    private fun requiredPermissions(): Array<String> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            arrayOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_CONNECT
            )
        } else {
            arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }
    }

    private fun hasPermissions(): Boolean {
        return requiredPermissions().all { perm ->
            ContextCompat.checkSelfPermission(activity, perm) == PackageManager.PERMISSION_GRANTED
        }
    }

    private fun handleEnsurePermissions(result: MethodChannel.Result) {
        if (hasPermissions()) {
            result.success(true)
            return
        }
        if (pendingPermResult != null) {
            result.success(false)
            return
        }
        pendingPermResult = result
        ActivityCompat.requestPermissions(
            activity,
            requiredPermissions(),
            BLE_PERMISSION_REQUEST_CODE
        )
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != BLE_PERMISSION_REQUEST_CODE) return false
        val granted = grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        pendingPermResult?.success(granted)
        pendingPermResult = null
        return true
    }

    private fun adapter(): BluetoothAdapter? {
        val mgr = activity.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
        return mgr?.adapter
    }

    private fun emitState(state: String) {
        mainHandler.post { stateSink?.success(state) }
    }

    @SuppressLint("MissingPermission")
    private fun startScan(timeoutMs: Long) {
        val btAdapter = adapter()
        if (!hasPermissions() || btAdapter == null || !btAdapter.isEnabled) {
            emitState("disconnected")
            return
        }
        val scanner = btAdapter.bluetoothLeScanner ?: run {
            emitState("disconnected")
            return
        }

        stopScan()
        discoveredDevices.clear()
        emitState("scanning")

        val callback = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) {
                val device = result.device ?: return
                val addr = device.address ?: return
                val name = try {
                    device.name ?: result.scanRecord?.deviceName ?: "HR Sensor"
                } catch (_: SecurityException) {
                    "HR Sensor"
                }
                discoveredDevices[addr] = mapOf(
                    "id" to addr,
                    "name" to name,
                    "rssi" to result.rssi
                )
                val snapshot = discoveredDevices.values.toList()
                mainHandler.post { scanSink?.success(snapshot) }
            }
        }

        activeScanner = scanner
        activeScanCallback = callback

        val filter = ScanFilter.Builder()
            .setServiceUuid(ParcelUuid(HR_SERVICE_UUID))
            .build()
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .build()

        try {
            scanner.startScan(listOf(filter), settings, callback)
        } catch (_: Exception) {
            emitState("disconnected")
            return
        }

        val timeoutTask = Runnable { stopScan() }
        scanTimeoutRunnable = timeoutTask
        mainHandler.postDelayed(timeoutTask, timeoutMs)
    }

    @SuppressLint("MissingPermission")
    private fun stopScan() {
        scanTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        scanTimeoutRunnable = null
        val callback = activeScanCallback
        val scanner = activeScanner
        activeScanCallback = null
        activeScanner = null
        if (callback != null && scanner != null) {
            try {
                scanner.stopScan(callback)
            } catch (_: Exception) {}
        }
        if (bluetoothGatt == null) {
            emitState("disconnected")
        }
    }

    @SuppressLint("MissingPermission")
    private fun connectDevice(deviceId: String, result: MethodChannel.Result) {
        val btAdapter = adapter()
        if (!hasPermissions() || btAdapter == null || !btAdapter.isEnabled) {
            result.success(false)
            return
        }
        stopScan()
        closeGattOnly()
        emitState("connecting")

        val device: BluetoothDevice = try {
            btAdapter.getRemoteDevice(deviceId)
        } catch (_: Exception) {
            emitState("disconnected")
            result.success(false)
            return
        }

        pendingConnectResult = result

        val gattCallback = object : BluetoothGattCallback() {
            override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    gatt.discoverServices()
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED || status != BluetoothGatt.GATT_SUCCESS) {
                    finishPendingConnect(false)
                    closeGattOnly()
                    emitState("disconnected")
                }
            }

            override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    finishPendingConnect(false)
                    closeGattOnly()
                    emitState("disconnected")
                    return
                }
                val hrService = gatt.getService(HR_SERVICE_UUID)
                val hrChar = hrService?.getCharacteristic(HR_MEASUREMENT_UUID)
                if (hrChar == null) {
                    finishPendingConnect(false)
                    closeGattOnly()
                    emitState("disconnected")
                    return
                }
                gatt.setCharacteristicNotification(hrChar, true)
                val cccd = hrChar.getDescriptor(CCCD_UUID)
                if (cccd != null) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        gatt.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
                    } else {
                        @Suppress("DEPRECATION")
                        cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                        @Suppress("DEPRECATION")
                        gatt.writeDescriptor(cccd)
                    }
                }
                emitState("connected")
                finishPendingConnect(true)
            }

            @Deprecated("Deprecated in Android 13")
            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic
            ) {
                if (characteristic.uuid == HR_MEASUREMENT_UUID) {
                    @Suppress("DEPRECATION")
                    handleHrPacket(characteristic.value)
                }
            }

            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray
            ) {
                if (characteristic.uuid == HR_MEASUREMENT_UUID) {
                    handleHrPacket(value)
                }
            }
        }

        bluetoothGatt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            device.connectGatt(activity, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
        } else {
            device.connectGatt(activity, false, gattCallback)
        }
    }

    private fun finishPendingConnect(ok: Boolean) {
        val pending = pendingConnectResult ?: return
        pendingConnectResult = null
        mainHandler.post { pending.success(ok) }
    }

    private fun handleHrPacket(value: ByteArray?) {
        if (value == null || value.size < 2) return
        val flags = value[0].toInt() and 0xFF
        val isUint16 = (flags and 0x01) != 0
        val bpm = if (isUint16) {
            if (value.size < 3) return
            (value[1].toInt() and 0xFF) or ((value[2].toInt() and 0xFF) shl 8)
        } else {
            value[1].toInt() and 0xFF
        }
        if (bpm !in 30..240) return
        val contactBits = (flags shr 1) and 0x03
        val contact: Boolean? = when (contactBits) {
            3 -> true
            2 -> false
            else -> null
        }
        mainHandler.post {
            bpmSink?.success(
                mapOf(
                    "bpm" to bpm,
                    "timestampMs" to System.currentTimeMillis(),
                    "contact" to contact
                )
            )
        }
    }

    @SuppressLint("MissingPermission")
    private fun closeGattOnly() {
        try {
            bluetoothGatt?.disconnect()
            bluetoothGatt?.close()
        } catch (_: Exception) {}
        bluetoothGatt = null
    }

    fun disconnect() {
        stopScan()
        finishPendingConnect(false)
        closeGattOnly()
        emitState("disconnected")
    }

    fun dispose() {
        disconnect()
    }
}
