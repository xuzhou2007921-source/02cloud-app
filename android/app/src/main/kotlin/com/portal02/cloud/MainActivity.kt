package com.portal02.cloud

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Build
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {

    private var pendingVpnResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        MethodChannel(messenger, "com.portal02.cloud/core")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "prepareVpn" -> prepareVpn(result)
                    "start" -> {
                        val config = call.argument<String>("config")
                        if (config.isNullOrEmpty()) {
                            result.error("bad_config", "配置为空", null)
                        } else {
                            val intent = Intent(this, CloudVpnService::class.java)
                                .setAction(CloudVpnService.ACTION_START)
                                .putExtra(CloudVpnService.EXTRA_CONFIG, config)
                            ContextCompat.startForegroundService(this, intent)
                            result.success(null)
                        }
                    }
                    "stop" -> {
                        val intent = Intent(this, CloudVpnService::class.java)
                            .setAction(CloudVpnService.ACTION_STOP)
                        startService(intent)
                        result.success(null)
                    }
                    "state" -> result.success(VpnState.state)
                    "ruleSetDir" -> result.success(extractRuleSets())
                    else -> result.notImplemented()
                }
            }

        EventChannel(messenger, "com.portal02.cloud/core_state")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    VpnState.listener = { s ->
                        runOnUiThread { events?.success(s) }
                    }
                    events?.success(VpnState.state)
                }

                override fun onCancel(arguments: Any?) {
                    VpnState.listener = null
                }
            })

        MethodChannel(messenger, "com.portal02.cloud/secure")
            .setMethodCallHandler { call, result ->
                val value = call.argument<String>("value") ?: ""
                try {
                    when (call.method) {
                        "encrypt" -> result.success(SecureStore.encrypt(value))
                        "decrypt" -> result.success(SecureStore.decrypt(value))
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("secure", e.message, null)
                }
            }
    }

    private fun prepareVpn(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(
                this, Manifest.permission.POST_NOTIFICATIONS
            ) != PackageManager.PERMISSION_GRANTED
        ) {
            ActivityCompat.requestPermissions(
                this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1002
            )
        }
        val intent = VpnService.prepare(this)
        if (intent == null) {
            result.success(true)
        } else {
            pendingVpnResult = result
            @Suppress("DEPRECATION")
            startActivityForResult(intent, 1001)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 1001) {
            pendingVpnResult?.success(resultCode == Activity.RESULT_OK)
            pendingVpnResult = null
        }
    }

    /** Extract bundled geoip/geosite rule-sets to private storage. */
    private fun extractRuleSets(): String? {
        return try {
            val dir = File(filesDir, "rules").apply { mkdirs() }
            for (name in listOf("geoip-cn.srs", "geosite-cn.srs")) {
                val out = File(dir, name)
                // Flutter assets live under flutter_assets/ in the APK.
                assets.open("flutter_assets/assets/rules/$name").use { input ->
                    val bytes = input.readBytes()
                    if (!out.exists() || out.length() != bytes.size.toLong()) {
                        out.writeBytes(bytes)
                    }
                }
            }
            dir.absolutePath
        } catch (e: Exception) {
            null
        }
    }
}
