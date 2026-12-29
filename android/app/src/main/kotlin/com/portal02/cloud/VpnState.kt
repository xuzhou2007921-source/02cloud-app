package com.portal02.cloud

import android.content.Context
import java.io.File

/** Shared VPN state between MainActivity, CloudVpnService and boot. */
object VpnState {
    @Volatile var state: String = "stopped" // stopped|starting|running|stopping|error
    @Volatile var listener: ((String) -> Unit)? = null
    @Volatile var lastError: String? = null

    fun setError(ctx: Context, message: String) {
        lastError = CoreLog.sanitize(message).take(500)
        prefs(ctx).edit().putString("last_error", lastError).apply()
        set("error")
    }

    fun lastError(ctx: Context): String? =
        lastError ?: prefs(ctx).getString("last_error", null).also { lastError = it }

    fun clearError(ctx: Context) {
        lastError = null
        prefs(ctx).edit().remove("last_error").apply()
    }

    fun set(s: String) {
        state = s
        listener?.invoke(s)
    }

    private fun prefs(ctx: Context) =
        ctx.getSharedPreferences("vpn_state", Context.MODE_PRIVATE)

    /** Persist last config so boot / app-update can restore the tunnel. */
    fun saveConfig(ctx: Context, config: String, wasRunning: Boolean) {
        File(ctx.filesDir, "last_config.json").writeText(config)
        prefs(ctx).edit().putBoolean("was_running", wasRunning).apply()
    }

    fun setWasRunning(ctx: Context, wasRunning: Boolean) {
        prefs(ctx).edit().putBoolean("was_running", wasRunning).apply()
    }

    fun wasRunning(ctx: Context): Boolean =
        prefs(ctx).getBoolean("was_running", false)

    fun lastConfig(ctx: Context): String? {
        val f = File(ctx.filesDir, "last_config.json")
        return if (f.exists()) f.readText() else null
    }

    /** Remove persisted config containing node credentials on explicit disconnect/logout. */
    fun clearConfig(ctx: Context) {
        val f = File(ctx.filesDir, "last_config.json")
        if (f.exists()) f.delete()
        prefs(ctx).edit().putBoolean("was_running", false).apply()
    }
}
