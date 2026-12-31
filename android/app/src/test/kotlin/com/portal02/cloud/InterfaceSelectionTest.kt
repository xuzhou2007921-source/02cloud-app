package com.portal02.cloud

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 3.0.0+302: default-interface selection + none-report debounce.
 * Regression for the 2026-12-31 Wi-Fi log: a transient empty
 * candidate set during reconnect reported "no interface" and the
 * core stayed black-holed (no available network interface, 0B).
 */
class InterfaceSelectionTest {

    private fun candidate(
        name: String = "wlan0",
        validated: Boolean = true,
        captivePortal: Boolean = false,
        score: Int = 250,
        isActive: Boolean = false
    ) = InterfaceSelection.Candidate(
        name = name,
        index = 3,
        expensive = false,
        validated = validated,
        captivePortal = captivePortal,
        score = score,
        isActive = isActive
    )

    @Test
    fun validatedBeatsUnvalidated() {
        val wifi = candidate("wlan0", validated = false, score = 250)
        val cell = candidate("rmnet0", validated = true, score = 100)
        assertEquals(
            "rmnet0",
            InterfaceSelection.selectDefault(listOf(wifi, cell))?.name
        )
    }

    @Test
    fun unvalidatedNonCaptiveIsFallback() {
        val wifi = candidate("wlan0", validated = false)
        assertEquals(
            "wlan0",
            InterfaceSelection.selectDefault(listOf(wifi))?.name
        )
    }

    @Test
    fun captivePortalOnlyIsReported() {
        val wifi = candidate("wlan0", validated = false, captivePortal = true)
        assertEquals(
            "wlan0",
            InterfaceSelection.selectDefault(listOf(wifi))?.name
        )
    }

    @Test
    fun captiveExcludedButCellularFallbackWins() {
        val wifi = candidate(
            "wlan0", validated = false, captivePortal = true, score = 250
        )
        val cell = candidate("rmnet0", validated = false, score = 100)
        assertEquals(
            "rmnet0",
            InterfaceSelection.selectDefault(listOf(wifi, cell))?.name
        )
    }

    @Test
    fun activeNetworkWinsWithinTier() {
        val wifi = candidate("wlan0", score = 250)
        val cell = candidate("rmnet0", score = 100, isActive = true)
        assertEquals(
            "rmnet0",
            InterfaceSelection.selectDefault(listOf(wifi, cell))?.name
        )
    }

    @Test
    fun emptyCandidatesYieldNull() {
        assertNull(InterfaceSelection.selectDefault(emptyList()))
    }

    @Test
    fun firstEmptySampleDebounces() {
        assertEquals(
            InterfaceSelection.NoneDecision.DEBOUNCE,
            InterfaceSelection.decideNone(
                firstEmptyAtMs = 0L,
                nowMs = 10_000L,
                noneAlreadyReported = false
            )
        )
    }

    @Test
    fun emptyInsideWindowStillDebounces() {
        assertEquals(
            InterfaceSelection.NoneDecision.DEBOUNCE,
            InterfaceSelection.decideNone(
                firstEmptyAtMs = 10_000L,
                nowMs = 10_000L + InterfaceSelection.NONE_DEBOUNCE_MS - 1,
                noneAlreadyReported = false
            )
        )
    }

    @Test
    fun emptyPastWindowReportsNone() {
        assertEquals(
            InterfaceSelection.NoneDecision.REPORT_NONE,
            InterfaceSelection.decideNone(
                firstEmptyAtMs = 10_000L,
                nowMs = 10_000L + InterfaceSelection.NONE_DEBOUNCE_MS,
                noneAlreadyReported = false
            )
        )
    }

    @Test
    fun noneNotReportedTwicePerEpisode() {
        assertEquals(
            InterfaceSelection.NoneDecision.ALREADY_REPORTED,
            InterfaceSelection.decideNone(
                firstEmptyAtMs = 10_000L,
                nowMs = 99_000L,
                noneAlreadyReported = true
            )
        )
    }

    @Test
    fun rejectionReasons() {
        fun reason(
            hasCapabilities: Boolean = true,
            hasInternet: Boolean = true,
            notVpn: Boolean = true,
            transportVpn: Boolean = false,
            hasLinkProperties: Boolean = true,
            interfaceName: String? = "wlan0",
            isTunName: Boolean = false,
            index: Int = 3
        ) = InterfaceSelection.rejectionReason(
            hasCapabilities, hasInternet, notVpn, transportVpn,
            hasLinkProperties, interfaceName, isTunName, index
        )

        assertNull(reason())
        assertEquals("no-capabilities", reason(hasCapabilities = false))
        assertEquals("no-internet-capability", reason(hasInternet = false))
        assertEquals("vpn-capability", reason(notVpn = false))
        assertEquals("vpn-transport", reason(transportVpn = true))
        assertEquals(
            "no-link-properties", reason(hasLinkProperties = false)
        )
        assertEquals("no-interface-name", reason(interfaceName = null))
        assertEquals("tun-interface", reason(isTunName = true))
        assertEquals("no-interface-index", reason(index = -1))
    }

