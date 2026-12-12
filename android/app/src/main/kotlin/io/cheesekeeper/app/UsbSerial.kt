package io.cheesekeeper.app

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * The USB cable link to a CheeseKeeper on Android (USB host, "OTG"). It is
 * what the app pairs over: nobody in radio range sees the first key
 * exchange. Supports the USB-serial chips of ESP32 boards: Silicon Labs
 * CP210x, WCH CH340/CH341, and CDC-ACM (WCH CH9102, the ESP32-S2/S3/C3
 * built-in USB). 115200 baud, 8N1, no flow control.
 *
 * Reset lines: on a DevKit, RTS alone pulls EN low (reset) and DTR alone
 * pulls GPIO0 low (download mode at the next reset). They stay as they are
 * after plugging in (both off) on CP210x and CH340; CDC devices get both
 * on in one request. Neither resets the board.
 *
 * Dart side: lib/core/device/serial_transport_native.dart. Bytes travel as
 * they are: the protocol on the cable is sealed end to end like Bluetooth.
 */
class UsbSerial(private val context: Context, messenger: BinaryMessenger) {
    companion object {
        private const val ACTION_PERMISSION = "io.cheesekeeper.app.USB_PERMISSION"
        private const val BAUD = 115200
        private const val TIMEOUT_MS = 1000
        private const val VID_SILABS = 0x10C4
        private const val VID_WCH = 0x1A86
        private const val VID_ESPRESSIF = 0x303A
    }

    private enum class Chip { CP210X, CH34X, CDC }

