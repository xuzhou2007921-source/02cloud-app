package com.portal02.cloud

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.util.Log
import androidx.core.app.NotificationCompat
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
import io.nekohasekai.libbox.SetupOptions
import io.nekohasekai.libbox.ShellSession
import io.nekohasekai.libbox.StringIterator
import io.nekohasekai.libbox.SystemProxyStatus
import io.nekohasekai.libbox.TunOptions
import io.nekohasekai.libbox.WIFIState
import java.io.File
import java.net.Inet4Address
import java.net.Inet6Address

/**
 * VpnService hosting the sing-box core (libbox). Implements libbox
 * PlatformInterface: TUN fd creation, socket protection, default
 * interface monitoring, interface enumeration. Everything else
 * (protocols, routing, DNS) is the core's job; config JSON comes from
 * Dart (lib/src/config_gen.dart) via MainActivity channel.
 */
class CloudVpnService : VpnService(), PlatformInterface, CommandServerHandler {

    companion object {
        const val ACTION_START = "com.portal02.cloud.START"
        const val ACTION_STOP = "com.portal02.cloud.STOP"
        const val EXTRA_CONFIG = "config"
        private const val TAG = "02CloudVpn"
        private const val CHANNEL_ID = "vpn"
        private const val NOTIFICATION_ID = 1

        @Volatile private var setupDone = false

        fun ensureSetup(ctx: Context) {
            if (setupDone) return
            synchronized(this) {
                if (setupDone) return
                val base = File(ctx.filesDir, "sing-box").apply { mkdirs() }
                val opts = SetupOptions()
                opts.basePath = base.absolutePath
                opts.workingPath = base.absolutePath
                opts.tempPath = ctx.cacheDir.absolutePath
                opts.fixAndroidStack = true
                opts.logMaxLines = 3000L
                opts.appVersion = "2.0.3"
                opts.appMarketingVersion = "2.0.3"
                Libbox.setup(opts)
                setupDone = true
                CoreLog.init(ctx)
                CoreLog.i("libbox setup done, core ${Libbox.version()}")
            }
        }
    }

