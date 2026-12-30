package com.portal02.cloud

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.VpnService
import androidx.core.content.ContextCompat

/** Restore the tunnel after reboot / app update if it was running. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        CoreLog.init(context)
        // Whitelist: only the two protected system broadcasts declared
        // in the manifest may trigger a restore. The receiver is also
        // exported=false; system broadcasts still reach it, other apps
        // cannot trigger it.
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED -> Unit
            else -> {
                CoreLog.w("BootReceiver ignoring unexpected action=${intent.action}")
                return
            }
        }
        try {
            if (!VpnState.wasRunning(context)) {
                CoreLog.i("boot restore skipped: VPN was not running")
                return
            }
            if (VpnState.lastConfig(context).isNullOrEmpty()) {
                CoreLog.w("boot restore skipped: no persisted config")
                return
            }
            // VPN consent survives reboot for the always-on/last app; if
            // the system still needs consent we cannot show UI from here.
            if (VpnService.prepare(context) != null) {
                CoreLog.w("boot restore skipped: VPN consent needed, user must open the app")
                return
            }
            val service = Intent(context, CloudVpnService::class.java)
                .setAction(CloudVpnService.ACTION_START)
            ContextCompat.startForegroundService(context, service)
            CoreLog.i("boot restore: VPN service start requested (${intent.action})")
        } catch (e: Exception) {
            // e.g. foreground-service start not allowed after
            // MY_PACKAGE_REPLACED on some Android versions. Log it so
            // "did not auto-reconnect after update" is diagnosable;
            // the user can still connect manually from the app.
            CoreLog.e("boot restore failed (${intent.action})", e)
        }
    }
}
