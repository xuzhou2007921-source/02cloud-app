package com.portal02.cloud

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.VpnService
import androidx.core.content.ContextCompat

/** Restore the tunnel after reboot / app update if it was running. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (!VpnState.wasRunning(context)) return
        if (VpnState.lastConfig(context).isNullOrEmpty()) return
        // VPN consent survives reboot for the always-on/last app; if the
        // system still needs consent we cannot show UI from here.
        if (VpnService.prepare(context) != null) return
        val service = Intent(context, CloudVpnService::class.java)
            .setAction(CloudVpnService.ACTION_START)
        try {
            ContextCompat.startForegroundService(context, service)
        } catch (_: Exception) {
        }
    }
}
