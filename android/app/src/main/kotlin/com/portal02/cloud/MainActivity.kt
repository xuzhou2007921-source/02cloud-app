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
                            rotateCoreLogIfStopped()
                            val intent = Intent(this, CloudVpnService::class.java)
                                .setAction(CloudVpnService.ACTION_START)
                                .putExtra(CloudVpnService.EXTRA_CONFIG, config)
                            CoreLog.init(this)
                            CoreLog.i("[trace] start intent sent")
                            ContextCompat.startForegroundService(this, intent)
                            result.success(null)
                        }
                    }
                    "stop" -> {
                        CoreLog.init(this)
                        CoreLog.i("[trace] stop received in activity")
                        // 308: call the running service instance
                        // directly. startService() from the
                        // background can throw / be silently
                        // dropped on modern Android, leaving the
                        // VPN up with no error anywhere.
                        val service = CloudVpnService.instance
                        if (service != null) {
                            service.requestStopFromApp()
                        } else {
                            // No service instance: nothing is
                            // running; clear restore state so a
                            // sticky/boot restart cannot revive it.
                            VpnState.clearConfig(this)
                            VpnState.set("stopped")
                            CoreLog.i("[trace] stop: no service instance, already stopped")
                        }
                        result.success(null)
                    }
                    "cancelPrepare" -> {
                        // 308: Dart prepare timed out; drop the
                        // pending result so a late consent answer
                        // completes nothing and dialogs don't stack.
                        pendingVpnResult = null
                        result.success(null)
                    }
                    "clearConfig" -> {
                        VpnState.clearConfig(this)
                        result.success(null)
                    }
                    "state" -> result.success(VpnState.state)
                    "requestNotifications" -> {
                        requestNotificationPermission()
                        result.success(null)
                    }
                    "trace" -> {
                        CoreLog.init(this)
                        CoreLog.i("[trace] " + (call.argument<String>("message") ?: ""))
                        result.success(null)
                    }
                    "startProbeCore" -> {
                        val config = call.argument<String>("config")
                        if (config.isNullOrEmpty()) {
                            result.success(false)
                        } else {
                            Thread {
                                val ok = ProbeCore.start(this, config)
                                runOnUiThread { result.success(ok) }
                            }.start()
                        }
                    }
                    "stopProbeCore" -> {
                        // 308: synchronous wait — Dart must know
                        // the probe core/ports are really gone
                        // before freeing the operation lock.
                        Thread {
                            ProbeCore.stop()
                            runOnUiThread { result.success(null) }
                        }.start()
                    }
                    "refreshInterface" -> {
                        CloudVpnService.instance
                            ?.refreshDefaultInterfaceFromApp()
                        result.success(null)
                    }
                    "ruleSetDir" -> result.success(extractRuleSets())
                    "logs" -> {
                        CoreLog.init(this)
                        val coreFile = java.io.File(filesDir, "sing-box-core.log")
                        val coreTail = try {
                            if (coreFile.exists()) {
                                // 308: bounded tail read, never
                                // the whole (unbounded) core log.
                                CoreLog.sanitize(
                                    String(
                                        CoreLog.readTailBytes(coreFile, 512 * 1024),
                                        Charsets.UTF_8
                                    ).lines().takeLast(1500)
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
        // 307: never request POST_NOTIFICATIONS here. Stacking it on
        // the VPN consent dialog (or firing it right before
        // startForegroundService) breaks the first connect on some
        // ROMs; Dart requests it after a successful connect.
        CoreLog.init(this)
        CoreLog.i("[trace] prepare start")
        if (pendingVpnResult != null) {
            // 308: a consent dialog is already up; never stack a
            // second one or overwrite the pending result.
            CoreLog.i("[trace] prepare already pending, not stacking dialog")
            result.success(false)
            return
        }
        val intent = VpnService.prepare(this)
        if (intent == null) {
            CoreLog.i("[trace] prepare already granted")
            result.success(true)
        } else {
            pendingVpnResult = result
            CoreLog.i("[trace] prepare consent dialog shown")
            @Suppress("DEPRECATION")
            startActivityForResult(intent, 1001)
        }
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (ContextCompat.checkSelfPermission(
                this, Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
        ) return
        // 308: ask once ever and remember — re-asking after every
        // healthy connect nags users who already declined.
        val prefs = getSharedPreferences("vpn_state", MODE_PRIVATE)
        if (prefs.getBoolean("notif_permission_requested", false)) return
        prefs.edit().putBoolean("notif_permission_requested", true).apply()
        ActivityCompat.requestPermissions(
            this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1002
        )
    }

    /** Cap sing-box-core.log (308): rotate before a fresh start
     *  while the core is stopped, keeping the last 1 MiB. */
    private fun rotateCoreLogIfStopped() {
        try {
            if (VpnState.state == "running" || VpnState.state == "starting") return
            val f = java.io.File(filesDir, "sing-box-core.log")
            if (f.exists() && f.length() > 4 * 1024 * 1024) {
                val tail = CoreLog.readTailBytes(f, 1024 * 1024)
                f.writeBytes(tail)
                CoreLog.i("[trace] sing-box core log rotated")
            }
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        // 308: never leak a pending prepare result.
        pendingVpnResult?.success(false)
        pendingVpnResult = null
        super.onDestroy()
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 1001) {
            val granted = resultCode == Activity.RESULT_OK
            CoreLog.init(this)
            CoreLog.i("[trace] prepare consent result granted=$granted")
            pendingVpnResult?.success(granted)
            pendingVpnResult = null
        }
    }

    /**
     * Extract bundled geoip/geosite rule-sets to private storage.
     *
     * Freshness is decided by SHA-256, not length: a new APK whose
     * rule-set happens to have the same length as the extracted copy
     * must still replace it, and a same-length corrupted copy (e.g.
     * power loss mid-write) must self-heal instead of making every
     * connect fail in the core. Rewrites are atomic (tmp file + fsync
     * + rename) and verified by hash afterwards.
     *
     * Returns the directory path, or null on any failure so the Dart
     * side can tell extraction failed (it decides how to warn/connect).
     */
    private fun extractRuleSets(): String? {
        return try {
            val dir = File(filesDir, "rules")
            if (!dir.exists()) dir.mkdirs()
            check(dir.isDirectory) { "rule-set dir unavailable" }
            for (name in listOf("geoip-cn.srs", "geosite-cn.srs")) {
                val out = File(dir, name)
                // Flutter assets live under flutter_assets/ in the APK.
                val bytes = assets.open("flutter_assets/assets/rules/$name")
                    .use { it.readBytes() }
                check(bytes.isNotEmpty()) { "empty bundled rule-set $name" }
                val assetHash = sha256Hex(bytes)
                val existingHash = if (out.isFile && out.length() > 0) {
                    try {
                        sha256Hex(out)
                    } catch (_: Exception) {
                        null
                    }
                } else {
                    null
                }
                if (existingHash == assetHash) {
                    CoreLog.init(this)
                    CoreLog.i("rule-set $name up to date (hash match)")
                    continue
                }
                val tmp = File(dir, "$name.tmp")
                try {
                    java.io.FileOutputStream(tmp).use { stream ->
                        stream.write(bytes)
                        stream.flush()
                        stream.fd.sync()
                    }
                    if (!tmp.renameTo(out)) {
                        // renameTo over an existing file should replace
                        // it on Android; if it refuses, remove the stale
                        // copy and retry rather than writing in place
                        // (a partial in-place write is exactly the
                        // corruption this is meant to heal).
                        if (out.exists() && !out.delete()) {
                            throw java.io.IOException(
                                "cannot replace rule-set $name"
                            )
                        }
                        if (!tmp.renameTo(out)) {
                            throw java.io.IOException(
                                "cannot install rule-set $name"
                            )
                        }
                    }
                } finally {
                    if (tmp.exists()) tmp.delete()
                }
                check(out.length() == bytes.size.toLong() &&
                    sha256Hex(out) == assetHash) {
                    "rule-set $name hash mismatch after extract"
                }
                CoreLog.init(this)
                CoreLog.i(
                    "rule-set $name extracted " +
                        if (existingHash == null) "(was missing/unreadable)"
                        else "(hash changed)"
                )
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

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it) }

    private fun sha256Hex(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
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
