package com.portal02.cloud

import android.content.Context
import io.nekohasekai.libbox.BridgeOptions
import io.nekohasekai.libbox.BridgeSession
import io.nekohasekai.libbox.CommandServer
import io.nekohasekai.libbox.CommandServerHandler
import io.nekohasekai.libbox.ConnectionOwner
import io.nekohasekai.libbox.InterfaceUpdateListener
import io.nekohasekai.libbox.Libbox
import io.nekohasekai.libbox.LocalDNSTransport
import io.nekohasekai.libbox.NeighborUpdateListener
import io.nekohasekai.libbox.NetworkInterface
import io.nekohasekai.libbox.NetworkInterfaceIterator
import io.nekohasekai.libbox.Notification as LibboxNotification
import io.nekohasekai.libbox.OverrideOptions
import io.nekohasekai.libbox.PlatformInterface
import io.nekohasekai.libbox.PlatformUser
import io.nekohasekai.libbox.ShellSession
import io.nekohasekai.libbox.StringIterator
import io.nekohasekai.libbox.SystemProxyStatus
import io.nekohasekai.libbox.TunOptions
import io.nekohasekai.libbox.WIFIState

/**
 * Temporary no-TUN sing-box core for disconnected latency probing
 * (307): same node outbounds + Clash API, mixed inbound on loopback
 * only, no VPN permission, no system traffic. Started on demand,
 * closed right after the probe. Never runs alongside the real VPN
 * core (Dart only starts it while disconnected).
 */
object ProbeCore : PlatformInterface, CommandServerHandler {
    @Volatile private var server: CommandServer? = null

    @Synchronized
    fun start(ctx: Context, config: String): Boolean {
        stopLocked()
        return try {
            CloudVpnService.ensureSetup(ctx)
            val s = Libbox.newCommandServer(this, this)
            server = s
            s.start()
            s.startOrReloadService(config, OverrideOptions())
            CoreLog.i("[trace] probe core started")
            true
        } catch (e: Exception) {
            CoreLog.w("[trace] probe core start failed: ${e.message}")
            stopLocked()
            false
        }
    }

    @Synchronized
    fun stop() = stopLocked()

    private fun stopLocked() {
        try { server?.closeService() } catch (_: Exception) {}
        try { server?.close() } catch (_: Exception) {}
        if (server != null) CoreLog.i("[trace] probe core stopped")
        server = null
    }

    // PlatformInterface stubs: no TUN, no interface monitor
    // (config sets auto_detect_interface=false for the probe).
    override fun localDNSTransport(): LocalDNSTransport = LocalDnsTransport { null }
    override fun usePlatformAutoDetectInterfaceControl(): Boolean = false
    override fun autoDetectInterfaceControl(fd: Int) {}
    override fun openTun(options: TunOptions): Int {
        throw Exception("probe core has no TUN")
    }
    override fun findConnectionOwner(
        ipProtocol: Int, sourceAddress: String, sourcePort: Int,
        destinationAddress: String, destinationPort: Int
    ): ConnectionOwner {
        throw Exception("process lookup not supported")
    }
    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {}
    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {}
    override fun getInterfaces(): NetworkInterfaceIterator =
        object : NetworkInterfaceIterator {
            override fun hasNext(): Boolean = false
            override fun next(): NetworkInterface {
                throw NoSuchElementException()
            }
        }
    override fun underNetworkExtension(): Boolean = false
    override fun underAppStore(): Boolean = false
    override fun includeAllNetworks(): Boolean = false
    override fun readWIFIState(): WIFIState? = null
    override fun clearDNSCache() {}
    override fun sendNotification(notification: LibboxNotification) {}
    override fun cancelNotification(identifier: String, typeID: Int) {}
    override fun startNeighborMonitor(listener: NeighborUpdateListener) {}
    override fun closeNeighborMonitor(listener: NeighborUpdateListener) {}
    override fun registerMyInterface(name: String) {}
    override fun usePlatformShell(): Boolean = false
    override fun checkPlatformShell() { throw Exception("shell not supported") }
    override fun openShellSession(
        user: PlatformUser, command: String, environ: StringIterator,
        term: String, rows: Int, cols: Int
    ): ShellSession { throw Exception("shell not supported") }
    override fun lookupUser(username: String): PlatformUser {
        throw Exception("user lookup not supported")
    }
    override fun lookupSFTPServer(): String {
        throw Exception("sftp not supported")
    }
    override fun readSystemSSHHostKey(): String {
        throw Exception("ssh not supported")
    }
    override fun tailscaleHostname(): String = ""
    override fun usePlatformBridge(): Boolean = false
    override fun createBridge(options: BridgeOptions): BridgeSession {
        throw Exception("bridge not supported")
    }

    // CommandServerHandler stubs.
    override fun serviceStop() { stop() }
    override fun serviceReload() {}
    override fun getSystemProxyStatus(): SystemProxyStatus {
        val s = SystemProxyStatus()
        s.available = false
        s.enabled = false
        return s
    }
    override fun setSystemProxyEnabled(enabled: Boolean) {}
    override fun triggerNativeCrash() {}
    override fun writeDebugMessage(message: String) { CoreLog.d(message) }
    override fun connectSSHAgent(): Int {
        throw Exception("ssh agent not supported")
    }
}
