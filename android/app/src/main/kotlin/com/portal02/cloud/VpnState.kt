package com.portal02.cloud

import android.content.Context
import java.io.File

/** Shared VPN state between MainActivity, CloudVpnService and boot. */
object VpnState {
    @Volatile var state: String = "stopped" // stopped|starting|running|stopping|error
    @Volatile var listener: ((String) -> Unit)? = null
    @Volatile var lastError: String? = null

    // The persisted config contains node credentials, so it is stored
    // AES-GCM encrypted under its own Keystore alias (see SecureStore),
    // never as plaintext JSON. The "enc:v1:" prefix distinguishes the
    // encrypted format from legacy plaintext files written by older
    // versions; legacy files are deleted unread rather than used.
    private const val CONFIG_FILE = "last_config.json"
    private const val CONFIG_PREFIX = "enc:v1:"
    private const val CONFIG_ALIAS = "portal02_config_key"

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

    /**
     * Persist last config (encrypted) so boot / app-update / sticky
     * restart can restore the tunnel. If encryption fails we store
     * nothing rather than falling back to plaintext, and clear the
     * restore flag so boot does not try to restore from nothing.
     */
    fun saveConfig(ctx: Context, config: String, wasRunning: Boolean) {
        try {
            val encrypted = CONFIG_PREFIX + SecureStore.encrypt(config, CONFIG_ALIAS)
            val target = File(ctx.filesDir, CONFIG_FILE)
            val tmp = File(ctx.filesDir, "$CONFIG_FILE.tmp")
            tmp.writeText(encrypted)
            if (!tmp.renameTo(target)) {
                target.writeText(encrypted)
                tmp.delete()
            }
            prefs(ctx).edit().putBoolean("was_running", wasRunning).apply()
        } catch (e: Exception) {
            CoreLog.e("save encrypted config failed; boot restore disabled", e)
            prefs(ctx).edit().putBoolean("was_running", false).apply()
        }
    }

    fun setWasRunning(ctx: Context, wasRunning: Boolean) {
        prefs(ctx).edit().putBoolean("was_running", wasRunning).apply()
    }

    fun wasRunning(ctx: Context): Boolean =
        prefs(ctx).getBoolean("was_running", false)

    fun lastConfig(ctx: Context): String? {
        val f = File(ctx.filesDir, CONFIG_FILE)
        if (!f.exists()) return null
        val raw = try {
            f.readText()
        } catch (e: Exception) {
            CoreLog.e("read persisted config failed", e)
            return null
        }
        if (!raw.startsWith(CONFIG_PREFIX)) {
            // Legacy plaintext config from an older version: delete it
            // unused instead of trusting credentials stored in clear.
            CoreLog.w("legacy plaintext persisted config found; deleting it unused")
            try {
                f.delete()
            } catch (_: Exception) {
            }
            prefs(ctx).edit().putBoolean("was_running", false).apply()
            return null
        }
        return try {
            SecureStore.decrypt(raw.removePrefix(CONFIG_PREFIX), CONFIG_ALIAS)
        } catch (e: Exception) {
            // Key invalidated or file corrupted: drop it so restore
            // paths stop retrying with an unreadable config.
            CoreLog.e("decrypt persisted config failed; deleting it", e)
            try {
                f.delete()
            } catch (_: Exception) {
            }
            prefs(ctx).edit().putBoolean("was_running", false).apply()
            null
        }
    }

    /** Remove persisted config containing node credentials on explicit disconnect/logout/revoke. */
    fun clearConfig(ctx: Context) {
        for (name in listOf(CONFIG_FILE, "$CONFIG_FILE.tmp")) {
            val f = File(ctx.filesDir, name)
            if (f.exists()) f.delete()
        }
        prefs(ctx).edit().putBoolean("was_running", false).apply()
    }
}
