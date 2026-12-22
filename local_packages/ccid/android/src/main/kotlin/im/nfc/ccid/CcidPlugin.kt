package im.nfc.ccid

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.*
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import kotlin.collections.component1
import kotlin.collections.component2
import kotlin.collections.set

/** CcidPlugin */
class CcidPlugin : FlutterPlugin, MethodCallHandler, ActivityAware {
    private lateinit var channel: MethodChannel
    private var eventChannel: EventChannel? = null
    @Volatile private var eventSink: EventChannel.EventSink? = null
    private lateinit var context: Context
    private lateinit var usbManager: UsbManager
    private val mainHandler = Handler(Looper.getMainLooper())
    private var usbExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private var readers = mutableMapOf<String, Reader>()
    private var readerATR = mutableMapOf<String, String>()

    private fun postSuccess(result: Result, value: Any?) {
        mainHandler.post { result.success(value) }
    }

    private fun postError(result: Result, code: String, message: String?, details: Any? = null) {
        mainHandler.post { result.error(code, message, details) }
    }

    private fun postEvent(payload: Any) {
        mainHandler.post { eventSink?.success(payload) }
    }

    private fun createUsbPermissionPendingIntent(readerName: String): PendingIntent {
        val intent = Intent(ACTION_USB_PERMISSION).setPackage(context.packageName)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            intent.identifier = readerName
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        return PendingIntent.getBroadcast(context, readerName.hashCode(), intent, flags)
    }

    private fun runOnUsbExecutor(result: Result?, block: () -> Unit) {
        try {
            usbExecutor.execute(block)
        } catch (_: RejectedExecutionException) {
            if (result != null) {
                postError(result, "CCID_DETACHED", "CCID plugin is detached")
            }
        }
    }