    // 3.0.0+303 regression: Os.if_nametoindex is API 26+; on
    // Android 7 (minSdk 24) calling it throws NoSuchMethodError.
    @Test
    fun ifNametoindexGatedToApi26() {
        assertFalse(InterfaceSelection.useIfNametoindex(24))
        assertFalse(InterfaceSelection.useIfNametoindex(25))
        assertTrue(InterfaceSelection.useIfNametoindex(26))
        assertTrue(InterfaceSelection.useIfNametoindex(35))
    }

    // 3.0.0+303 regression: watchdog lock contention must retry,
    // not kill the self-heal chain.
    @Test
    fun watchdogLockContentionRetries() {
        assertEquals(
            InterfaceSelection.WatchdogAction.RETRY_SOON,
            InterfaceSelection.decideWatchdog(
                lockAcquired = false,
                generationMatches = false,
                listenerPresent = false
            )
        )
        assertEquals(
            InterfaceSelection.WatchdogAction.RUN,
            InterfaceSelection.decideWatchdog(
                lockAcquired = true,
                generationMatches = true,
                listenerPresent = true
            )
        )
        assertEquals(
            InterfaceSelection.WatchdogAction.STOP,
            InterfaceSelection.decideWatchdog(
                lockAcquired = true,
                generationMatches = false,
                listenerPresent = true
            )
        )
        assertEquals(
            InterfaceSelection.WatchdogAction.STOP,
            InterfaceSelection.decideWatchdog(
                lockAcquired = true,
                generationMatches = true,
                listenerPresent = false
            )
        )
    }

    // 3.0.0+305: lost networks stay eligible for selection.
    @Test
    fun lostNetworkStaysInCandidateUnion() {
        val union = InterfaceSelection.unionCandidates(
            cache = listOf("wlan0"),
            active = "wlan0",
            all = listOf("wlan0", "rmnet0")
        )
        assertTrue(union.contains("wlan0"))
        assertTrue(union.contains("rmnet0"))
    }

    @Test
    fun missingCapabilitiesAreNotVpn() {
        assertFalse(
            InterfaceSelection.isVpnInterface(
                capabilitiesPresent = false,
                transportVpn = false,
                notVpn = false,
                tunName = false
            )
        )
        assertTrue(
            InterfaceSelection.isVpnInterface(
                capabilitiesPresent = true,
                transportVpn = false,
                notVpn = false,
                tunName = false
            )
        )
        assertTrue(
            InterfaceSelection.isVpnInterface(
                capabilitiesPresent = false,
                transportVpn = false,
                notVpn = false,
                tunName = true
            )
        )
    }

    @Test
    fun emptyAddressesDoNotReserveName() {
        assertFalse(InterfaceSelection.reservesSeenName(false))
        assertTrue(InterfaceSelection.reservesSeenName(true))
    }

    @Test
    fun missingIndexGetsStablePositiveFallback() {
        val hashed = InterfaceSelection.resolveInterfaceIndex(-1, -1, "wlan0")
        assertTrue(hashed > 0)
        assertEquals(
            hashed,
            InterfaceSelection.resolveInterfaceIndex(-1, 0, "wlan0")
        )
        assertEquals(7, InterfaceSelection.resolveInterfaceIndex(7, 3, "wlan0"))
        assertEquals(3, InterfaceSelection.resolveInterfaceIndex(-1, 3, "wlan0"))
    }

    @Test
    fun fallbackPicksPhysicalInterfaceWithAddress() {
        val tun = InterfaceSelection.FallbackHint(
            name = "tun0", index = 9, wifi = false, cellular = false,
            ethernet = false, tun = true, vpn = true, hasAddress = true, score = 900
        )
        val wifi = InterfaceSelection.FallbackHint(
            name = "wlan0", index = 4, wifi = true, cellular = false,
            ethernet = false, tun = false, vpn = false, hasAddress = true, score = 200
        )
        val empty = InterfaceSelection.FallbackHint(
            name = "wlan1", index = 5, wifi = true, cellular = false,
            ethernet = false, tun = false, vpn = false, hasAddress = false, score = 250
        )
        assertEquals(
            "wlan0",
            InterfaceSelection.selectFallback(listOf(tun, empty, wifi))?.name
        )
        assertNull(InterfaceSelection.selectFallback(listOf(tun, empty)))
    }

    @Test
    fun interfaceFlagsAreUpAndRunning() {
        assertEquals(0x41, InterfaceSelection.INTERFACE_FLAGS_UP_RUNNING)
    }

}
