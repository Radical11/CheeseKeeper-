package io.cheesekeeper.app

import android.content.pm.ApplicationInfo
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var usbSerial: UsbSerial? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Release builds: no screenshots or screen recording, and a blank
        // thumbnail in the recent-apps list (the recovery phrase is shown
        // during setup). Debug builds stay capturable for development.
        val debuggable = (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        if (!debuggable) {
            window.setFlags(WindowManager.LayoutParams.FLAG_SECURE, WindowManager.LayoutParams.FLAG_SECURE)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // The USB cable link (pairing goes over it): UsbSerial.kt.
        usbSerial = UsbSerial(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        // The phone key share (lib/core/crypto/phone_share.dart): an HMAC key
        // in the Android Keystore. Keystore calls can be slow (StrongBox), so
        // they run off the UI thread.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "io.cheesekeeper/keystore")
            .setMethodCallHandler { call, result ->
                val alias = call.argument<String>("alias")
                if (alias == null || !alias.startsWith("ck_share_")) {
                    result.error("bad_alias", "alias must start with ck_share_", null)
                    return@setMethodCallHandler
                }
                val data = call.argument<ByteArray>("data")
                worker.execute {
                    try {
                        val value: Any? = when (call.method) {
                            "ensure" -> KeyShare.ensure(alias)
                            "level" -> KeyShare.level(alias)
                            "mac" -> KeyShare.mac(alias, data ?: ByteArray(0))
                            "delete" -> { KeyShare.delete(alias); null }
                            else -> { main.post { result.notImplemented() }; return@execute }
                        }
                        main.post { result.success(value) }
                    } catch (e: KeyShare.Locked) {
                        main.post { result.error("locked", e.message, null) }
                    } catch (e: KeyShare.Missing) {
                        main.post { result.error("missing", e.message, null) }
                    } catch (e: Exception) {
                        main.post { result.error("keystore", e.toString(), null) }
                    }
                }
            }
    }

    override fun onDestroy() {
        usbSerial?.dispose()
        usbSerial = null
        worker.shutdown()
        super.onDestroy()
    }
}
