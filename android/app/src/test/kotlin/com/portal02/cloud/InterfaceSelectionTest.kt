package com.portal02.cloud

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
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
    fun captivePortalOnlyYieldsNull() {
        val wifi = candidate("wlan0", validated = false, captivePortal = true)
        assertNull(InterfaceSelection.selectDefault(listOf(wifi)))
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
}
