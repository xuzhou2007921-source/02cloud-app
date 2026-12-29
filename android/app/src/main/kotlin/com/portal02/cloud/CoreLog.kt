package com.portal02.cloud

import android.content.Context
import android.util.Log
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Persistent, sanitized core log so connection failures are diagnosable
 * in-app （我的 → 查看日志） instead of only via adb. Everything written
 * here is sanitized first: credentials, tokens, UUIDs and node server
 * addresses never reach the file, so users can safely copy/share it.
 */
object CoreLog {
    private const val TAG = "02CloudVpn"
    private const val MAX_BYTES = 512 * 1024
    private val lock = Any()
    @Volatile private var file: File? = null
    private val timeFmt = SimpleDateFormat("MM-dd HH:mm:ss", Locale.US)

    fun init(ctx: Context) {
        if (file == null) {
            synchronized(lock) {
                if (file == null) file = File(ctx.filesDir, "core.log")
            }
        }
    }

    fun i(msg: String) = append("I", msg)
    fun w(msg: String) = append("W", msg)
    fun e(msg: String, t: Throwable? = null) {
        append("E", if (t == null) msg else "$msg: ${t.javaClass.simpleName}: ${t.message}")
        if (t != null) append("E", Log.getStackTraceString(t).take(4000))
    }
    fun d(msg: String) = append("D", msg)

    private fun append(level: String, msg: String) {
        val clean = sanitize(msg)
        Log.println(
            when (level) {
                "E" -> Log.ERROR
                "W" -> Log.WARN
                "D" -> Log.DEBUG
                else -> Log.INFO
            },
            TAG, clean
        )
        val f = file ?: return
        synchronized(lock) {
            try {
                if (f.exists() && f.length() > MAX_BYTES) {
                    val tail = f.readText().takeLast(MAX_BYTES / 2)
                    f.writeText(tail.substringAfter('\n', tail))
                }
                f.appendText("${timeFmt.format(Date())} $level $clean\n")
            } catch (_: Exception) {
            }
        }
    }

    /** Last [maxLines] lines, re-sanitized on the way out. */
    fun readTail(maxLines: Int = 400): String {
        val f = file ?: return ""
        return try {
            synchronized(lock) {
                if (!f.exists()) ""
                else sanitize(f.readLines().takeLast(maxLines).joinToString("\n"))
            }
        } catch (_: Exception) {
            ""
        }
    }

    fun clear() {
        synchronized(lock) {
            try {
                file?.writeText("")
            } catch (_: Exception) {
            }
        }
    }

    private val uuidRe = Regex(
        "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
    )
    private val kvRe = Regex(
        "(?i)(password|passwd|token|secret|credential|uuid|public_key|short_id|pbk|sid|authorization)" +
            "(\\s*[:=]\\s*|\\s+)(\\S+)"
    )
    private val bearerRe = Regex("(?i)Bearer\\s+\\S+")
    private val longSecretRe = Regex("[A-Za-z0-9_\\-+/=]{32,}")
    private val ipv4Re = Regex("\\b(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\b")

    fun sanitize(raw: String): String {
        var s = raw
        s = bearerRe.replace(s, "Bearer ***")
        s = kvRe.replace(s) { m -> "${m.groupValues[1]}${m.groupValues[2]}***" }
        s = uuidRe.replace(s, "***uuid***")
        s = ipv4Re.replace(s) { m ->
            val ip = m.value
            // Keep loopback / TUN / fakeip ranges (diagnostically useful,
            // not identifying); hide everything else (node servers, LAN).
            if (ip.startsWith("127.") || ip.startsWith("172.19.") ||
                ip.startsWith("198.18.") || ip.startsWith("198.19.") ||
                ip == "0.0.0.0" || ip == "8.8.8.8" || ip == "223.5.5.5"
            ) ip else "***ip***"
        }
        s = longSecretRe.replace(s) { m ->
            // Keep plain words/paths readable; only mask mixed secrets.
            val v = m.value
            if (v.any { it.isDigit() } && v.any { it.isLetter() }) "***" else v
        }
        return s
    }
}
