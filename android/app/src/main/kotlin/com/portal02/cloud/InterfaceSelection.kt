package com.portal02.cloud

/**
 * Pure interface-selection logic for the default-interface monitor,
 * split out of CloudVpnService so it can be unit-tested on the JVM
 * (no Android types here). The service gathers candidates from
 * ConnectivityManager and feeds them in; every decision that used to
 * be inline (tier preference, captive-portal exclusion, none-report
 * debounce) lives here.
 *
 * Background (2026-12-31, Wi-Fi, 3.0.0+301): during a reconnect the
 * monitor transiently saw zero usable candidates and reported
 * "no interface" to the core; nothing re-checked afterwards, so the
 * core stayed black-holed (no available network interface, 0B)
 * until the next manual reconnect. The debounce decision below is
 * the fix: never report none on the first empty sample, and keep a
 * previously reported interface while re-checking.
 */
object InterfaceSelection {

    /** How long an empty candidate set must persist before none is reported. */
    const val NONE_DEBOUNCE_MS = 2_500L

    /** Watchdog re-evaluation period while the monitor runs. */
    const val WATCHDOG_MS = 20_000L

    /** Short retry when the watchdog could not take the monitor lock. */
    const val WATCHDOG_LOCK_RETRY_MS = 1_000L

    /**
     * Os.if_nametoindex exists only on API 26+ (Android 8.0); minSdk
     * is 24, and calling it on Android 7 throws NoSuchMethodError
     * (an Error, not an Exception), which used to skip the java.net
     * fallback entirely. Gate on the SDK level first.
     */
    fun useIfNametoindex(sdkInt: Int): Boolean = sdkInt >= 26

    enum class WatchdogAction {
        /** Lock held, generation current, listener present: refresh. */
        RUN,

        /** Lock busy: another refresh is in flight; retry shortly
         *  instead of killing the watchdog chain. */
        RETRY_SOON,

        /** Generation superseded or monitor stopped: end the chain. */
        STOP
    }

    /**
     * Decide one watchdog tick. When the lock is busy the generation
     * cannot be checked safely, so retry soon — the retry re-checks
     * and stops then if the monitor was restarted meanwhile. The
     * old code treated lock contention as "dead" and never
     * rescheduled, silently ending self-heal until the next start.
     */
    fun decideWatchdog(
        lockAcquired: Boolean,
        generationMatches: Boolean,
        listenerPresent: Boolean
    ): WatchdogAction = when {
        !lockAcquired -> WatchdogAction.RETRY_SOON
        !generationMatches || !listenerPresent -> WatchdogAction.STOP
        else -> WatchdogAction.RUN
    }

    data class Candidate(
        val name: String,
        val index: Int,
        val expensive: Boolean,
        val validated: Boolean,
        val captivePortal: Boolean,
        val score: Int,
        val isActive: Boolean = false
    )

    /**
     * Pick within one tier: the system default network wins when it
     * is among the candidates, otherwise the highest score.
     */
    fun select(
        candidates: List<Candidate>,
        requireValidated: Boolean,
        excludeCaptivePortal: Boolean = false
    ): Candidate? {
        val tier = candidates.filter {
            (!requireValidated || it.validated) &&
                (!excludeCaptivePortal || !it.captivePortal)
        }
        if (tier.isEmpty()) return null
        tier.firstOrNull { it.isActive }?.let { return it }
        return tier.maxByOrNull { it.score }
    }

    /**
     * Best interface to report to the core: VALIDATED first, then the
     * best unvalidated non-captive-portal candidate (validation can
     * lag or be blocked on a usable network; reporting none then
     * black-holes everything), otherwise null.
     */
    fun selectDefault(candidates: List<Candidate>): Candidate? =
        select(candidates, requireValidated = true)
            ?: select(
                candidates,
                requireValidated = false,
                excludeCaptivePortal = true
            )
            // 305: a captive-portal candidate is still better than
            // reporting none. none is only for zero physical candidates.
            ?: select(
                candidates,
                requireValidated = false,
                excludeCaptivePortal = false
            )

    enum class NoneDecision {
        /** Empty sample is still inside the debounce window: keep the
         *  previous report (or stay silent) and re-check later. */
        DEBOUNCE,

        /** Empty set persisted past the debounce window: report none. */
        REPORT_NONE,

        /** None was already reported for this empty episode. */
        ALREADY_REPORTED
    }