    private val usb = context.getSystemService(Context.USB_SERVICE) as UsbManager
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()
    private var sink: EventChannel.EventSink? = null
    @Volatile private var port: Port? = null
    private var waiting: Pair<String, MethodChannel.Result>? = null // open waiting for permission

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context, intent: Intent) {
            val device = deviceOf(intent) ?: return
            when (intent.action) {
                ACTION_PERMISSION -> {
                    val w = waiting ?: return
                    if (w.first != device.deviceName) return
                    waiting = null
                    if (intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)) {
                        openNow(device, w.second)
                    } else {
                        w.second.error("denied", "USB permission was not given", null)
                    }
                }
                UsbManager.ACTION_USB_DEVICE_DETACHED -> {
                    val p = port
                    if (p != null && p.device.deviceName == device.deviceName) closePort("unplugged")
                }
            }
        }
    }

    init {
        val filter = IntentFilter().apply {
            addAction(ACTION_PERMISSION)
            addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
        }
        if (Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(receiver, filter)
        }

        MethodChannel(messenger, "io.cheesekeeper/usb").setMethodCallHandler { call, result ->
            when (call.method) {
                "list" -> result.success(list())
                "open" -> open(call.argument<String>("name") ?: "", result)
                "write" -> {
                    val data = call.argument<ByteArray>("data") ?: ByteArray(0)
                    val p = port
                    if (p == null) {
                        result.error("closed", "not connected", null)
                        return@setMethodCallHandler
                    }
                    io.execute {
                        val ok = p.write(data)
                        main.post {
                            if (ok) result.success(null) else result.error("io", "the write failed", null)
                        }
                    }
                }
                "close" -> {
                    closePort("closed by the app")
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(messenger, "io.cheesekeeper/usb/data").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                sink = events
            }

            override fun onCancel(arguments: Any?) {
                sink = null
            }
        })
    }

    fun dispose() {
        closePort("app closed")
        try {
            context.unregisterReceiver(receiver)
        } catch (_: IllegalArgumentException) {
        }
        io.shutdown()
    }

    @Suppress("DEPRECATION")
    private fun deviceOf(intent: Intent): UsbDevice? =
        if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
        else intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)

    private fun chipOf(d: UsbDevice): Chip? {
        for (i in 0 until d.interfaceCount) {
            if (d.getInterface(i).interfaceClass == UsbConstants.USB_CLASS_CDC_DATA) return Chip.CDC
        }
        return when (d.vendorId) {
            VID_SILABS -> Chip.CP210X
            VID_WCH -> Chip.CH34X
            else -> null
        }
    }

    private fun label(d: UsbDevice, chip: Chip): String = when {
        chip == Chip.CP210X -> "CP210x"
        chip == Chip.CH34X -> "CH340"
        d.vendorId == VID_WCH -> "CH9102"
        d.vendorId == VID_ESPRESSIF -> "ESP32 USB"
        else -> "USB serial"
    }

    private fun list(): List<Map<String, Any>> = usb.deviceList.values.mapNotNull { d ->
        val chip = chipOf(d) ?: return@mapNotNull null
        mapOf(
            "name" to d.deviceName,
            "label" to label(d, chip),
            "granted" to usb.hasPermission(d),
        )
    }

    private fun open(name: String, result: MethodChannel.Result) {
        val device = usb.deviceList[name]
        if (device == null || chipOf(device) == null) {
            result.error("not_found", "that USB device is gone", null)
            return
        }
        if (usb.hasPermission(device)) {
            openNow(device, result)
            return
        }
        waiting?.second?.error("denied", "another USB request replaced this one", null)
        waiting = name to result
        val flags = if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
        val intent = Intent(ACTION_PERMISSION).setPackage(context.packageName)
        usb.requestPermission(device, PendingIntent.getBroadcast(context, 0, intent, flags))
    }

    private fun openNow(device: UsbDevice, result: MethodChannel.Result) {
        closePort("replaced")
        val chip = chipOf(device)
        if (chip == null) {
            result.error("unsupported", "not a USB-serial chip this app knows", null)
            return
        }
        io.execute {
            val p = try {
                Port.open(usb, device, chip)
            } catch (e: Exception) {
                main.post { result.error("busy", e.message ?: "could not open the port", null) }
                return@execute
            }
            main.post {
                port = p
                p.startReading(
                    onData = { bytes -> main.post { if (port === p) sink?.success(bytes) } },
                    onEnd = { why -> main.post { if (port === p) closePort(why) } },
                )
                result.success(label(device, chip))
            }
        }
    }

    private fun closePort(why: String) {
        val p = port ?: return
        port = null
        p.close()
        sink?.error("closed", why, null)
    }

    /** One open USB-serial port: its connection, interfaces and endpoints. */
    private class Port(
        val device: UsbDevice,
        private val conn: UsbDeviceConnection,
        private val ifaces: List<UsbInterface>,
        private val inEp: UsbEndpoint,
        private val outEp: UsbEndpoint,
    ) {
        @Volatile private var open = true
        private var reader: Thread? = null

        companion object {
            fun open(usb: UsbManager, device: UsbDevice, chip: Chip): Port {
                val conn = usb.openDevice(device) ?: throw IllegalStateException("could not open the USB device")
                val ifaces = mutableListOf<UsbInterface>()
                try {
                    val data: UsbInterface
                    var control: UsbInterface? = null
                    if (chip == Chip.CDC) {
                        data = (0 until device.interfaceCount).map { device.getInterface(it) }
                            .first { it.interfaceClass == UsbConstants.USB_CLASS_CDC_DATA }
                        control = (0 until device.interfaceCount).map { device.getInterface(it) }
                            .firstOrNull { it.interfaceClass == UsbConstants.USB_CLASS_COMM }
                    } else {
                        data = device.getInterface(0)
                    }
                    for (i in listOfNotNull(control, data)) {
                        if (!conn.claimInterface(i, true)) throw IllegalStateException("the port is in use")
                        ifaces += i
                    }
                    var inEp: UsbEndpoint? = null
                    var outEp: UsbEndpoint? = null
                    for (e in 0 until data.endpointCount) {
                        val ep = data.getEndpoint(e)
                        if (ep.type != UsbConstants.USB_ENDPOINT_XFER_BULK) continue
                        if (ep.direction == UsbConstants.USB_DIR_IN) inEp = ep else outEp = ep
                    }
                    if (inEp == null || outEp == null) throw IllegalStateException("no data endpoints")
                    when (chip) {
                        Chip.CP210X -> cp210x(conn, data.id)
                        Chip.CH34X -> ch34x(conn)
                        Chip.CDC -> cdc(conn, (control ?: data).id)
                    }
                    return Port(device, conn, ifaces, inEp, outEp)
                } catch (e: Exception) {
                    for (i in ifaces) conn.releaseInterface(i)
                    conn.close()
                    throw e
                }
            }

            private fun ctrl(c: UsbDeviceConnection, type: Int, req: Int, value: Int, index: Int, data: ByteArray? = null) {
                val n = c.controlTransfer(type, req, value, index, data, data?.size ?: 0, TIMEOUT_MS)
                if (n < 0) throw IllegalStateException("the USB chip did not accept its settings")
            }

            private fun le32(v: Int) = byteArrayOf(v.toByte(), (v shr 8).toByte(), (v shr 16).toByte(), (v shr 24).toByte())

            // Silicon Labs AN571: vendor requests to the interface.
            private fun cp210x(c: UsbDeviceConnection, iface: Int) {
                ctrl(c, 0x41, 0x00, 0x0001, iface)           // IFC_ENABLE
                ctrl(c, 0x41, 0x1E, 0, iface, le32(BAUD))    // SET_BAUDRATE
                ctrl(c, 0x41, 0x03, 0x0800, iface)           // SET_LINE_CTL: 8 data bits, no parity, 1 stop
            }

            // WCH CH340/CH341 vendor requests (as in the Linux ch341 driver).
            private fun ch34x(c: UsbDeviceConnection) {
                val buf = ByteArray(2)
                c.controlTransfer(0xC0, 0x5F, 0, 0, buf, 2, TIMEOUT_MS)   // version
                ctrl(c, 0x40, 0xA1, 0, 0)                                  // init
                ch34xBaud(c)
                ctrl(c, 0x40, 0x9A, 0x2518, 0xC3)                          // LCR: RX, TX, 8 bits
                ctrl(c, 0x40, 0xA1, 0x501F, 0xD90A)
                ch34xBaud(c)
            }

            private fun ch34xBaud(c: UsbDeviceConnection) {
                var factor = 1532620800L / BAUD
                var divisor = 3
                while (factor > 0xFFF0 && divisor > 0) {
                    factor = factor shr 3
                    divisor--
                }
                factor = 0x10000 - factor
                divisor = divisor or 0x80 // else the chip waits for a full buffer
                ctrl(c, 0x40, 0x9A, 0x1312, (factor and 0xFF00L).toInt() or divisor)
                ctrl(c, 0x40, 0x9A, 0x0F2C, (factor and 0xFFL).toInt())
            }

            // USB CDC-ACM class requests to the control interface.
            private fun cdc(c: UsbDeviceConnection, iface: Int) {
                val coding = le32(BAUD) + byteArrayOf(0, 0, 8) // 1 stop bit, no parity, 8 bits
                c.controlTransfer(0x21, 0x20, 0, iface, coding, coding.size, TIMEOUT_MS) // SET_LINE_CODING
                c.controlTransfer(0x21, 0x22, 0x03, iface, null, 0, TIMEOUT_MS)         // DTR and RTS on
            }
        }

        fun startReading(onData: (ByteArray) -> Unit, onEnd: (String) -> Unit) {
            reader = Thread {
                val buf = ByteArray(maxOf(inEp.maxPacketSize, 64) * 8)
                var errors = 0
                while (open) {
                    val t0 = SystemClock.elapsedRealtime()
                    val n = conn.bulkTransfer(inEp, buf, buf.size, 200)
                    if (n > 0) {
                        errors = 0
                        onData(buf.copyOf(n))
                    } else if (n < 0 && SystemClock.elapsedRealtime() - t0 < 20) {
                        // Not a timeout: the cable went, or the chip stopped.
                        if (++errors >= 25) {
                            if (open) onEnd("the USB link stopped")
                            return@Thread
                        }
                        SystemClock.sleep(10)
                    }
                }
            }.apply {
                name = "ck-usb-read"
                isDaemon = true
                start()
            }
        }

        fun write(data: ByteArray): Boolean {
            var off = 0
            val chunk = maxOf(outEp.maxPacketSize, 64) * 16
            while (off < data.size && open) {
                val len = minOf(chunk, data.size - off)
                val n = conn.bulkTransfer(outEp, data, off, len, TIMEOUT_MS)
                if (n <= 0) return false
                off += n
            }
            return off == data.size
        }

        fun close() {
            open = false
            try {
                reader?.join(500)
            } catch (_: InterruptedException) {
            }
            for (i in ifaces) conn.releaseInterface(i)
            conn.close()
        }
    }
}
