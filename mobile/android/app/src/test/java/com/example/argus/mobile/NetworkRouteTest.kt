package com.example.argus.mobile

import com.example.argus.mobile.data.Fingerprint
import com.example.argus.mobile.data.NetworkRoute
import com.example.argus.mobile.data.constantTimeEqual
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NetworkRouteTest {

    @Test
    fun tailscaleIpv4RangeBoundaries() {
        // 100.64.0.0/10 spans 100.64.0.0 through 100.127.255.255.
        assertFalse(NetworkRoute.isTailscaleIpv4("100.63.255.254"))
        assertTrue(NetworkRoute.isTailscaleIpv4("100.64.0.1"))
        assertTrue(NetworkRoute.isTailscaleIpv4("100.127.255.254"))
        assertFalse(NetworkRoute.isTailscaleIpv4("100.128.0.1"))
        assertFalse(NetworkRoute.isTailscaleIpv4("192.168.1.42"))
    }

    @Test
    fun tailscaleIpv4ExactEdgesAndNeighbours() {
        assertTrue(NetworkRoute.isTailscaleIpv4("100.64.0.0"))
        assertTrue(NetworkRoute.isTailscaleIpv4("100.127.255.255"))
        assertTrue(NetworkRoute.isTailscaleIpv4(" 100.101.102.103 "))
        assertFalse(NetworkRoute.isTailscaleIpv4("101.64.0.1"))
        assertFalse(NetworkRoute.isTailscaleIpv4("99.64.0.1"))
        assertFalse(NetworkRoute.isTailscaleIpv4("10.64.0.1"))
    }

    @Test
    fun malformedAddressesAreNotTailscale() {
        for (input in listOf("", "100.64.0", "100.64.0.1.5", "100.64.0.256", "100.64.0.-1", "100.64.a.1", "100.64..1", "studio.local")) {
            assertFalse("\"$input\" must not be classified as Tailscale IPv4", NetworkRoute.isTailscaleIpv4(input))
        }
    }

    @Test
    fun routeLabels() {
        assertEquals("Tailscale", NetworkRoute.routeLabel("100.64.0.1"))
        assertEquals("Tailscale", NetworkRoute.routeLabel("100.127.255.254"))
        assertEquals("LAN", NetworkRoute.routeLabel("100.63.255.254"))
        assertEquals("LAN", NetworkRoute.routeLabel("100.128.0.1"))
        assertEquals("LAN", NetworkRoute.routeLabel("192.168.1.42"))
        assertEquals("LAN", NetworkRoute.routeLabel("studio.local"))
    }

    @Test
    fun tailscaleMagicDnsAndIpv6AreRecognised() {
        assertEquals("Tailscale", NetworkRoute.routeLabel("studio.tailnet-1234.ts.net"))
        assertEquals("Tailscale", NetworkRoute.routeLabel("Studio.Tailnet-1234.TS.NET."))
        assertEquals("Tailscale", NetworkRoute.routeLabel("fd7a:115c:a1e0::1"))
        assertEquals("Tailscale", NetworkRoute.routeLabel("[fd7a:115c:a1e0:ab12:4843:cd96:6265:6667]"))
        assertEquals("LAN", NetworkRoute.routeLabel("fd7a:115c:a1e1::1"))
        assertEquals("LAN", NetworkRoute.routeLabel("fe80::1%wlan0"))
        assertEquals("LAN", NetworkRoute.routeLabel("ts.net.example.com"))
        assertEquals("LAN", NetworkRoute.routeLabel("notts.net"))
    }

    @Test
    fun constantTimeEqualComparesContent() {
        val fingerprint = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
        assertTrue(constantTimeEqual(fingerprint, String(fingerprint.toCharArray())))
        assertTrue(constantTimeEqual("", ""))
        assertFalse(constantTimeEqual(fingerprint, fingerprint.dropLast(1) + "9"))
        assertFalse(constantTimeEqual(fingerprint, "8" + fingerprint.drop(1)))
        assertFalse("A prefix is not equal", constantTimeEqual(fingerprint, fingerprint.dropLast(1)))
        assertFalse(constantTimeEqual(fingerprint.dropLast(1), fingerprint))
        assertFalse(constantTimeEqual(fingerprint, ""))
        assertFalse("Comparison is case-sensitive; callers normalise first", constantTimeEqual("ab", "AB"))
        assertTrue(constantTimeEqual(byteArrayOf(1, 2, 3), byteArrayOf(1, 2, 3)))
        assertFalse(constantTimeEqual(byteArrayOf(1, 2, 3), byteArrayOf(1, 2, 4)))
        assertFalse("A trailing zero byte still differs", constantTimeEqual(byteArrayOf(1, 2), byteArrayOf(1, 2, 0)))
    }

    @Test
    fun fingerprintHelpers() {
        // SHA-256("test"), a well-known vector.
        assertEquals(
            "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
            Fingerprint.sha256Hex("test".toByteArray()),
        )
        assertEquals("9f86d081", Fingerprint.normalize("9F:86:D0 81\n"))
        assertTrue(Fingerprint.isValid("9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"))
        assertFalse(Fingerprint.isValid("9f86d081"))
        assertFalse(Fingerprint.isValid("zf86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"))
    }
}
