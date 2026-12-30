package com.portal02.cloud

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest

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
                    "clearConfig" -> {
                        VpnState.clearConfig(this)
                        result.success(null)
                    }
                    "state" -> result.success(VpnState.state)
                    "ruleSetDir" -> result.success(extractRuleSets())
                    "logs" -> {
                        CoreLog.init(this)
                        val coreFile = java.io.File(filesDir, "sing-box-core.log")
                        val coreTail = try {
                            if (coreFile.exists()) {
                                CoreLog.sanitize(
                                    coreFile.readLines().takeLast(1500)
                                        .joinToString("\n")
                                )
                            } else ""
                        } catch (_: Exception) {
                            ""
                        }
                        result.success(
                            listOf(CoreLog.readTail(), coreTail)
                                .filter { it.isNotBlank() }
                                .joinToString("\n--- sing-box core ---\n")
                        )
                    }
                    "clearLogs" -> {
                        CoreLog.init(this)
                        CoreLog.clear()
                        try {
                            java.io.File(filesDir, "sing-box-core.log").writeText("")
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    }
                    "lastError" -> result.success(VpnState.lastError(this))
                    "logFilePath" -> result.success(
                        java.io.File(filesDir, "sing-box-core.log").absolutePath
                    )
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

        // In-app update (see lib/src/updater.dart): check the
        // install-unknown-apps switch, open its settings page, and
        // hand the hash-verified APK to the system installer.
        MethodChannel(messenger, "com.portal02.cloud/update")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "canInstall" -> result.success(
                        Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                            packageManager.canRequestPackageInstalls()
                    )
                    "openInstallSettings" -> {
                        try {
                            startActivity(
                                Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName")
                                )
                            )
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("settings", "打不开系统设置", null)
                        }
                    }
                    "verifyApk" -> {
                        val path = call.argument<String>("path")
                        val problem = if (path.isNullOrEmpty()) {
                            "安装包不见了，请重新点更新"
                        } else {
                            verifyUpdateApk(path)
                        }
                        if (problem == null) {
                            result.success(null)
                        } else {
                            result.error("verify", problem, null)
                        }
                    }
                    "installApk" -> {
                        val path = call.argument<String>("path")
                        val problem = if (path.isNullOrEmpty()) null
                            else verifyUpdateApk(path)
                        if (problem != null) {
                            result.error("verify", problem, null)
                        } else if (path.isNullOrEmpty()) {
                            result.error("bad_path", "安装包不见了，请重新点更新", null)
                        } else {
                            try {
                                val file = File(path)
                                val uri = FileProvider.getUriForFile(
                                    this, "$packageName.fileprovider", file
                                )
                                val intent = Intent(Intent.ACTION_VIEW).apply {
                                    setDataAndType(
                                        uri,
                                        "application/vnd.android.package-archive"
                                    )
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(intent)
                                result.success(null)
                            } catch (e: Exception) {
                                result.error(
                                    "install",
                                    "打不开系统安装界面，请到 02yun.top 网站下载安装",
                                    null
                                )
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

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
        // NOTE: do not request POST_NOTIFICATIONS at the same time as the
        // VPN consent dialog — stacking two system dialogs can cancel
        // the consent result on some OEM ROMs (first-connect failure).
        val intent = VpnService.prepare(this)
        if (intent == null) {
            requestNotificationPermission()
            result.success(true)
        } else {
            pendingVpnResult = result
            @Suppress("DEPRECATION")
            startActivityForResult(intent, 1001)
        }
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(
                this, Manifest.permission.POST_NOTIFICATIONS
            ) != PackageManager.PERMISSION_GRANTED
        ) {
            ActivityCompat.requestPermissions(
                this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1002
            )
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 1001) {
            val granted = resultCode == Activity.RESULT_OK
            if (granted) requestNotificationPermission()
            pendingVpnResult?.success(granted)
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
                        val tmp = File(dir, "$name.tmp")
                        tmp.writeBytes(bytes)
                        if (!tmp.renameTo(out)) {
                            out.writeBytes(bytes)
                            tmp.delete()
                        }
                    }
                }
                check(out.length() > 0) { "empty rule-set $name" }
            }
            CoreLog.init(this)
            CoreLog.i("rule-sets ready in ${dir.absolutePath}")
            dir.absolutePath
        } catch (e: Exception) {
            CoreLog.init(this)
            CoreLog.e("rule-set extract failed", e)
            null
        }
    }

    /**
     * In-app update guard: the downloaded APK must be this same app
     * (package name), a newer versionCode, and signed with the same
     * certificate as the running app. Returns a plain-language
     * problem, or null when the APK is safe to hand to the installer.
     */
    private fun verifyUpdateApk(path: String): String? {
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            @Suppress("DEPRECATION") PackageManager.GET_SIGNATURES
        }
        val archive = try {
            packageManager.getPackageArchiveInfo(path, flags)
        } catch (e: Exception) {
            null
        } ?: return "下载的安装包对不上，已取消安装，请重新点更新"
        if (archive.packageName != packageName) {
            return "下载的安装包对不上，已取消安装，请重新点更新"
        }
        val own = try {
            packageManager.getPackageInfo(packageName, flags)
        } catch (e: Exception) {
            null
        } ?: return "下载的安装包对不上，已取消安装，请重新点更新"
        if (versionCodeOf(archive) <= versionCodeOf(own)) {
            return "下载的不是新版本，已取消安装"
        }
        val archiveCerts = signingDigests(archive)
        val ownCerts = signingDigests(own)
        if (archiveCerts.isEmpty() || archiveCerts != ownCerts) {
            return "下载的安装包对不上，已取消安装，请重新点更新"
        }
        return null
    }

    private fun versionCodeOf(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            @Suppress("DEPRECATION") info.versionCode.toLong()
        }

    private fun signingDigests(info: PackageInfo): Set<String> {
        val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.signingInfo?.apkContentsSigners
        } else {
            @Suppress("DEPRECATION") info.signatures
        } ?: return emptySet()
        return signatures.map { sig ->
            MessageDigest.getInstance("SHA-256").digest(sig.toByteArray())
                .joinToString("") { "%02x".format(it) }
        }.toSet()
    }
}
