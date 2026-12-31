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
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.os.ParcelFileDescriptor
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
import java.net.Inet6Address
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock

/**
 * VpnService hosting the sing-box core (libbox). Implements libbox
 * PlatformInterface: TUN fd creation, socket protection, default
 * interface monitoring, interface enumeration. Everything else
 * (protocols, routing, DNS) is the core's job; config JSON comes from
 * Dart (lib/src/config_gen.dart) via MainActivity channel.
 *
 * Concurrency model: every start/stop request takes a new generation
 * number; worker threads check their generation before acting and
 * before reporting state / calling stopSelf. A stop therefore always
 * wins over an earlier start still in flight, and a failed start can
 * never stopSelf() a newer start that superseded it. Core operations
 * themselves are serialized on [coreLock].
 */
class CloudVpnService : VpnService(), PlatformInterface, CommandServerHandler {

    companion object {
        const val ACTION_START = "com.portal02.cloud.START"
        const val ACTION_STOP = "com.portal02.cloud.STOP"
        const val EXTRA_CONFIG = "config"
        private const val CHANNEL_ID = "vpn"
        private const val ALERT_CHANNEL_ID = "alerts"
        private const val NOTIFICATION_ID = 1
        private const val ALERT_NOTIFICATION_ID = 2

        @Volatile private var setupDone = false

        /** Running service instance, for app-triggered interface refresh. */
        @Volatile var instance: CloudVpnService? = null
            private set

        fun ensureSetup(ctx: Context) {
            if (setupDone) return
            synchronized(this) {
                if (setupDone) return
                val base = File(ctx.filesDir, "sing-box").apply { mkdirs() }
                val version = try {
                    ctx.packageManager.getPackageInfo(ctx.packageName, 0)
                        .versionName ?: "unknown"
                } catch (_: Exception) {
                    "unknown"
                }
                val opts = SetupOptions()
                opts.basePath = base.absolutePath
                opts.workingPath = base.absolutePath
                opts.tempPath = ctx.cacheDir.absolutePath
                opts.fixAndroidStack = true
                opts.logMaxLines = 6000L
                opts.appVersion = version
                opts.appMarketingVersion = version
                Libbox.setup(opts)
                setupDone = true
                CoreLog.init(ctx)
                CoreLog.i("libbox setup done, core ${Libbox.version()}, app $version")
            }
        }
    }

    private val coreLock = ReentrantLock()
    private val generation = AtomicLong(0)

    @Volatile private var commandServer: CommandServer? = null
    @Volatile private var tunFd: ParcelFileDescriptor? = null
    @Volatile private var tunEstablished = false
    @Volatile private var foregroundStarted = false
    @Volatile private var userStopRequested = false
    @Volatile private var lastConfigInMemory: String? = null

    // Guards ONLY short monitor-state sections (listener/callback
    // references, last-reported bookkeeping, debounce state). It is
    // NEVER held while calling into the core, registering/unregistering
    // network callbacks, or gathering candidates: 3.0.0+302 held it
    // across listener.updateDefaultInterface() while the core's other
    // thread called getInterfaces(), which also took it — a deadlock
    // ring that wedged core init on vivo PD2230 (initialize interface
    // monitor timeout, then silence). Read paths (getInterfaces /
    // candidateNetworks) never take this lock at all.
    private val interfaceMonitorLock = ReentrantLock()

    // Serializes refresh+report so reports reach the core in order.
    // Acquired with tryLock only: a core thread that lands here
    // (clearDNSCache) must never block waiting for a refresh that is
    // itself waiting on the core. Contention schedules a retry.
    private val interfaceRefreshLock = ReentrantLock()
    private val refreshRetryScheduled = AtomicBoolean(false)
    private val monitorGeneration = AtomicLong(0)
    private val reportSequence = AtomicLong(0)

    @Volatile private var interfaceListener: InterfaceUpdateListener? = null
    @Volatile private var networkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var defaultNetworkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var myTunName: String? = null
    @Volatile private var lastReportedInterface: String? = null
    @Volatile private var lastReportedValidated: Boolean? = null
    @Volatile private var lastUnderlyingNetwork: Network? = null

    // Active-network cache maintained by the NetworkCallback (item 7):
    // allNetworks is deprecated and some ROMs return it incomplete, so
    // selection uses the union of this cache, activeNetwork and
    // allNetworks. Networks reported lost are excluded until they are
    // reported available again (allNetworks can lag behind onLost).
    // Concurrent sets: candidateNetworks()/getInterfaces() read them
    // lock-free from core threads; callbacks write from binder/main.
    private val activeNetworksCache: MutableSet<Network> =
        Collections.newSetFromMap(ConcurrentHashMap())
    private val lostNetworks: MutableSet<Network> =
        Collections.newSetFromMap(ConcurrentHashMap())

    // None-report debounce state (item 1), under interfaceMonitorLock.
    private var noneFirstSeenAtMs = 0L
    private var noneReported = false
    private val mainHandler = Handler(Looper.getMainLooper())
    private var noneRecheckScheduled = false
    @Volatile private var watchdogGeneration = 0L

    // Change-only rejection logging (item 5): network -> last reason.
    private val lastRejectionByNetwork = ConcurrentHashMap<Network, String>()

    private val localDnsTransport: LocalDNSTransport by lazy {
        LocalDnsTransport { selectDefaultInterface()?.network }
    }

    // ------------------------------------------------------------ lifecycle

    override fun onCreate() {
        super.onCreate()
        instance = this
        CoreLog.init(this)
        CoreLog.i("[trace] service onCreate")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        instance = this
        CoreLog.init(this)
        try {
            return onStartCommandInner(intent)
        } catch (e: Exception) {
            // e.g. foreground-service start rejected: surface as error
            // state instead of leaving the UI stuck on 连接中.
            CoreLog.e("onStartCommand failed", e)
            VpnState.setError(this, e.message ?: "服务启动失败")
            postAlertNotification("02 云连接出现问题", "点按打开 02 云查看")
            stopSelf()
            return START_NOT_STICKY
        }
    }

