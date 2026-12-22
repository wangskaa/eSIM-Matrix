package im.nfc.ccid

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.*
import android.os.Build
import io.flutter.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import kotlin.collections.component1
import kotlin.collections.component2
import kotlin.collections.set

/** CcidPlugin */
class CcidPlugin : FlutterPlugin, MethodCallHandler, ActivityAware {
    private lateinit var channel: MethodChannel
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null
    private lateinit var context: Context
    private lateinit var usbManager: UsbManager
    private var readers = mutableMapOf<String, Reader>()
    private var readerATR = mutableMapOf<Int, String>()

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
            if (intent.action == ACTION_USB_PERMISSION) {
                val device: UsbDevice? = intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
                if (intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)) {
                    device?.apply {
                        val reader = findReaderForUsbIntent(intent, this)
                        if (reader == null) {
                            Log.e(TAG, "Reader not found")
                            return
                        }
                        val pendingResult = reader.result
                        if (reader.permissionOnly || pendingResult == null) {
                            readers[reader.name] = reader.copy(result = null, permissionOnly = false)
                            eventSink?.success(mapOf("type" to "permission_granted", "reader" to reader.name))
                            pendingResult?.success(null)
                            return
                        }
                        val _ccid = try {
                            connectToInterface(device, reader.interfaceIdx)
                        } catch (e: Exception) {
                            readers[reader.name] = reader.copy(result = null, permissionOnly = false)
                            pendingResult.error(
                                "CCID_READER_CONNECT_ERROR",
                                e.message ?: "Failed to connect [r]",
                                null
                            )
                            return
                        }
                        if (_ccid != null) {
                            readers[reader.name] = reader.copy(ccid = _ccid.first, result = null, permissionOnly = false)
                            eventSink?.success(mapOf("type" to "permission_granted", "reader" to reader.name))
                            pendingResult.success(_ccid.second)
                        } else {
                            readers[reader.name] = reader.copy(result = null, permissionOnly = false)
                            pendingResult.error(
                                "CCID_READER_CONNECT_ERROR",
                                "Failed to connect [r]",
                                null
                            )
                        }
                    }
                } else {
                    Log.d(TAG, "permission denied for device $device")
                    val reader = findReaderForUsbIntent(intent, device)
                    if (reader != null && reader.result != null) {
                        reader.result.error("CCID_PERMISSION_DENIED", "USB permission denied", null)
                        readers[reader.name] = reader.copy(result = null, permissionOnly = false)
                    }
                }
            }
        }
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        context = flutterPluginBinding.applicationContext
        usbManager = context.getSystemService(Context.USB_SERVICE) as UsbManager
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
        for (name in readers.keys.toList()) {
            val reader = readers[name] ?: continue
            closeReaderConnection(reader)
            readers[name] = reader.copy(ccid = null, result = null, permissionOnly = false)
        }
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
                result.success(listReaders())
            }

            "listReaderATRs" -> {
                try {
                    result.success(listReadersWithATR())
                } catch (e: Exception) {
                    result.error("CCID_LIST_ERROR", e.message, null)
                }
            }

            "connect" -> {
                val name = call.arguments as? String
                if (name == null) {
                    result.error("INVALID_ARGUMENTS", "Reader name required", null)
                    return
                }
                connect(name, result)
            }

            "requestPermission" -> {
                val name = call.arguments as? String
                if (name == null) {
                    result.error("INVALID_ARGUMENTS", "Reader name required", null)
                    return
                }
                requestPermission(name, result)
            }

            "transceive" -> {
                val name = call.argument<String>("reader")
                val capdu = call.argument<String>("capdu")
                if (name == null || capdu == null) {
                    result.error("INVALID_ARGUMENTS", "reader and capdu required", null)
                    return
                }
                val reader = readers[name]
                if (reader == null) {
                    result.error("CCID_READER_NOT_FOUND", "Reader not found", null)
                    return
                }
                val ccid = reader.ccid
                if (ccid == null) {
                    result.error("CCID_READER_NOT_CONNECTED", "Reader not connected", null)
                    return
                }
                try {
                    val resp = ccid.xfrBlock(capdu.hexToByteArray())
                    result.success(resp.toHexString())
                } catch (e: Exception) {
                    result.error("CCID_TRANSCEIVE_ERROR", e.message, null)
                }
            }

            "powerCycle" -> {
                val name = call.arguments as? String
                if (name == null) {
                    result.error("INVALID_ARGUMENTS", "Reader name required", null)
                    return
                }
                val reader = readers[name]
                if (reader == null) {
                    result.error("CCID_READER_NOT_FOUND", "Reader not found", null)
                    return
                }
                val ccid = reader.ccid
                if (ccid == null) {
                    result.error("CCID_READER_NOT_CONNECTED", "Reader not connected", null)
                    return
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
                    result.success(atr)
                } else {
                    result.error(
                        "CCID_POWER_CYCLE_ERROR",
                        "Failed to power on card: ${lastError?.message}",
                        null
                    )
                }
            }

            "disconnect" -> {
                val name = call.arguments as? String
                if (name == null) {
                    result.error("INVALID_ARGUMENTS", "Reader name required", null)
                    return
                }
                val reader = readers[name]
                if (reader == null) {
                    result.error("CCID_READER_NOT_FOUND", "Reader not found", null)
                    return
                }
                closeReaderConnection(reader)
                readers[name] = reader.copy(ccid = null)
                result.success(null)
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

        usbManager.deviceList.values.forEach { device ->
            (0 until device.interfaceCount).forEach { i ->
                val usbInterface = device.getInterface(i)
                if (usbInterface.interfaceClass == UsbConstants.USB_CLASS_CSCID) {
                    val displayName = getDisplayName(device, usbInterface)
                    val reader = Reader(displayName, device.deviceName, i, null, null, false)
                    readerTree.getOrPut(displayName) { mutableListOf() }.add(reader)
                }
            }
        }

        readerTree.forEach { (name, list) ->
            if (!readers.contains(name))
                readers[name] = list[0]
        }

        return readers.keys.toList()
    }

    private fun listReadersWithATR(): Map<String, String> {
        val results = mutableMapOf<String, String>()
        val readerNames = listReaders()
        readerNames.forEach { readerName ->
            val device = usbManager.deviceList.filter { it.key == readers[readerName]!!.deviceName }.values.firstOrNull()
            if (device != null) {
                if (!usbManager.hasPermission(device)) {


                    val intent = Intent(ACTION_USB_PERMISSION)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        intent.identifier = readerName
                    }
                    val pendingIntent = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
                    usbManager.requestPermission(device, pendingIntent)
                    results.put(readerName, "[NO_PERMISSION]");
                } else if (readerATR.contains(device.hashCode())){
                    results.put(readerName, readerATR[device.hashCode()]!!);
                } else {
                    val resp = runCatching {
                        connectToInterface(device, readers[readerName]!!.interfaceIdx)
                    }.getOrNull()
                    results.put(readerName, resp?.second ?: "");
                    if (resp != null) {
                        readerATR[device.hashCode()] = resp.second
                        // Probing owns this connection; nothing keeps the handle.
                        resp.first.close()
                    }
                }
            }
        }
        return results
    }

    private fun connect(name: String, result: Result) {
        val reader = readers[name]
        if (reader == null) {
            result.error("CCID_READER_NOT_FOUND", "Reader not found", null)
            return
        }
        val device =
            usbManager.deviceList.filter { it.key == reader.deviceName }.values.firstOrNull()
        if (device == null) {
            result.error("CCID_READER_NOT_FOUND", "Reader not found", null)
            return
        }

        if (reader.ccid != null) {
            closeReaderConnection(reader)
            readers[name] = reader.copy(ccid = null)
//            result.error("CCID_READER_ALREADY_CONNECTED", "Reader already connected", null)
//            return
        }

        if (!usbManager.hasPermission(device)) {
            readers[name] = reader.copy(result = result)
            val intent = Intent(ACTION_USB_PERMISSION)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                intent.identifier = name
            }
            val pendingIntent = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
            usbManager.requestPermission(device, pendingIntent)

            return
        } else {
            Log.e(TAG, "Permission OK. Connecting")
            try {
                val _ccid = connectToInterface(device, reader.interfaceIdx)
                if (_ccid != null) {
                    readers[name] = reader.copy(ccid = _ccid.first)
                    result.success(_ccid.second)
                } else {
                    result.error("CCID_READER_CONNECT_ERROR", "Failed to connect [c]", null)
                }
            } catch (c: CcidCardNotFoundException) {
                result.error("CCID_READER_CONNECT_ERROR", "No card in reader", null)
            } catch (e: Exception) {
                result.error("CCID_READER_CONNECT_ERROR", e.message ?: "Failed to connect [c]", null)
            }
        }
    }

    private fun requestPermission(name: String, result: Result) {
        val reader = readers[name]
        if (reader == null) {
            result.error("CCID_READER_NOT_FOUND", "Reader not found", null)
            return
        }
        val device =
            usbManager.deviceList.filter { it.key == reader.deviceName }.values.firstOrNull()
        if (device == null) {
            result.error("CCID_READER_NOT_FOUND", "Reader not found", null)
            return
        }

        if (usbManager.hasPermission(device)) {
            result.success(null)
        } else {
            readers[name] = reader.copy(result = result, permissionOnly = true)
            val intent = Intent(ACTION_USB_PERMISSION)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                intent.identifier = name
            }
            val pendingIntent = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
            usbManager.requestPermission(device, pendingIntent)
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
            val descriptor = ccid.getDescriptor(interfaceIdx)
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