    private var commandServer: CommandServer? = null
    private var tunFd: ParcelFileDescriptor? = null
    private var interfaceListener: InterfaceUpdateListener? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        CoreLog.init(this)
        try {
            return onStartCommandInner(intent)
        } catch (e: Exception) {
            // e.g. foreground-service start rejected: surface as error
            // state instead of leaving the UI stuck on 连接中.
            CoreLog.e("onStartCommand failed", e)
            VpnState.setError(this, e.message ?: "服务启动失败")
            stopSelf()
            return START_NOT_STICKY
        }
    }

    private fun onStartCommandInner(intent: Intent?): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                VpnState.set("stopping")
                Thread({
                    stopCore(clearConfig = true)
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                }, "core-stop").start()
                return START_NOT_STICKY
            }
            else -> {
                val config = intent?.getStringExtra(EXTRA_CONFIG)
                    ?: VpnState.lastConfig(this)
                if (config.isNullOrEmpty()) {
                    CoreLog.e("start without config")
                    VpnState.setError(this, "没有可用的节点配置")
                    stopSelf()
                    return START_NOT_STICKY
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    startForeground(
                        NOTIFICATION_ID, buildNotification(),
                        android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
                    )
                } else {
                    startForeground(NOTIFICATION_ID, buildNotification())
                }
                Thread({ startCore(config) }, "core-start").start()
            }
        }
        return START_STICKY
    }

    override fun onRevoke() {
        stopCore()
        stopSelf()
        super.onRevoke()
    }

    override fun onDestroy() {
        stopCore()
        super.onDestroy()
    }

    private val coreLock = Any()

    private fun startCore(config: String) {
        synchronized(coreLock) {
            try {
                CoreLog.i("starting core (config ${config.length} bytes)")
                VpnState.set("starting")
                ensureSetup(this)
                val server = commandServer ?: Libbox.newCommandServer(this, this).also {
                    it.start()
                    commandServer = it
                    CoreLog.i("command server created")
                }
                server.startOrReloadService(config, OverrideOptions())
                VpnState.saveConfig(this, config, true)
                VpnState.clearError(this)
                VpnState.set("running")
                CoreLog.i("core running")
            } catch (e: Exception) {
                CoreLog.e("start core failed", e)
                // Drop the command server so a retry starts from a clean
                // core instead of reloading into a half-dead instance.
                try {
                    commandServer?.closeService()
                } catch (_: Exception) {
                }
                commandServer = null
                try {
                    tunFd?.close()
                } catch (_: Exception) {
                }
                tunFd = null
                VpnState.setError(this, e.message ?: "核心启动失败")
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
        }
    }

    private fun stopCore(clearConfig: Boolean = false) {
        synchronized(coreLock) {
            CoreLog.i("stopping core")
            try {
                commandServer?.closeService()
            } catch (e: Exception) {
                CoreLog.w("closeService: ${e.message}")
            }
            try {
                tunFd?.close()
            } catch (_: Exception) {
            }
            tunFd = null
            if (clearConfig) {
                VpnState.clearConfig(this)
            } else {
                VpnState.setWasRunning(this, false)
            }
            if (VpnState.state != "error") VpnState.set("stopped")
        }
    }

    private fun buildNotification(): Notification {
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "VPN 连接", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val openIntent = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val stopIntent = PendingIntent.getService(
            this, 1,
            Intent(this, CloudVpnService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("02 云已连接")
            .setContentText("点按打开 02 云")
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentIntent(openIntent)
            .setOngoing(true)
            .addAction(0, "断开", stopIntent)
            .build()
    }

    // ------------------------------------------------ PlatformInterface

    override fun localDNSTransport(): LocalDNSTransport? = null

    override fun usePlatformAutoDetectInterfaceControl(): Boolean = true

    override fun autoDetectInterfaceControl(fd: Int) {
        if (!protect(fd)) throw Exception("protect socket failed")
    }

    override fun openTun(options: TunOptions): Int {
        val builder = Builder()
            .setSession("02 云")
            .setMtu(options.getMTU())
            .setBlocking(false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(false)
        }
        val inet4 = options.inet4Address
        while (inet4.hasNext()) {
            val p = inet4.next()
            builder.addAddress(p.address(), p.prefix())
        }
        val inet6 = options.inet6Address
        while (inet6.hasNext()) {
            val p = inet6.next()
            builder.addAddress(p.address(), p.prefix())
        }
        if (options.autoRoute) {
            val r4 = options.inet4RouteAddress
            var hasRoute4 = false
            while (r4.hasNext()) {
                val p = r4.next()
                builder.addRoute(p.address(), p.prefix())
                hasRoute4 = true
            }
            if (!hasRoute4) builder.addRoute("0.0.0.0", 0)
            val r6 = options.inet6RouteAddress
            var hasRoute6 = false
            while (r6.hasNext()) {
                val p = r6.next()
                builder.addRoute(p.address(), p.prefix())
                hasRoute6 = true
            }
            if (!hasRoute6) {
                try {
                    builder.addRoute("::", 0)
                } catch (_: Exception) {
                }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val e4 = options.inet4RouteExcludeAddress
                while (e4.hasNext()) {
                    val p = e4.next()
                    try {
                        builder.excludeRoute(
                            android.net.IpPrefix(
                                java.net.InetAddress.getByName(p.address()), p.prefix()
                            )
                        )
                    } catch (_: Exception) {
                    }
                }
                val e6 = options.inet6RouteExcludeAddress
                while (e6.hasNext()) {
                    val p = e6.next()
                    try {
                        builder.excludeRoute(
                            android.net.IpPrefix(
                                java.net.InetAddress.getByName(p.address()), p.prefix()
                            )
                        )
                    } catch (_: Exception) {
                    }
                }
            }
        }
        try {
            val dns = options.getDNSServerAddress()
            while (dns.hasNext()) builder.addDnsServer(dns.next())
        } catch (_: Exception) {
        }
        val include = options.includePackage
        var hasInclude = false
        while (include.hasNext()) {
            hasInclude = true
            try {
                builder.addAllowedApplication(include.next())
            } catch (_: PackageManager.NameNotFoundException) {
            }
        }
        if (!hasInclude) {
            // Never route our own traffic (portal API, core dials are
            // protected, but keep the app itself out of the tunnel).
            try {
                builder.addDisallowedApplication(packageName)
            } catch (_: PackageManager.NameNotFoundException) {
            }
            val exclude = options.excludePackage
            while (exclude.hasNext()) {
                try {
                    builder.addDisallowedApplication(exclude.next())
                } catch (_: PackageManager.NameNotFoundException) {
                }
            }
        }
        CoreLog.i(
            "openTun mtu=${options.getMTU()} autoRoute=${options.autoRoute}"
        )
        val pfd = builder.establish()
            ?: throw Exception("VPN establish failed (permission revoked?)")
        CoreLog.i("tun established")
        tunFd?.close()
        tunFd = pfd
        return pfd.detachFd()
    }

    override fun findConnectionOwner(
        ipProtocol: Int,
        sourceAddress: String,
        sourcePort: Int,
        destinationAddress: String,
        destinationPort: Int
    ): ConnectionOwner {
        throw Exception("process lookup not supported")
    }

    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        interfaceListener = listener
        val cm = getSystemService(ConnectivityManager::class.java)
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = report(cm, network)
            override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties) =
                report(cm, network)
            override fun onCapabilitiesChanged(
                network: Network,
                caps: NetworkCapabilities
            ) = report(cm, network)
            override fun onLost(network: Network) {
                val active = cm.activeNetwork
                if (active != null) report(cm, active)
                else listener.updateDefaultInterface("", -1, false, false)
            }
        }
        networkCallback = callback
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        cm.registerNetworkCallback(request, callback)
        cm.activeNetwork?.let { report(cm, it) }
    }

    private fun report(cm: ConnectivityManager, network: Network) {
        val listener = interfaceListener ?: return
        val lp = cm.getLinkProperties(network) ?: return
        val caps = cm.getNetworkCapabilities(network)
        val name = lp.interfaceName ?: return
        val index = try {
            java.net.NetworkInterface.getByName(name)?.index ?: -1
        } catch (_: Exception) {
            -1
        }
        val expensive = caps?.hasCapability(
            NetworkCapabilities.NET_CAPABILITY_NOT_METERED
        ) != true
        listener.updateDefaultInterface(name, index, expensive, false)
    }

    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        networkCallback?.let {
            try {
                getSystemService(ConnectivityManager::class.java)
                    .unregisterNetworkCallback(it)
            } catch (_: Exception) {
            }
        }
        networkCallback = null
        interfaceListener = null
    }

    override fun getInterfaces(): NetworkInterfaceIterator {
        val result = mutableListOf<NetworkInterface>()
        val cm = getSystemService(ConnectivityManager::class.java)
        val dnsByIface = mutableMapOf<String, List<String>>()
        val gatewayByIface = mutableMapOf<String, List<String>>()
        val typeByIface = mutableMapOf<String, Int>()
        val meteredByIface = mutableMapOf<String, Boolean>()
        for (network in cm.allNetworks) {
            val lp = cm.getLinkProperties(network) ?: continue
            val name = lp.interfaceName ?: continue
            dnsByIface[name] = lp.dnsServers.mapNotNull { it.hostAddress }
            gatewayByIface[name] = lp.routes
                .filter { it.isDefaultRoute }
                .mapNotNull { it.gateway?.hostAddress }
            val caps = cm.getNetworkCapabilities(network)
            typeByIface[name] = when {
                caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true ->
                    Libbox.InterfaceTypeWIFI
                caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true ->
                    Libbox.InterfaceTypeCellular
                caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true ->
                    Libbox.InterfaceTypeEthernet
                else -> Libbox.InterfaceTypeOther
            }
            meteredByIface[name] = caps?.hasCapability(
                NetworkCapabilities.NET_CAPABILITY_NOT_METERED
            ) != true
        }
        val ifaces = java.net.NetworkInterface.getNetworkInterfaces()
        while (ifaces.hasMoreElements()) {
            val iface = ifaces.nextElement()
            if (!iface.isUp || iface.isLoopback) continue
            val addresses = mutableListOf<String>()
            for (addr in iface.interfaceAddresses) {
                val host = addr.address?.hostAddress ?: continue
                if (addr.address is Inet6Address && host.contains('%')) continue
                addresses.add("$host/${addr.networkPrefixLength}")
            }
            if (addresses.isEmpty()) continue
            val ni = NetworkInterface()
            ni.index = iface.index
            ni.setMTU(
                try {
                    iface.mtu
                } catch (_: Exception) {
                    1500
                }
            )
            ni.name = iface.name
            ni.addresses = StringListIterator(addresses)
            ni.type = typeByIface[iface.name] ?: Libbox.InterfaceTypeOther
            ni.setDNSServer(StringListIterator(dnsByIface[iface.name] ?: emptyList()))
            ni.gateway = StringListIterator(gatewayByIface[iface.name] ?: emptyList())
            ni.metered = meteredByIface[iface.name] ?: false
            result.add(ni)
        }
        return object : NetworkInterfaceIterator {
            private var i = 0
            override fun hasNext(): Boolean = i < result.size
            override fun next(): NetworkInterface = result[i++]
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
    override fun checkPlatformShell() {
        throw Exception("shell not supported")
    }
    override fun openShellSession(
        user: PlatformUser,
        command: String,
        environ: StringIterator,
        term: String,
        rows: Int,
        cols: Int
    ): ShellSession {
        throw Exception("shell not supported")
    }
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

    // ------------------------------------------------ CommandServerHandler

    override fun serviceStop() {
        stopCore()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun serviceReload() {}
    override fun getSystemProxyStatus(): SystemProxyStatus {
        val s = SystemProxyStatus()
        s.available = false
        s.enabled = false
        return s
    }
    override fun setSystemProxyEnabled(enabled: Boolean) {}
    override fun triggerNativeCrash() {}
    override fun writeDebugMessage(message: String) {
        CoreLog.d(message)
    }
    override fun connectSSHAgent(): Int {
        throw Exception("ssh agent not supported")
    }
}

class StringListIterator(private val values: List<String>) : StringIterator {
    private var i = 0
    override fun hasNext(): Boolean = i < values.size
    override fun len(): Int = values.size
    override fun next(): String = values[i++]
}