    private fun onStartCommandInner(intent: Intent?): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                CoreLog.i("[trace] ACTION_STOP received")
                requestStopFromApp()
                return START_NOT_STICKY
            }
            else -> {
                // ACTION_START, or a sticky restart with a null intent
                // after the system reclaimed the service: restore from
                // the persisted (encrypted) config in that case.
                val config = intent?.getStringExtra(EXTRA_CONFIG)
                    ?: VpnState.lastConfig(this)
                if (config.isNullOrEmpty()) {
                    CoreLog.e("start without config")
                    VpnState.setError(this, "没有可用的节点配置，请打开 02 云重新连接")
                    postAlertNotification("02 云连接出现问题", "点按打开 02 云重新连接")
                    stopSelf()
                    return START_NOT_STICKY
                }
                val gen = generation.incrementAndGet()
                userStopRequested = false
                CoreLog.i("[trace] ACTION_START received gen=$gen")
                startForegroundWithStatus("02 云正在连接", "正在建立连接…")
                Thread({ startCore(config, gen) }, "core-start").start()
            }
        }
        return START_STICKY
    }

    /**
     * 308: stop entry point callable directly on the running
     * instance (MainActivity), so a background stop never depends
     * on startService() being allowed. Same semantics as
     * ACTION_STOP (notification button / system).
     */
    fun requestStopFromApp() {
        // Stop takes a new generation, invalidating any start
        // still queued or in flight (stop wins).
        val gen = generation.incrementAndGet()
        userStopRequested = true
        // 307: clear restore state FIRST, before the slow core
        // shutdown, so a kill mid-stop cannot revive the tunnel
        // on sticky restart / boot.
        VpnState.clearConfig(this)
        lastConfigInMemory = null
        if (VpnState.state == "stopped" && commandServer == null && tunFd == null) {
            // Already stopped: do not flap through "stopping".
            CoreLog.i("[trace] stop requested but already stopped")
            stopForegroundAndSelf()
            return
        }
        VpnState.set("stopping")
        Thread(
            {
                stopCore(
                    gen, clearConfig = true, stopService = true,
                    reason = "user stop", forceCloseTun = true
                )
            },
            "core-stop"
        ).start()
    }

    override fun onRevoke() {
        // System/user revoked VPN permission: credentials must not
        // linger, and there is nothing to restore on boot.
        userStopRequested = true
        val gen = generation.incrementAndGet()
        VpnState.clearConfig(this)
        Thread(
            { stopCore(gen, clearConfig = true, stopService = true, reason = "vpn revoked", forceCloseTun = true) },
            "core-revoke-stop"
        ).start()
        super.onRevoke()
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        // Distinguish an explicit user stop (config already cleared,
        // nothing to restore) from system reclaim (keep the encrypted
        // config and the was_running restore flag so the START_STICKY
        // restart / boot restore can bring the tunnel back).
        val explicitStop = userStopRequested
        if (coreLock.tryLock()) {
            try {
                doStopLocked(
                    clearConfig = explicitStop,
                    keepRestoreFlag = !explicitStop,
                    reason = if (explicitStop) "destroy after user stop" else "destroy by system"
                )
            } finally {
                coreLock.unlock()
            }
        } else {
            // Never block the main thread waiting for a core operation
            // (ANR risk during rapid toggling); finish on a worker.
            CoreLog.w("onDestroy: core busy, stopping on worker thread")
            Thread(
                {
                    stopCore(
                        gen = null,
                        clearConfig = explicitStop,
                        stopService = false,
                        keepRestoreFlag = !explicitStop,
                        reason = "destroy (deferred)"
                    )
                },
                "core-destroy-stop"
            ).start()
        }
        super.onDestroy()
    }

    // ------------------------------------------------------------ core ops

    private fun startCore(config: String, gen: Long) {
        coreLock.lock()
        try {
            if (gen != generation.get()) {
                CoreLog.i("start superseded before it ran (gen=$gen), skipping")
                return
            }
            CoreLog.i("[trace] core starting (config ${config.length} bytes)")
            VpnState.set("starting")
            updateNotification("02 云正在连接", "正在建立连接…")
            ensureSetup(this)
            startOrReloadWithRebuildLocked(config)
            if (gen != generation.get()) {
                // A stop or newer start arrived while the core was
                // starting; it is queued behind coreLock and will
                // decide the final state. Do not report running.
                CoreLog.i("start superseded while starting (gen=$gen), not reporting running")
                return
            }
            lastConfigInMemory = config
            VpnState.saveConfig(this, config, true)
            VpnState.clearError(this)
            VpnState.set("running")
            updateNotification("02 云已连接", "点按打开 02 云")
            CoreLog.i("[trace] core running")
        } catch (e: Exception) {
            CoreLog.e("start core failed", e)
            cleanupServerLocked()
            if (gen == generation.get()) {
                VpnState.setWasRunning(this, false)
                VpnState.setError(this, e.message ?: "核心启动失败，请重试")
                postAlertNotification("02 云连接出现问题", "点按打开 02 云查看")
                stopForegroundAndSelf()
            } else {
                // Superseded: the newer operation owns the service
                // lifecycle; a stale failure must not kill it.
                CoreLog.w("stale start failure ignored for service lifecycle (gen=$gen)")
            }
        } finally {
            coreLock.unlock()
        }
    }

    /**
     * startOrReloadService on the existing command server; if that
     * fails and the server was reused, rebuild the command server once
     * and retry, so a half-dead core instance cannot wedge every
     * subsequent connect attempt. Caller must hold [coreLock].
     */
    private fun startOrReloadWithRebuildLocked(config: String) {
        val existing = commandServer
        if (existing == null) {
            val server = Libbox.newCommandServer(this, this)
            commandServer = server
            server.start()
            CoreLog.i("command server created")
            server.startOrReloadService(config, OverrideOptions())
            return
        }
        try {
            existing.startOrReloadService(config, OverrideOptions())
        } catch (e: Exception) {
            CoreLog.w("reload on existing command server failed (${e.message}); rebuilding it")
            cleanupServerLocked()
            val server = Libbox.newCommandServer(this, this)
            commandServer = server
            server.start()
            CoreLog.i("command server rebuilt")
            server.startOrReloadService(config, OverrideOptions())
        }
    }

    private fun stopCore(
        gen: Long?,
        clearConfig: Boolean,
        stopService: Boolean,
        keepRestoreFlag: Boolean = false,
        reason: String,
        forceCloseTun: Boolean = false
    ) {
        coreLock.lock()
        try {
            if (gen != null && gen != generation.get()) {
                CoreLog.i("stop superseded before it ran (gen=$gen, $reason), skipping")
                return
            }
            doStopLocked(clearConfig, keepRestoreFlag, reason, forceCloseTun)
            if (stopService && (gen == null || gen == generation.get())) {
                stopForegroundAndSelf()
            }
        } finally {
            coreLock.unlock()
        }
    }

    /** Caller must hold [coreLock]. */
    private fun doStopLocked(
        clearConfig: Boolean,
        keepRestoreFlag: Boolean,
        reason: String,
        forceCloseTun: Boolean = false
    ) {
        CoreLog.i("[trace] core stopping ($reason)")
        cleanupServerLocked(forceCloseTun)
        if (clearConfig) {
            VpnState.clearConfig(this)
            lastConfigInMemory = null
        } else if (!keepRestoreFlag) {
            VpnState.setWasRunning(this, false)
        }
        if (VpnState.state != "error") VpnState.set("stopped")
    }

    /**
     * Close and forget the command server + TUN. Caller holds
     * [coreLock]. 308: the clean core close runs on a worker with
     * a timeout. The dup'd TUN fd alone cannot drop the system
     * VPN while a wedged core still holds the original fd, so
     * when the clean close times out / fails on an explicit stop
     * ([forceCloseTun]) we escalate: close our dup, stopSelf, and
     * as the last resort kill the process — the only way to
     * guarantee the system VPN really goes down. This only fires
     * when the core is wedged; a normal stop never reaches it.
     */
    private fun cleanupServerLocked(forceCloseTun: Boolean = false) {
        val server = commandServer
        var closeOk = true
        if (server != null) {
            val closer = Thread({
                try {
                    server.closeService()
                } catch (e: Exception) {
                    CoreLog.w("closeService: ${e.message}")
                    closeOk = false
                }
                try {
                    server.close()
                } catch (e: Exception) {
                    CoreLog.w("commandServer close: ${e.message}")
                    closeOk = false
                }
            }, "core-close")
            closer.isDaemon = true
            closer.start()
            try {
                closer.join(8_000)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
            if (closer.isAlive) {
                closeOk = false
                CoreLog.w("[trace] core close timed out after 8s")
            }
        }
        // Always forget the server: reusing a closed/half-dead command
        // server for the next reload was a wedged-core path.
        commandServer = null
        val hadTun = tunEstablished || tunFd != null
        try {
            tunFd?.close()
            CoreLog.i("[trace] tun fd closed")
        } catch (e: Exception) {
            CoreLog.w("[trace] tun fd close failed: ${e.message}")
            closeOk = false
        }
        tunFd = null
        tunEstablished = false
        if (!closeOk && forceCloseTun && hadTun) {
            CoreLog.e(
                "[trace] core did not close cleanly; forcing system VPN down"
            )
            postAlertNotification(
                "02 云已断开", "连接核心没正常停下，已强制断开。重新打开 02 云即可再连接。"
            )
            stopForegroundAndSelf()
            // Last resort: the wedged core still holds the
            // original TUN fd; only process death releases it.
            Thread({
                try {
                    Thread.sleep(300)
                } catch (_: InterruptedException) {
                }
                android.os.Process.killProcess(android.os.Process.myPid())
            }, "core-force-kill").start()
        }
        // The core is gone (or going): unregister the network callbacks
        // and drop the listener so network changes while the VPN is off
        // cannot call into a dead core, and a failed start leaves no
        // monitor behind. Done after closeService()/close() above so a
        // closeDefaultInterfaceMonitor callback from the core during
        // shutdown is not blocked on this lock.
        stopInterfaceMonitor("cleanup")
        lastUnderlyingNetwork = null
    }

    private fun stopForegroundAndSelf() {
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
        foregroundStarted = false
        stopSelf()
    }

    // ------------------------------------------------------------ notifications

    private fun startForegroundWithStatus(title: String, text: String) {
        val notification = buildNotification(title, text)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID, notification,
                android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        foregroundStarted = true
    }

    /** Foreground notification text follows the real core state. */
    private fun updateNotification(title: String, text: String) {
        if (!foregroundStarted) return
        try {
            getSystemService(NotificationManager::class.java)
                .notify(NOTIFICATION_ID, buildNotification(title, text))
        } catch (e: Exception) {
            CoreLog.w("update notification failed: ${e.message}")
        }
    }

    private fun buildNotification(title: String, text: String): Notification {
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
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentIntent(openIntent)
            .setOngoing(true)
            .addAction(0, "断开", stopIntent)
            .build()
    }

    /** One-off alert (core exception / start failure), separate from the FGS notification. */
    private fun postAlertNotification(
        title: String,
        text: String,
        id: Int = ALERT_NOTIFICATION_ID,
        subtitle: String? = null
    ) {
        try {
            val nm = getSystemService(NotificationManager::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                nm.createNotificationChannel(
                    NotificationChannel(
                        ALERT_CHANNEL_ID, "连接提醒",
                        NotificationManager.IMPORTANCE_DEFAULT
                    )
                )
            }
            val openIntent = PendingIntent.getActivity(
                this, 2,
                Intent(this, MainActivity::class.java),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val builder = NotificationCompat.Builder(this, ALERT_CHANNEL_ID)
                .setContentTitle(title)
                .setContentText(text)
                .setStyle(NotificationCompat.BigTextStyle().bigText(text))
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentIntent(openIntent)
                .setAutoCancel(true)
                .setOnlyAlertOnce(true)
            if (!subtitle.isNullOrBlank()) builder.setContentInfo(subtitle)
            nm.notify(id, builder.build())
        } catch (e: Exception) {
            CoreLog.w("post alert notification failed: ${e.message}")
        }
    }

    private fun alertIdFor(identifier: String?): Int {
        if (identifier.isNullOrEmpty()) return ALERT_NOTIFICATION_ID
        return 1000 + (identifier.hashCode() and 0x3FFF)
    }

    // ------------------------------------------------ PlatformInterface

    override fun localDNSTransport(): LocalDNSTransport = localDnsTransport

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
        var failures = 0
        val addresses4 = mutableListOf<String>()
        val inet4 = options.inet4Address
        while (inet4.hasNext()) {
            val p = inet4.next()
            try {
                builder.addAddress(p.address(), p.prefix())
                addresses4.add("${p.address()}/${p.prefix()}")
            } catch (e: Exception) {
                failures++
                CoreLog.w("openTun addAddress v4 /${p.prefix()} failed: ${e.message}")
            }
        }
        val addresses6 = mutableListOf<String>()
        val inet6 = options.inet6Address
        while (inet6.hasNext()) {
            val p = inet6.next()
            try {
                builder.addAddress(p.address(), p.prefix())
                addresses6.add("${p.address()}/${p.prefix()}")
            } catch (e: Exception) {
                failures++
                CoreLog.w("openTun addAddress v6 /${p.prefix()} failed: ${e.message}")
            }
        }
        var route4Count = 0
        var route6Count = 0
        var hasDefaultRoute4 = false
        var hasDefaultRoute6 = false
        var excludeRouteCount = 0
        if (options.autoRoute) {
            val r4 = options.inet4RouteAddress
            while (r4.hasNext()) {
                val p = r4.next()
                try {
                    builder.addRoute(p.address(), p.prefix())
                    route4Count++
                    if (p.prefix() == 0) hasDefaultRoute4 = true
                } catch (e: Exception) {
                    failures++
                    CoreLog.w("openTun addRoute v4 /${p.prefix()} failed: ${e.message}")
                }
            }
            if (route4Count == 0) {
                try {
                    builder.addRoute("0.0.0.0", 0)
                    route4Count++
                    hasDefaultRoute4 = true
                } catch (e: Exception) {
                    failures++
                    CoreLog.w("openTun addRoute 0.0.0.0/0 failed: ${e.message}")
                }
            }
            val r6 = options.inet6RouteAddress
            while (r6.hasNext()) {
                val p = r6.next()
                try {
                    builder.addRoute(p.address(), p.prefix())
                    route6Count++
                    if (p.prefix() == 0) hasDefaultRoute6 = true
                } catch (e: Exception) {
                    failures++
                    CoreLog.w("openTun addRoute v6 /${p.prefix()} failed: ${e.message}")
                }
            }
            if (route6Count == 0) {
                try {
                    builder.addRoute("::", 0)
                    route6Count++
                    hasDefaultRoute6 = true
                } catch (e: Exception) {
                    // IPv6 traffic would bypass the tunnel; make it
                    // visible instead of silently leaking.
                    failures++
                    CoreLog.w("openTun addRoute ::/0 failed (IPv6 may bypass VPN): ${e.message}")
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
                        excludeRouteCount++
                    } catch (e: Exception) {
                        failures++
                        CoreLog.w("openTun excludeRoute v4 /${p.prefix()} failed: ${e.message}")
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
                        excludeRouteCount++
                    } catch (e: Exception) {
                        failures++
                        CoreLog.w("openTun excludeRoute v6 /${p.prefix()} failed: ${e.message}")
                    }
                }
            }
        }
        val dnsServers = mutableListOf<String>()
        var dnsAdded = 0
        try {
            val dns = options.getDNSServerAddress()
            while (dns.hasNext()) {
                val server = dns.next()
                dnsServers.add(server)
                try {
                    builder.addDnsServer(server)
                    dnsAdded++
                } catch (e: Exception) {
                    failures++
                    CoreLog.w("openTun addDnsServer failed: ${e.message}")
                }
            }
        } catch (e: Exception) {
            failures++
            CoreLog.w("openTun reading DNS servers failed: ${e.message}")
        }
        // Per-app lists: counts only in logs, never package names.
        val includeRequested = mutableListOf<String>()
        val include = options.includePackage
        while (include.hasNext()) includeRequested.add(include.next())
        var includeAdded = 0
        var excludeAdded = 0
        var excludeRequestedCount = 0
        if (includeRequested.isNotEmpty()) {
            // Include mode: only listed apps enter the tunnel. Our own
            // package is always filtered out (mixing allowed+disallowed
            // lists is not permitted by Builder, and routing ourselves
            // through the tunnel would loop portal/core traffic).
            val seen = mutableSetOf<String>()
            for (pkg in includeRequested) {
                if (pkg.isBlank() || pkg == packageName || !seen.add(pkg)) continue
                try {
                    builder.addAllowedApplication(pkg)
                    includeAdded++
                } catch (e: PackageManager.NameNotFoundException) {
                    failures++
                    CoreLog.w("openTun include app not found, skipped")
                } catch (e: Exception) {
                    failures++
                    CoreLog.w("openTun addAllowedApplication failed: ${e.message}")
                }
            }
            if (includeAdded == 0) {
                // Android semantics: an allowed-list that ends up empty
                // means NO app uses the VPN. Fail loudly through the
                // normal start-error path instead of reporting a
                // running tunnel that carries nothing.
                CoreLog.e(
                    "openTun per-app include list unusable: " +
                        "requested=${includeRequested.size} added=0"
                )
                throw Exception("分应用连接名单里的应用都不可用，请检查名单后重试")
            }
        } else {
            // Never route our own traffic (portal API, core dials are
            // protected, but keep the app itself out of the tunnel).
            try {
                builder.addDisallowedApplication(packageName)
                excludeAdded++
            } catch (e: PackageManager.NameNotFoundException) {
                failures++
                CoreLog.w("openTun exclude own package failed")
            }
            val exclude = options.excludePackage
            while (exclude.hasNext()) {
                val pkg = exclude.next()
                excludeRequestedCount++
                if (pkg.isBlank() || pkg == packageName) continue
                try {
                    builder.addDisallowedApplication(pkg)
                    excludeAdded++
                } catch (e: PackageManager.NameNotFoundException) {
                    failures++
                    CoreLog.w("openTun exclude app not found, skipped")
                } catch (e: Exception) {
                    failures++
                    CoreLog.w("openTun addDisallowedApplication failed: ${e.message}")
                }
            }
        }
        CoreLog.i(
            "openTun mtu=${options.getMTU()} autoRoute=${options.autoRoute} " +
                "addr4=$addresses4 addr6=$addresses6 " +
                "route4=$route4Count(default=$hasDefaultRoute4) " +
                "route6=$route6Count(default=$hasDefaultRoute6) " +
                "excludeRoute=$excludeRouteCount " +
                "dns=$dnsAdded/${dnsServers.size}$dnsServers " +
                "includeApps=$includeAdded/${includeRequested.size} " +
                "excludeApps=$excludeAdded/${excludeRequestedCount + 1} " +
                "failures=$failures"
        )
        val pfd = builder.establish()
            ?: throw Exception("VPN 建立失败，请重新允许 VPN 连接后重试")
        CoreLog.i("[trace] tun established")
        try {
            tunFd?.close()
        } catch (_: Exception) {
        }
        // 307: keep a dup() we can really close on stop. detachFd()
        // below hands the original fd to the core; closing the
        // detached ParcelFileDescriptor afterwards was a no-op, so
        // the system VPN stayed up after disconnect.
        tunFd = try {
            pfd.dup()
        } catch (e: Exception) {
            CoreLog.w("[trace] tun fd dup failed: ${e.message}")
            pfd
        }
        tunEstablished = true
        // Tell the system which physical network carries this VPN so
        // connectivity checks / underlying-network consumers do not
        // mistake the tunnel for its own underlying network.
        lastUnderlyingNetwork = null
        // Force re-report after establish — the reconnect window is
        // exactly when a transient empty sample used to stick. A
        // delayed re-check covers networks that finish validating a
        // moment later. No lock held: refresh tryLocks internally.
        refreshDefaultInterface("tun established", force = true)
        mainHandler.postDelayed(
            { refreshDefaultInterface("tun established recheck") },
            1_500
        )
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

    // ------------------------------------------ default interface monitor
    //
    // The core binds outbound sockets to the interface reported here
    // (auto_detect_interface). Reporting the VPN's own tun interface
    // black-holes every dial, so candidates must be INTERNET + NOT_VPN
    // + non-tun. A VALIDATED network is preferred, but validation
    // depends on the system's connectivity probe: when the probe is
    // blocked, strict private DNS fails, or a Wi-Fi<->cellular switch
    // has not finished validating, a perfectly usable physical network
    // is merely unvalidated. Reporting "no interface" then black-holes
    // everything (connected but 0B / nodes unreachable), so fall back
    // to the best unvalidated candidate (excluding captive portals,
    // which cannot carry traffic yet) and only report none when no
    // candidate exists at all. Within a tier the system default
    // network wins instead of whichever callback fired last.
    //
    // Locking rules (304 deadlock fix): interfaceMonitorLock guards
    // short state sections only and is never held across a core call,
    // a callback registration, or candidate gathering.
    // interfaceRefreshLock serializes refresh+report (tryLock only).
    // getInterfaces()/candidateNetworks() take no lock, so the core
    // can always enumerate interfaces while a report is in flight.

    private class NetCandidate(
        val network: Network,
        val info: InterfaceSelection.Candidate
    ) {
        val name get() = info.name
        val index get() = info.index
        val expensive get() = info.expensive
        val validated get() = info.validated
    }

    private fun isTunName(name: String): Boolean =
        name == myTunName || name.startsWith("tun") || name.startsWith("ppp")

    /**
     * Interface index: Os.if_nametoindex first (item 5) — on some
     * domestic ROMs java.net enumeration misses wlan0 entirely
     * (Android 11+), which used to drop the only Wi-Fi candidate.
     * java.net getByName is the fallback; -1 when both fail.
     */
    private fun interfaceIndex(name: String): Int {
        // Os.if_nametoindex is API 26+; on Android 7 (minSdk 24) the
        // call itself throws NoSuchMethodError, so gate on SDK level
        // and catch Throwable as belt-and-braces — either way the
        // java.net fallback below must get its chance.
        if (InterfaceSelection.useIfNametoindex(Build.VERSION.SDK_INT)) {
            try {
                val idx = Os.if_nametoindex(name)
                if (idx > 0) return idx
            } catch (_: ErrnoException) {
            } catch (_: Throwable) {
            }
        }
        return try {
            java.net.NetworkInterface.getByName(name)?.index ?: -1
        } catch (_: Throwable) {
            -1
        }
    }

    /** Log a rejection reason only when it changes for that network. */
    private fun logRejection(network: Network, name: String?, reason: String?) {
        if (lastRejectionByNetwork[network] == (reason ?: "")) return
        lastRejectionByNetwork[network] = reason ?: ""
        if (reason != null) {
            CoreLog.w(
                "interface candidate rejected: ${name ?: "?"} reason=$reason"
            )
        }
    }

    private fun candidateFor(
        cm: ConnectivityManager,
        network: Network,
        active: Network?
    ): NetCandidate? {
        val caps = cm.getNetworkCapabilities(network)
        val lp = if (caps == null) null else cm.getLinkProperties(network)
        val name = lp?.interfaceName
        val index = if (name.isNullOrEmpty()) -1 else resolvedInterfaceIndex(name)
        val reason = InterfaceSelection.rejectionReason(
            hasCapabilities = caps != null,
            hasInternet = caps?.hasCapability(
                NetworkCapabilities.NET_CAPABILITY_INTERNET
            ) == true,
            notVpn = caps?.hasCapability(
                NetworkCapabilities.NET_CAPABILITY_NOT_VPN
            ) == true,
            transportVpn = caps?.hasTransport(
                NetworkCapabilities.TRANSPORT_VPN
            ) == true,
            hasLinkProperties = lp != null,
            interfaceName = name,
            isTunName = name != null && isTunName(name),
            index = index
        )
        logRejection(network, name, reason)
        if (reason != null || caps == null || name == null) return null
        val expensive = !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        var score = when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> 300
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> 200
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> 100
            else -> 50
        }
        if (!expensive) score += 50
        score += minOf(caps.linkDownstreamBandwidthKbps / 1000, 50)
        return NetCandidate(
            network = network,
            info = InterfaceSelection.Candidate(
                name = name,
                index = index,
                expensive = expensive,
                validated = caps.hasCapability(
                    NetworkCapabilities.NET_CAPABILITY_VALIDATED
                ),
                captivePortal = caps.hasCapability(
                    NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL
                ),
                score = score,
                // Prefer the system default network when it is one of
                // the (non-VPN) candidates. With our package excluded
                // from the tunnel, activeNetwork is the underlying
                // default; when the VPN itself is the default it is
                // filtered out by the NOT_VPN check above.
                isActive = network == active
            )
        )
    }

    /**
     * Networks to consider: union of the callback-maintained active
     * cache, the system default and allNetworks (deprecated,
     * incomplete on some ROMs), minus networks reported lost and not
     * yet seen again. LOCK-FREE by design (304): the core calls this
     * via getInterfaces() during its own initialization; blocking
     * here on any monitor lock can deadlock against a refresh that
     * is reporting into the core. The cache sets are concurrent.
     */
    private fun candidateNetworks(cm: ConnectivityManager): Set<Network> {
        @Suppress("DEPRECATION")
        val all = cm.allNetworks.toList()
        // 305: lost only evicts the callback cache (onLost removes
        // the network from activeNetworksCache). Do not subtract
        // lostNetworks here: a still-usable wlan0 can stay marked
        // lost when onAvailable/onCapabilitiesChanged never arrives.
        return InterfaceSelection.unionCandidates(
            activeNetworksCache,
            cm.activeNetwork,
            all
        )
    }


    /** Positive index, with java.net and a stable name hash as fallbacks. */
    private fun resolvedInterfaceIndex(name: String): Int {
        val primary = interfaceIndex(name)
        val enumerated = if (primary > 0) primary else try {
            java.net.NetworkInterface.getByName(name)?.index ?: -1
        } catch (_: Throwable) {
            -1
        }
        return InterfaceSelection.resolveInterfaceIndex(primary, enumerated, name)
    }

    private fun linkAddressesOf(lp: LinkProperties?, name: String): List<String> {
        val fromLp = lp?.linkAddresses?.mapNotNull { la ->
            val host = la.address?.hostAddress ?: return@mapNotNull null
            if (la.address is Inet6Address && host.contains('%')) null
            else "$host/${la.prefixLength}"
        } ?: emptyList()
        if (fromLp.isNotEmpty()) return fromLp
        return try {
            val iface = java.net.NetworkInterface.getByName(name) ?: return emptyList()
            val addresses = mutableListOf<String>()
            for (addr in iface.interfaceAddresses) {
                val host = addr.address?.hostAddress ?: continue
                if (addr.address is Inet6Address && host.contains('%')) continue
                addresses.add("$host/${addr.networkPrefixLength}")
            }
            addresses
        } catch (_: Throwable) {
            emptyList()
        }
    }

    /**
     * 305 last resort: Wi-Fi / cellular / ethernet, not tun, has an
     * address. Bypasses lost exclusion (candidateNetworks no longer
     * subtracts lost) and captive exclusion.
     */
    private fun fallbackPhysicalCandidate(): NetCandidate? {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return null
        val active = cm.activeNetwork
        val built = mutableListOf<Pair<InterfaceSelection.FallbackHint, NetCandidate>>()
        for (network in candidateNetworks(cm)) {
            val caps = cm.getNetworkCapabilities(network)
            val lp = cm.getLinkProperties(network)
            val name = lp?.interfaceName ?: continue
            val tun = isTunName(name)
            val vpn = InterfaceSelection.isVpnInterface(
                capabilitiesPresent = caps != null,
                transportVpn = caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true,
                notVpn = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) == true,
                tunName = tun
            )
            val wifi = caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true ||
                (caps == null && (name.startsWith("wlan") || name.startsWith("wifi")))
            val cellular = caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true ||
                (caps == null && (name.startsWith("rmnet") || name.startsWith("ccmni")))
            val ethernet = caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true ||
                (caps == null && name.startsWith("eth"))
            val addresses = linkAddressesOf(lp, name)
            val index = resolvedInterfaceIndex(name)
            val expensive = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) != true
            var score = when {
                ethernet -> 300
                wifi -> 200
                cellular -> 100
                else -> 0
            }
            val hint = InterfaceSelection.FallbackHint(
                name = name,
                index = index,
                wifi = wifi,
                cellular = cellular,
                ethernet = ethernet,
                tun = tun,
                vpn = vpn,
                hasAddress = addresses.isNotEmpty(),
                score = score,
                isActive = network == active
            )
            val candidate = NetCandidate(
                network = network,
                info = InterfaceSelection.Candidate(
                    name = name,
                    index = index,
                    expensive = expensive,
                    validated = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true,
                    captivePortal = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL) == true,
                    score = score,
                    isActive = network == active
                )
            )
            built.add(hint to candidate)
        }
        val picked = InterfaceSelection.selectFallback(built.map { it.first }) ?: return null
        val chosen = built.firstOrNull { it.first === picked }?.second
        if (chosen != null) {
            CoreLog.i(
                "fallback physical candidate ${chosen.name} index=${chosen.index}"
            )
        }
        return chosen
    }

    private fun logWatchdogCandidateSummary() {
        val candidates = gatherCandidates()
        val selected = selectDefaultInterface()
        val text = if (candidates.isEmpty()) "none" else candidates.joinToString(", ") {
            "${it.name}#${it.index}"
        }
        CoreLog.i(
            "watchdog candidates: $text; selected=${selected?.name ?: "none"}"
        )
    }

    private fun gatherCandidates(): List<NetCandidate> {
        val cm = getSystemService(ConnectivityManager::class.java)
            ?: return emptyList()
        val active = cm.activeNetwork
        return candidateNetworks(cm).mapNotNull { candidateFor(cm, it, active) }
    }

    /**
     * Best interface to report to the core (see
     * [InterfaceSelection.selectDefault]): VALIDATED first, then the
     * best unvalidated non-captive-portal candidate, otherwise null.
     * The same selection drives setUnderlyingNetworks and the local
     * DNS transport (item 4) so all three agree on one network.
     */
    private fun selectDefaultInterface(): NetCandidate? {
        val candidates = gatherCandidates()
        val picked = InterfaceSelection.selectDefault(candidates.map { it.info })
        if (picked != null) {
            return candidates.firstOrNull { it.info === picked }
        }
        return fallbackPhysicalCandidate()
    }

    /** Caller must hold [interfaceMonitorLock]. */
    private fun updateUnderlyingNetworks() {
        if (!tunEstablished) return
        val best = selectDefaultInterface()
        if (best?.network == lastUnderlyingNetwork) return
        try {
            setUnderlyingNetworks(
                if (best == null) null else arrayOf(best.network)
            )
            lastUnderlyingNetwork = best?.network
            CoreLog.i(
                "underlying network set to ${best?.name ?: "system default"} " +
                    "(validated=${best?.validated})"
            )
        } catch (e: Exception) {
            CoreLog.w("setUnderlyingNetworks failed: ${e.message}")
        }
    }

    /**
     * Report to the core listener; never let a dead listener crash us.
     * Called with NO monitor lock held (304): the core may call back
     * into getInterfaces()/clearDNSCache() from another thread while
     * this is in flight, and those paths must never wait on us.
     */
    private fun notifyDefaultInterface(
        listener: InterfaceUpdateListener,
        name: String,
        index: Int,
        expensive: Boolean
    ): Boolean {
        val seq = reportSequence.incrementAndGet()
        return try {
            listener.updateDefaultInterface(name, index, expensive, false)
            CoreLog.i("[trace] default interface report #$seq sent: ${name.ifEmpty { "none" }}")
            true
        } catch (e: Throwable) {
            CoreLog.w("updateDefaultInterface($name) failed: ${e.message}")
            false
        }
    }

    /** App-triggered force refresh (health check all-failed). */
    fun refreshDefaultInterfaceFromApp() {
        CoreLog.i("interface refresh requested by app health check")
        refreshDefaultInterface("app health check", force = true)
    }

    /**
     * Refresh + report, serialized on [interfaceRefreshLock] via
     * tryLock only. If another refresh is in flight (possibly blocked
     * inside the core), schedule a retry instead of blocking this
     * thread — core threads land here via clearDNSCache() and must
     * never wait on a report that is waiting on the core (304).
     */
    private fun refreshDefaultInterface(reason: String, force: Boolean = false) {
        if (!interfaceRefreshLock.tryLock()) {
            if (refreshRetryScheduled.compareAndSet(false, true)) {
                mainHandler.postDelayed({
                    refreshRetryScheduled.set(false)
                    refreshDefaultInterface("$reason (retry)", force)
                }, 500)
            }
            return
        }
        try {
            refreshDefaultInterfaceInner(reason, force)
        } catch (e: Throwable) {
            CoreLog.w("interface refresh failed ($reason): $e")
        } finally {
            interfaceRefreshLock.unlock()
        }
    }

    private fun scheduleNoneRecheck() {
        val shouldSchedule = interfaceMonitorLock.let {
            it.lock()
            try {
                if (noneRecheckScheduled) false
                else {
                    noneRecheckScheduled = true
                    true
                }
            } finally {
                it.unlock()
            }
        }
        if (!shouldSchedule) return
        mainHandler.postDelayed({
            interfaceMonitorLock.lock()
            try {
                noneRecheckScheduled = false
            } finally {
                interfaceMonitorLock.unlock()
            }
            refreshDefaultInterface("none debounce recheck")
        }, InterfaceSelection.NONE_DEBOUNCE_MS + 100)
    }

    /**
     * Caller holds [interfaceRefreshLock] (serializes reports).
     * [interfaceMonitorLock] is taken only for short state reads/
     * writes, never across candidate gathering or the core call.
     */
    private fun refreshDefaultInterfaceInner(reason: String, force: Boolean) {
        updateUnderlyingNetworks()
        val listener = interfaceListener ?: return
        val best = selectDefaultInterface()
        if (best == null) {
            // An empty sample during a reconnect is usually transient.
            // Keep the previous report, re-check after the debounce
            // window, only report none when the empty set persists.
            val now = SystemClock.elapsedRealtime()
            val decision: InterfaceSelection.NoneDecision
            val previous: String?
            interfaceMonitorLock.lock()
            try {
                if (noneFirstSeenAtMs == 0L) noneFirstSeenAtMs = now
                decision = InterfaceSelection.decideNone(
                    firstEmptyAtMs = noneFirstSeenAtMs,
                    nowMs = now,
                    noneAlreadyReported = noneReported
                )
                previous = lastReportedInterface
            } finally {
                interfaceMonitorLock.unlock()
            }
            when (decision) {
                InterfaceSelection.NoneDecision.DEBOUNCE -> {
                    CoreLog.w(
                        "no usable underlying network ($reason); keeping " +
                            "previous report ${previous ?: "none"} " +
                            "and re-checking in ${InterfaceSelection.NONE_DEBOUNCE_MS}ms"
                    )
                    scheduleNoneRecheck()
                }
                InterfaceSelection.NoneDecision.REPORT_NONE -> {
                    if (notifyDefaultInterface(listener, "", -1, false)) {
                        interfaceMonitorLock.lock()
                        try {
                            noneReported = true
                            lastReportedInterface = null
                            lastReportedValidated = null
                        } finally {
                            interfaceMonitorLock.unlock()
                        }
                        CoreLog.w(
                            "no usable underlying network persisted ($reason); " +
                                "reported none to core"
                        )
                    } else {
                        scheduleNoneRecheck()
                    }
                }
                InterfaceSelection.NoneDecision.ALREADY_REPORTED -> Unit
            }
            return
        }
        val key = "${best.name}|${best.index}|${best.expensive}"
        val shouldNotify: Boolean
        val validatedChanged: Boolean
        interfaceMonitorLock.lock()
        try {
            noneFirstSeenAtMs = 0L
            noneReported = false
            shouldNotify = force || key != lastReportedInterface
            validatedChanged = !shouldNotify &&
                best.validated != lastReportedValidated
            if (validatedChanged) lastReportedValidated = best.validated
        } finally {
            interfaceMonitorLock.unlock()
        }
        if (shouldNotify) {
            // Stale listener (monitor replaced while gathering): the
            // new monitor force-reports on start, so skip quietly.
            if (interfaceListener !== listener) return
            if (notifyDefaultInterface(listener, best.name, best.index, best.expensive)) {
                interfaceMonitorLock.lock()
                try {
                    if (interfaceListener === listener) {
                        lastReportedInterface = key
                        lastReportedValidated = best.validated
                    }
                } finally {
                    interfaceMonitorLock.unlock()
                }
                CoreLog.i(
                    "default interface ${best.name} index=${best.index} " +
                        "expensive=${best.expensive} validated=${best.validated}" +
                        (if (best.validated) "" else " (fallback: no validated network)") +
                        " ($reason)"
                )
            }
            // On listener failure keep lastReportedInterface unchanged
            // so the next refresh retries instead of assuming success.
        } else if (validatedChanged) {
            CoreLog.i(
                "default interface ${best.name} validated=${best.validated}" +
                    (if (best.validated) "" else " (fallback: no validated network)") +
                    ", already reported ($reason)"
            )
        }
    }

    /**
     * Watchdog: while the monitor runs, re-evaluate the selection
     * every [InterfaceSelection.WATCHDOG_MS] even without network
     * callbacks, so a transient empty/wrong report heals by itself.
     * Generation-checked; takes no lock (refresh tryLocks itself).
     */
    private fun scheduleWatchdog(
        gen: Long,
        delayMs: Long = InterfaceSelection.WATCHDOG_MS
    ) {
        mainHandler.postDelayed({
            if (gen != watchdogGeneration || interfaceListener == null) {
                return@postDelayed
            }
            try {
                refreshDefaultInterface("watchdog")
                logWatchdogCandidateSummary()
            } catch (e: Throwable) {
                CoreLog.w("watchdog refresh failed: $e")
            } finally {
                if (gen == watchdogGeneration && interfaceListener != null) {
                    scheduleWatchdog(gen)
                }
            }
        }, delayMs)
    }

    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        CoreLog.i("[trace] interface monitor start: begin")
        val gen = monitorGeneration.incrementAndGet()
        val oldCallbacks: Pair<ConnectivityManager.NetworkCallback?,
            ConnectivityManager.NetworkCallback?>
        interfaceMonitorLock.lock()
        try {
            interfaceListener = listener
            lastReportedInterface = null
            lastReportedValidated = null
            noneFirstSeenAtMs = 0L
            noneReported = false
            watchdogGeneration++
            oldCallbacks = networkCallback to defaultNetworkCallback
            networkCallback = null
            defaultNetworkCallback = null
        } finally {
            interfaceMonitorLock.unlock()
        }
        // 305 supplement: drop stale lost marks when the monitor starts.
        // This does not replace removing the removeAll exclusion.
        lostNetworks.clear()
        val cm = getSystemService(ConnectivityManager::class.java)
        // Unregister/register OUTSIDE any lock (304): system callback
        // delivery must never queue behind monitor state.
        unregisterCallbacks(cm, oldCallbacks.first, oldCallbacks.second)
        if (cm != null) {
            @Suppress("DEPRECATION")
            activeNetworksCache.addAll(cm.allNetworks)
            cm.activeNetwork?.let { activeNetworksCache.add(it) }
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    activeNetworksCache.add(network)
                    lostNetworks.remove(network)
                    refreshDefaultInterface("network available")
                }

                override fun onLinkPropertiesChanged(
                    network: Network,
                    lp: LinkProperties
                ) = refreshDefaultInterface("link properties changed")

                override fun onCapabilitiesChanged(
                    network: Network,
                    caps: NetworkCapabilities
                ) {
                    activeNetworksCache.add(network)
                    lostNetworks.remove(network)
                    refreshDefaultInterface("capabilities changed")
                }

                override fun onLost(network: Network) {
                    activeNetworksCache.remove(network)
                    lostNetworks.add(network)
                    lastRejectionByNetwork.remove(network)
                    refreshDefaultInterface("network lost")
                }
            }
            val request = NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build()
            var registered: ConnectivityManager.NetworkCallback? = null
            try {
                cm.registerNetworkCallback(request, callback)
                registered = callback
            } catch (e: Exception) {
                CoreLog.w("registerNetworkCallback failed: ${e.message}")
            }
            var registeredDefault: ConnectivityManager.NetworkCallback? = null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val defaultCallback =
                    object : ConnectivityManager.NetworkCallback() {
                        override fun onAvailable(network: Network) =
                            refreshDefaultInterface("default network changed")

                        override fun onLost(network: Network) =
                            refreshDefaultInterface("default network lost")

                        override fun onCapabilitiesChanged(
                            network: Network,
                            caps: NetworkCapabilities
                        ) = refreshDefaultInterface(
                            "default capabilities changed"
                        )
                    }
                try {
                    cm.registerDefaultNetworkCallback(defaultCallback)
                    registeredDefault = defaultCallback
                } catch (e: Exception) {
                    CoreLog.w(
                        "registerDefaultNetworkCallback failed: ${e.message}"
                    )
                }
            }
            val stillCurrent = interfaceMonitorLock.let {
                it.lock()
                try {
                    if (gen == monitorGeneration.get() &&
                        interfaceListener === listener
                    ) {
                        networkCallback = registered
                        defaultNetworkCallback = registeredDefault
                        true
                    } else {
                        false
                    }
                } finally {
                    it.unlock()
                }
            }
            if (!stillCurrent) {
                unregisterCallbacks(cm, registered, registeredDefault)
                CoreLog.w("interface monitor start superseded; callbacks dropped")
                return
            }
            CoreLog.i("[trace] interface monitor start: callbacks registered")
        } else {
            CoreLog.w("no ConnectivityManager; interface monitor not registered")
        }
        // Always report the current interface once, even if callback
        // registration failed above. No lock held across the core call.
        refreshDefaultInterface("monitor start", force = true)
        CoreLog.i("[trace] interface monitor start: first report done")
        val watchdogGen: Long
        interfaceMonitorLock.lock()
        try {
            watchdogGen = ++watchdogGeneration
        } finally {
            interfaceMonitorLock.unlock()
        }
        scheduleWatchdog(watchdogGen)
    }

    private fun unregisterCallbacks(
        cm: ConnectivityManager?,
        callback: ConnectivityManager.NetworkCallback?,
        defaultCallback: ConnectivityManager.NetworkCallback?
    ) {
        callback?.let {
            try {
                cm?.unregisterNetworkCallback(it)
            } catch (_: Exception) {
            }
        }
        defaultCallback?.let {
            try {
                cm?.unregisterNetworkCallback(it)
            } catch (_: Exception) {
            }
        }
    }

    /** Unregister callbacks and forget the listener. Lock-free core path. */
    private fun stopInterfaceMonitor(reason: String) {
        monitorGeneration.incrementAndGet()
        val callbacks: Pair<ConnectivityManager.NetworkCallback?,
            ConnectivityManager.NetworkCallback?>
        val hadMonitor: Boolean
        interfaceMonitorLock.lock()
        try {
            hadMonitor = interfaceListener != null || networkCallback != null ||
                defaultNetworkCallback != null
            callbacks = networkCallback to defaultNetworkCallback
            networkCallback = null
            defaultNetworkCallback = null
            interfaceListener = null
            lastReportedInterface = null
            lastReportedValidated = null
            noneFirstSeenAtMs = 0L
            noneReported = false
            watchdogGeneration++
        } finally {
            interfaceMonitorLock.unlock()
        }
        unregisterCallbacks(
            getSystemService(ConnectivityManager::class.java),
            callbacks.first,
            callbacks.second
        )
        activeNetworksCache.clear()
        lostNetworks.clear()
        lastRejectionByNetwork.clear()
        if (hadMonitor) {
            CoreLog.i("default interface monitor stopped ($reason)")
        }
    }

    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        val isCurrent = interfaceMonitorLock.let {
            it.lock()
            try {
                interfaceListener === listener
            } finally {
                it.unlock()
            }
        }
        if (!isCurrent) {
            // A newer monitor has already replaced this one (or it
            // was already cleaned up): a stale close must not
            // unregister the current monitor's callbacks.
            CoreLog.w("ignoring stale closeDefaultInterfaceMonitor")
            return
        }
        stopInterfaceMonitor("core close")
    }

    override fun getInterfaces(): NetworkInterfaceIterator {
        CoreLog.i("getInterfaces: enter (lock-free)")
        // Item 6: ConnectivityManager LinkProperties is the primary
        // source. java.net enumeration on Android 11+ (especially
        // domestic ROMs) can miss wlan0, and then the core cannot
        // find the very interface we reported as default
        // ("no available network interface"). Enumeration is only a
        // fallback for interfaces CM does not know, and a source of
        // MTU values.
        val result = mutableListOf<NetworkInterface>()
        val seenNames = mutableSetOf<String>()
        val vpnIfaceNames = mutableSetOf<String>()

        // Enumeration snapshot for MTU / fallback addresses.
        val enumByName = mutableMapOf<String, java.net.NetworkInterface>()
        try {
            val ifaces = java.net.NetworkInterface.getNetworkInterfaces()
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                enumByName[iface.name] = iface
            }
        } catch (e: Exception) {
            CoreLog.w("getInterfaces enumeration failed: ${e.message}")
        }
        fun enumAddresses(iface: java.net.NetworkInterface): List<String> {
            val addresses = mutableListOf<String>()
            for (addr in iface.interfaceAddresses) {
                val host = addr.address?.hostAddress ?: continue
                if (addr.address is Inet6Address && host.contains('%')) continue
                addresses.add("$host/${addr.networkPrefixLength}")
            }
            return addresses
        }
        fun mtuOf(name: String): Int = try {
            enumByName[name]?.mtu ?: 1500
        } catch (_: Exception) {
            1500
        }

        val cm = getSystemService(ConnectivityManager::class.java)
        if (cm != null) {
            for (network in candidateNetworks(cm)) {
                val lp = cm.getLinkProperties(network) ?: continue
                val name = lp.interfaceName ?: continue
                val caps = cm.getNetworkCapabilities(network)
                val isVpn = InterfaceSelection.isVpnInterface(
                    capabilitiesPresent = caps != null,
                    transportVpn = caps?.hasTransport(
                        NetworkCapabilities.TRANSPORT_VPN
                    ) == true,
                    notVpn = caps?.hasCapability(
                        NetworkCapabilities.NET_CAPABILITY_NOT_VPN
                    ) == true,
                    tunName = isTunName(name)
                )
                if (isVpn) {
                    // Never offer the tunnel itself as outbound.
                    // Missing capabilities are not treated as VPN (305).
                    vpnIfaceNames.add(name)
                    continue
                }
                if (name in seenNames) continue
                var addresses = lp.linkAddresses.mapNotNull { la ->
                    val host = la.address?.hostAddress ?: return@mapNotNull null
                    if (la.address is Inet6Address && host.contains('%')) {
                        null
                    } else {
                        "$host/${la.prefixLength}"
                    }
                }
                if (addresses.isEmpty()) {
                    addresses = enumByName[name]?.let { enumAddresses(it) }
                        ?: emptyList()
                }
                if (addresses.isEmpty()) continue
                if (InterfaceSelection.reservesSeenName(true)) {
                    seenNames.add(name)
                }
                val ni = NetworkInterface()
                ni.index = resolvedInterfaceIndex(name)
                ni.flags = OsConstants.IFF_UP or OsConstants.IFF_RUNNING
                ni.setMTU(mtuOf(name))
                ni.name = name
                ni.addresses = StringListIterator(addresses)
                ni.type = when {
                    caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true ->
                        Libbox.InterfaceTypeWIFI
                    caps?.hasTransport(
                        NetworkCapabilities.TRANSPORT_CELLULAR
                    ) == true -> Libbox.InterfaceTypeCellular
                    caps?.hasTransport(
                        NetworkCapabilities.TRANSPORT_ETHERNET
                    ) == true -> Libbox.InterfaceTypeEthernet
                    else -> Libbox.InterfaceTypeOther
                }
                ni.setDNSServer(
                    StringListIterator(
                        lp.dnsServers.mapNotNull { it.hostAddress }
                    )
                )
                ni.gateway = StringListIterator(
                    lp.routes.filter { it.isDefaultRoute }
                        .mapNotNull { it.gateway?.hostAddress }
                )
                ni.metered = caps?.hasCapability(
                    NetworkCapabilities.NET_CAPABILITY_NOT_METERED
                ) != true
                result.add(ni)
            }
        }
        // Fallback: interfaces enumeration sees but CM did not list.
        for ((name, iface) in enumByName) {
            if (name in seenNames || name in vpnIfaceNames || isTunName(name)) {
                continue
            }
            try {
                if (!iface.isUp || iface.isLoopback) continue
            } catch (_: Exception) {
                continue
            }
            val addresses = enumAddresses(iface)
            if (addresses.isEmpty()) continue
            val ni = NetworkInterface()
            ni.index = InterfaceSelection.resolveInterfaceIndex(
                iface.index,
                iface.index,
                name
            )
            ni.flags = OsConstants.IFF_UP or OsConstants.IFF_RUNNING
            ni.setMTU(mtuOf(name))
            ni.name = name
            ni.addresses = StringListIterator(addresses)
            ni.type = Libbox.InterfaceTypeOther
            ni.setDNSServer(StringListIterator(emptyList()))
            ni.gateway = StringListIterator(emptyList())
            ni.metered = false
            result.add(ni)
            seenNames.add(name)
        }
        CoreLog.i(
            "getInterfaces: ${result.map { "${it.name}#${it.index}" }}"
        )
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

    override fun clearDNSCache() {
        // Our local transport holds no cache of its own (Android's
        // resolver cache is system-managed), so the useful refresh is
        // to re-evaluate the underlying network and re-report the
        // default interface, forcing the core to drop stale bindings.
        CoreLog.i("clearDNSCache: refreshing underlying network / default interface")
        lastUnderlyingNetwork = null
        refreshDefaultInterface("clearDNSCache", force = true)
    }

    override fun sendNotification(notification: LibboxNotification) {
        // Core exceptions must reach the user instead of being dropped.
        val title = notification.title?.takeIf { it.isNotBlank() } ?: "02 云提醒"
        val body = notification.body ?: ""
        CoreLog.w(
            "core notification: title=${title.take(200)} bodyChars=${body.length}"
        )
        postAlertNotification(
            title = title,
            text = body.ifBlank { "点按打开 02 云查看" },
            id = alertIdFor(notification.identifier),
            subtitle = notification.subtitle
        )
    }

    override fun cancelNotification(identifier: String, typeID: Int) {
        try {
            getSystemService(NotificationManager::class.java)
                .cancel(alertIdFor(identifier))
            CoreLog.i("core notification cancelled")
        } catch (e: Exception) {
            CoreLog.w("cancel notification failed: ${e.message}")
        }
    }

    override fun startNeighborMonitor(listener: NeighborUpdateListener) {}
    override fun closeNeighborMonitor(listener: NeighborUpdateListener) {}

    override fun registerMyInterface(name: String) {
        myTunName = name
        CoreLog.i("tun interface registered: $name")
    }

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
        userStopRequested = true
        val gen = generation.incrementAndGet()
        VpnState.set("stopping")
        Thread(
            { stopCore(gen, clearConfig = true, stopService = true, reason = "core serviceStop", forceCloseTun = true) },
            "core-service-stop"
        ).start()
    }

    override fun serviceReload() {
        if (userStopRequested) {
            CoreLog.w("serviceReload ignored: user stop in progress")
            return
        }
        val gen = generation.get()
        Thread({ reloadCore(gen) }, "core-reload").start()
    }

    private fun reloadCore(gen: Long) {
        coreLock.lock()
        try {
            if (gen != generation.get() || userStopRequested) {
                CoreLog.i("reload superseded before it ran, skipping")
                return
            }
            val config = lastConfigInMemory ?: VpnState.lastConfig(this)
            if (config.isNullOrEmpty()) {
                CoreLog.w("serviceReload ignored: no config available")
                return
            }
            CoreLog.i("reloading core (config ${config.length} bytes)")
            VpnState.set("starting")
            updateNotification("02 云正在重新连接", "正在重新建立连接…")
            ensureSetup(this)
            startOrReloadWithRebuildLocked(config)
            if (gen != generation.get() || userStopRequested) {
                CoreLog.i("reload superseded while reloading, not reporting running")
                return
            }
            lastConfigInMemory = config
            VpnState.saveConfig(this, config, true)
            VpnState.clearError(this)
            VpnState.set("running")
            updateNotification("02 云已连接", "点按打开 02 云")
            CoreLog.i("core reloaded")
        } catch (e: Exception) {
            CoreLog.e("reload core failed", e)
            cleanupServerLocked()
            if (gen == generation.get() && !userStopRequested) {
                VpnState.setWasRunning(this, false)
                VpnState.setError(this, e.message ?: "连接已断开，请重新连接")
                postAlertNotification("02 云连接出现问题", "点按打开 02 云重新连接")
                stopForegroundAndSelf()
            }
        } finally {
            coreLock.unlock()
        }
    }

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