    /**
     * Decide what an empty candidate set means.
     *
     * @param firstEmptyAtMs elapsed-realtime of the first empty sample
     *   in this episode, or 0 when this is the first empty sample.
     * @param nowMs current elapsed-realtime.
     * @param noneAlreadyReported whether none was already sent for
     *   this episode.
     */
    fun decideNone(
        firstEmptyAtMs: Long,
        nowMs: Long,
        noneAlreadyReported: Boolean,
        debounceMs: Long = NONE_DEBOUNCE_MS
    ): NoneDecision = when {
        noneAlreadyReported -> NoneDecision.ALREADY_REPORTED
        firstEmptyAtMs <= 0L -> NoneDecision.DEBOUNCE
        nowMs - firstEmptyAtMs < debounceMs -> NoneDecision.DEBOUNCE
        else -> NoneDecision.REPORT_NONE
    }

    /**
     * Why a network was rejected as a candidate, or null when it is
     * usable. Logged (change-only) so a real-device log shows which
     * filter dropped the Wi-Fi instead of a bare "no interface".
     */
    fun rejectionReason(
        hasCapabilities: Boolean,
        hasInternet: Boolean,
        notVpn: Boolean,
        transportVpn: Boolean,
        hasLinkProperties: Boolean,
        interfaceName: String?,
        isTunName: Boolean,
        index: Int
    ): String? = when {
        !hasCapabilities -> "no-capabilities"
        !hasInternet -> "no-internet-capability"
        !notVpn -> "vpn-capability"
        transportVpn -> "vpn-transport"
        !hasLinkProperties -> "no-link-properties"
        interfaceName.isNullOrEmpty() -> "no-interface-name"
        isTunName -> "tun-interface"
        index <= 0 -> "no-interface-index"
        else -> null
    }

    /**
     * 305: lost networks are only removed from the callback cache.
     * They stay eligible here, because allNetworks / activeNetwork can
     * still list a network that was marked lost and never reported
     * available again. A truly gone network is dropped later when its
     * capabilities or link properties are missing.
     */
    fun <T> unionCandidates(
        cache: Collection<T>,
        active: T?,
        all: Collection<T>
    ): Set<T> {
        val networks = LinkedHashSet<T>()
        networks.addAll(cache)
        if (active != null) networks.add(active)
        networks.addAll(all)
        return networks
    }

    /**
     * 305: missing capabilities are not proof of a VPN. Only an
     * explicit VPN transport, or an explicit missing NOT_VPN
     * capability, marks the interface as the tunnel.
     */
    fun isVpnInterface(
        capabilitiesPresent: Boolean,
        transportVpn: Boolean,
        notVpn: Boolean,
        tunName: Boolean
    ): Boolean {
        if (tunName) return true
        if (!capabilitiesPresent) return false
        return transportVpn || !notVpn
    }

    /** Empty-address entries must not reserve the interface name. */
    fun reservesSeenName(hasAddresses: Boolean): Boolean = hasAddresses

    /**
     * 305: if both if_nametoindex and java.net fail, keep a stable
     * positive index derived from the name so the interface is not
     * dropped and the default-interface report uses the same index.
     * Index -1 is treated by the core as "none".
     */
    fun resolveInterfaceIndex(primary: Int, enumerated: Int, name: String): Int {
        if (primary > 0) return primary
        if (enumerated > 0) return enumerated
        if (name.isEmpty()) return -1
        val hashed = name.hashCode() and 0x7fffffff
        return if (hashed == 0) 1 else hashed
    }

    data class FallbackHint(
        val name: String,
        val index: Int,
        val wifi: Boolean,
        val cellular: Boolean,
        val ethernet: Boolean,
        val tun: Boolean,
        val vpn: Boolean,
        val hasAddress: Boolean,
        val score: Int,
        val isActive: Boolean = false
    )

    /**
     * Last resort when the normal tiers found nothing: a Wi-Fi,
     * cellular or ethernet interface that is not the tunnel and has
     * an address. Captive and lost state are intentionally ignored.
     */
    fun selectFallback(hints: List<FallbackHint>): FallbackHint? {
        val tier = hints.filter {
            !it.tun && !it.vpn && it.hasAddress && it.index > 0 &&
                (it.wifi || it.cellular || it.ethernet)
        }
        if (tier.isEmpty()) return null
        tier.firstOrNull { it.isActive }?.let { return it }
        return tier.maxByOrNull { it.score }
    }

    /** Linux IFF_UP | IFF_RUNNING, matching OsConstants on Android. */
    const val INTERFACE_FLAGS_UP_RUNNING = 0x1 or 0x40
}