    private fun findReaderForUsbIntent(intent: Intent, device: UsbDevice?): Reader? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val byId = intent.identifier?.let { readers[it] }
            if (byId != null) return byId
        }
        if (device != null) {
            readers.values.firstOrNull { it.deviceName == device.deviceName && it.result != null }?.let { return it }
            readers.values.firstOrNull { it.deviceName == device.deviceName }?.let { return it }
        }
        return readers.values.firstOrNull { it.result != null }
    }

    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action != ACTION_USB_PERMISSION) return
            @Suppress("DEPRECATION")
            val device: UsbDevice? = intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
            val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
            runOnUsbExecutor(null) {
                val reader = findReaderForUsbIntent(intent, device)
                if (granted) {
                    if (reader == null) {
                        Log.e(TAG, "Reader not found")
                        return@runOnUsbExecutor
                    }
                    val pendingResult = reader.result
                    if (reader.permissionOnly || pendingResult == null) {
                        readers[reader.name] = reader.copy(result = null, permissionOnly = false)
                        postEvent(mapOf("type" to "permission_granted", "reader" to reader.name))
                        if (pendingResult != null) postSuccess(pendingResult, null)
                        return@runOnUsbExecutor
                    }
                    val targetDevice = device
                        ?: usbManager.deviceList[reader.deviceName]
                    if (targetDevice == null) {
                        readers[reader.name] = reader.copy(result = null, permissionOnly = false)
                        postError(
                            pendingResult,
                            "CCID_READER_CONNECT_ERROR",
                            "USB device unavailable after permission grant",
                        )
                        return@runOnUsbExecutor
                    }
                    val _ccid = try {
                        connectToInterface(targetDevice, reader.interfaceIdx)
                    } catch (e: Exception) {
                        readers[reader.name] = reader.copy(result = null, permissionOnly = false)
                        postError(
                            pendingResult,
                            "CCID_READER_CONNECT_ERROR",
                            e.message ?: "Failed to connect [r]",
                        )
                        return@runOnUsbExecutor
                    }
                    if (_ccid != null) {
                        readers[reader.name] = reader.copy(ccid = _ccid.first, result = null, permissionOnly = false)
                        postEvent(mapOf("type" to "permission_granted", "reader" to reader.name))
                        postSuccess(pendingResult, _ccid.second)
                    } else {
                        readers[reader.name] = reader.copy(result = null, permissionOnly = false)
                        postError(
                            pendingResult,
                            "CCID_READER_CONNECT_ERROR",
                            "Failed to connect [r]",
                        )
                    }
                } else {
                    Log.d(TAG, "permission denied for device $device")
                    if (reader != null && reader.result != null) {
                        val pendingResult = reader.result
                        readers[reader.name] = reader.copy(result = null, permissionOnly = false)
                        postError(pendingResult, "CCID_PERMISSION_DENIED", "USB permission denied")
                    }
                }
            }
        }
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        context = flutterPluginBinding.applicationContext
        usbManager = context.getSystemService(Context.USB_SERVICE) as UsbManager
        if (usbExecutor.isShutdown) {
            usbExecutor = Executors.newSingleThreadExecutor()
        }
        channel = MethodChannel(flutterPluginBinding.binaryMessenger, "ccid")
        channel.setMethodCallHandler(this)

        eventChannel = EventChannel(flutterPluginBinding.binaryMessenger, "ccid/events")
        eventChannel?.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
                eventSink = sink
            }
            override fun onCancel(arguments: Any?) {
                eventSink = null
            }
        })

        val filter = IntentFilter(ACTION_USB_PERMISSION)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(usbReceiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            context.registerReceiver(usbReceiver, filter)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        eventChannel = null
        eventSink = null
        runCatching { context.unregisterReceiver(usbReceiver) }
        val executorToShutdown = usbExecutor
        runCatching {
            executorToShutdown.execute {
                for (name in readers.keys.toList()) {
                    val reader = readers[name] ?: continue
                    closeReaderConnection(reader)
                    readers[name] = reader.copy(ccid = null, result = null, permissionOnly = false)
                }
            }
        }
        executorToShutdown.shutdown()
    }

    /** Releases the USB resources a reader holds, tolerating a closed handle. */
    private fun closeReaderConnection(reader: Reader) {
        val ccid = reader.ccid ?: return
        try {
            ccid.close()
        } catch (e: Exception) {
            Log.e(TAG, "Failed to close connection for ${reader.name}: $e")
        }
    }

    @OptIn(ExperimentalStdlibApi::class)
    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "listReaders" -> {
                runOnUsbExecutor(result) {
                    try {
                        postSuccess(result, listReaders())
                    } catch (e: Exception) {
                        postError(result, "CCID_LIST_ERROR", e.message)
                    }
                }
            }

            "listReaderATRs" -> {
                runOnUsbExecutor(result) {
                    try {
                        postSuccess(result, listReadersWithATR())
                    } catch (e: Exception) {
                        postError(result, "CCID_LIST_ERROR", e.message)
                    }
                }
            }

            "connect" -> {
                val name = call.arguments as? String
                if (name == null) {
                    result.error("INVALID_ARGUMENTS", "Reader name required", null)
                    return
                }
                runOnUsbExecutor(result) {
                    connect(name, result)
                }
            }

            "requestPermission" -> {
                val name = call.arguments as? String
                if (name == null) {
                    result.error("INVALID_ARGUMENTS", "Reader name required", null)
                    return
                }
                runOnUsbExecutor(result) {
                    requestPermission(name, result)
                }
            }

            "transceive" -> {
                val name = call.argument<String>("reader")
                val capdu = call.argument<String>("capdu")
                if (name == null || capdu == null) {
                    result.error("INVALID_ARGUMENTS", "reader and capdu required", null)
                    return
                }
                val apduBytes = try {
                    capdu.hexToByteArray()
                } catch (e: Exception) {
                    result.error("INVALID_ARGUMENTS", e.message ?: "Invalid hex APDU", null)
                    return
                }
                runOnUsbExecutor(result) {
                    val reader = readers[name]
                    if (reader == null) {
                        postError(result, "CCID_READER_NOT_FOUND", "Reader not found")
                        return@runOnUsbExecutor
                    }
                    val ccid = reader.ccid
                    if (ccid == null) {
                        postError(result, "CCID_READER_NOT_CONNECTED", "Reader not connected")
                        return@runOnUsbExecutor
                    }
                    try {
                        val resp = ccid.xfrBlock(apduBytes)
                        postSuccess(result, resp.toHexString())
                    } catch (e: Exception) {
                        postError(result, "CCID_TRANSCEIVE_ERROR", e.message)
                    }
                }
            }

            "powerCycle" -> {
                val name = call.arguments as? String
                if (name == null) {
                    result.error("INVALID_ARGUMENTS", "Reader name required", null)
                    return
                }
                runOnUsbExecutor(result) {
                    val reader = readers[name]
                    if (reader == null) {
                        postError(result, "CCID_READER_NOT_FOUND", "Reader not found")
                        return@runOnUsbExecutor
                    }
                    val ccid = reader.ccid
                    if (ccid == null) {
                        postError(result, "CCID_READER_NOT_CONNECTED", "Reader not connected")
                        return@runOnUsbExecutor
                    }
                    try {
                        Log.d(TAG, "Powering off: $reader")
                        ccid.iccPowerOff()
                    } catch (e: Exception) {
                        Log.d(TAG, "Powering off failed ($e), attempting power on")
                    }
                    Log.d(TAG, "Powering on: $reader")
                    var atr: String? = null
                    var lastError: Exception? = null
                    for (i in 0..10) {
                        try {
                            atr = ccid.iccPowerOn().toHexString()
                            break
                        } catch (e: Exception) {
                            lastError = e
                            Log.d(TAG, "Powering on: $reader failed ($e). retrying")
                        }
                    }
                    if (atr != null) {
                        postSuccess(result, atr)
                    } else {
                        postError(
                            result,
                            "CCID_POWER_CYCLE_ERROR",
                            "Failed to power on card: ${lastError?.message}",
                        )
                    }
                }
            }

            "disconnect" -> {
                val name = call.arguments as? String
                if (name == null) {
                    result.error("INVALID_ARGUMENTS", "Reader name required", null)
                    return
                }
                runOnUsbExecutor(result) {
                    val reader = readers[name]
                    if (reader == null) {
                        postError(result, "CCID_READER_NOT_FOUND", "Reader not found")
                        return@runOnUsbExecutor
                    }
                    closeReaderConnection(reader)
                    readers[name] = reader.copy(ccid = null)
                    postSuccess(result, null)
                }
            }

            else -> {
                result.notImplemented()
            }
        }
    }



    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
    }

    override fun onDetachedFromActivityForConfigChanges() {}

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {}

    override fun onDetachedFromActivity() {}

    private fun listReaders(): List<String> {
        val readerTree = mutableMapOf<String, MutableList<Reader>>()
        val activeDeviceNames = mutableSetOf<String>()

        usbManager.deviceList.values.forEach { device ->
            activeDeviceNames.add(device.deviceName)
            (0 until device.interfaceCount).forEach { i ->
                val usbInterface = device.getInterface(i)
                if (usbInterface.interfaceClass == UsbConstants.USB_CLASS_CSCID) {
                    val displayName = getDisplayName(device, usbInterface)
                    val reader = Reader(displayName, device.deviceName, i, null, null, false)
                    readerTree.getOrPut(displayName) { mutableListOf() }.add(reader)
                }
            }
        }

        // Remove readers that were unplugged.
        val removedNames = readers.keys.filter { it !in readerTree }
        for (name in removedNames) {
            val stale = readers.remove(name) ?: continue
            closeReaderConnection(stale)
            stale.result?.let {
                postError(it, "CCID_READER_DISCONNECTED", "USB reader disconnected")
            }
        }
        readerATR.keys.retainAll(activeDeviceNames)

        // Add newly attached readers or refresh entries whose USB device path changed on replug.
        readerTree.forEach { (name, list) ->
            val candidate = list[0]
            val existing = readers[name]
            if (existing == null) {
                readers[name] = candidate
            } else if (existing.deviceName != candidate.deviceName || existing.interfaceIdx != candidate.interfaceIdx) {
                closeReaderConnection(existing)
                existing.result?.let {
                    postError(it, "CCID_READER_DISCONNECTED", "USB reader replugged")
                }
                readers[name] = candidate
            }
        }

        return readers.keys.toList()
    }

    private fun listReadersWithATR(): Map<String, String> {
        val results = mutableMapOf<String, String>()
        val readerNames = listReaders()
        readerNames.forEach { readerName ->
            val reader = readers[readerName] ?: return@forEach
            val device = usbManager.deviceList[reader.deviceName]
            if (device != null) {
                if (!usbManager.hasPermission(device)) {
                    usbManager.requestPermission(device, createUsbPermissionPendingIntent(readerName))
                    results[readerName] = "[NO_PERMISSION]"
                } else if (readerATR.containsKey(device.deviceName)) {
                    results[readerName] = readerATR[device.deviceName]!!
                } else {
                    val resp = runCatching {
                        connectToInterface(device, reader.interfaceIdx)
                    }.getOrNull()
                    results[readerName] = resp?.second ?: ""
                    if (resp != null) {
                        readerATR[device.deviceName] = resp.second
                        // Probing owns this connection; nothing keeps the handle.
                        resp.first.close()
                    }
                }
            }
        }
        return results
    }

    private fun connect(name: String, result: Result) {
        var reader = readers[name]
        if (reader == null) {
            postError(result, "CCID_READER_NOT_FOUND", "Reader not found")
            return
        }
        val device = usbManager.deviceList[reader.deviceName]
        if (device == null) {
            postError(result, "CCID_READER_NOT_FOUND", "Reader not found")
            return
        }

        if (reader.ccid != null) {
            closeReaderConnection(reader)
            reader = reader.copy(ccid = null)
            readers[name] = reader
        }

        if (!usbManager.hasPermission(device)) {
            reader.result?.let {
                postError(it, "CCID_REQUEST_SUPERSEDED", "Superseded by a newer connect request")
            }
            readers[name] = reader.copy(result = result, permissionOnly = false)
            usbManager.requestPermission(device, createUsbPermissionPendingIntent(name))
            return
        } else {
            Log.e(TAG, "Permission OK. Connecting")
            try {
                val _ccid = connectToInterface(device, reader.interfaceIdx)
                if (_ccid != null) {
                    readers[name] = reader.copy(ccid = _ccid.first, result = null, permissionOnly = false)
                    postSuccess(result, _ccid.second)
                } else {
                    postError(result, "CCID_READER_CONNECT_ERROR", "Failed to connect [c]")
                }
            } catch (c: CcidCardNotFoundException) {
                postError(result, "CCID_READER_CONNECT_ERROR", "No card in reader")
            } catch (e: Exception) {
                postError(result, "CCID_READER_CONNECT_ERROR", e.message ?: "Failed to connect [c]")
            }
        }
    }

    private fun requestPermission(name: String, result: Result) {
        val reader = readers[name]
        if (reader == null) {
            postError(result, "CCID_READER_NOT_FOUND", "Reader not found")
            return
        }
        val device = usbManager.deviceList[reader.deviceName]
        if (device == null) {
            postError(result, "CCID_READER_NOT_FOUND", "Reader not found")
            return
        }

        if (usbManager.hasPermission(device)) {
            postSuccess(result, null)
        } else {
            reader.result?.let {
                postError(it, "CCID_REQUEST_SUPERSEDED", "Superseded by a newer permission request")
            }
            readers[name] = reader.copy(result = result, permissionOnly = true)
            usbManager.requestPermission(device, createUsbPermissionPendingIntent(name))
        }
    }

    @OptIn(ExperimentalStdlibApi::class)
    private fun connectToInterface(device: UsbDevice, interfaceIdx: Int): Pair<Ccid, String>? {
        val usbInterface = device.getInterface(interfaceIdx)
        val usbConnection = usbManager.openDevice(device)
        if (usbConnection == null) {
            Log.e(TAG, "Failed to open device")
            return null
        }
        val endpoints = try {
            getEndpoints(usbInterface)
        } catch (e: Exception) {
            usbConnection.close()
            throw e
        }
        val ccid = Ccid(usbConnection, endpoints.first, endpoints.second, usbInterface)
        try {
            val descriptor = ccid.getDescriptor(usbInterface.id)
            // XfrBlock carries the APDU and the reader's firmware handles T=0 or
            // T=1 itself, so a T=1-only reader is perfectly usable; the old T=0
            // gate rejected every one of them.
            if (descriptor == null ||
                (!descriptor.supportsProtocol(Protocol.T0) &&
                    !descriptor.supportsProtocol(Protocol.T1))) {
                Log.d(TAG, "Unsupported protocol")
                ccid.close()
                return null
            }
            if (!usbConnection.claimInterface(usbInterface, true)) {
                Log.e(TAG, "Failed to claim interface")
                ccid.close()
                return null
            }
            val atr = ccid.iccPowerOn()
            Log.d(TAG, "ATR: ${atr.toHexString()}")
            return Pair(ccid, atr.toHexString())
        } catch (e: Exception) {
            ccid.close()
            throw e
        }
    }

    private fun getEndpoints(usbInterface: UsbInterface): Pair<UsbEndpoint, UsbEndpoint> {
        var bulkIn: UsbEndpoint? = null
        var bulkOut: UsbEndpoint? = null
        for (i in 0 until usbInterface.endpointCount) {
            val endpoint = usbInterface.getEndpoint(i)
            if (endpoint.type == UsbConstants.USB_ENDPOINT_XFER_BULK) {
                if (endpoint.direction == UsbConstants.USB_DIR_IN) {
                    bulkIn = endpoint
                } else {
                    bulkOut = endpoint
                }
            }
        }
        if (bulkIn == null || bulkOut == null) {
            throw Exception("Bulk endpoints not found")
        }
        return Pair(bulkIn, bulkOut)
    }

    private fun getDisplayName(device: UsbDevice, usbInterface: UsbInterface): String {
        val nameParts = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            if (device.productName != null) {
                nameParts.add(device.productName!!)
            } else {
                nameParts.add("Unknown")
            }

            if (usbInterface.name != null) {
                nameParts.add(usbInterface.name!!)
            } else {
                nameParts.add("CCID")
            }
            return nameParts.joinToString(" ")
        }
        return "USB CCID Reader"
    }

    companion object {
        private val TAG = FlutterPlugin::class.java.name
        private const val ACTION_USB_PERMISSION = "im.nfc.ccid.USB_PERMISSION"
        private const val TIMEOUT = 1000
    }

    private data class Reader(
        val name: String,
        val deviceName: String,
        val interfaceIdx: Int,
        val ccid: Ccid?,
        val result: Result?,
        val permissionOnly: Boolean = false
    )
}
