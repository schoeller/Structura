package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Test

/** Pure name-collision contracts; no Android or Flutter classes are loaded. */
class BundleNamingTest {
    @Test
    fun suggestedNameIsKeptWhenFolderIsFree() {
        assertEquals("scan-2026.zip", BundleNaming.nonCollidingName("scan-2026.zip", setOf("other.zip")))
        assertEquals("scan.zip", BundleNaming.nonCollidingName("scan.zip", emptySet()))
    }

    @Test
    fun collisionPicksFirstFreeDashSuffix() {
        assertEquals("scan-1.zip", BundleNaming.nonCollidingName("scan.zip", setOf("scan.zip")))
        assertEquals(
            "scan-2.zip",
            BundleNaming.nonCollidingName("scan.zip", setOf("scan.zip", "scan-1.zip")))
        assertEquals(
            "scan-3.zip",
            BundleNaming.nonCollidingName("scan.zip", setOf("scan.zip", "scan-1.zip", "scan-2.zip")))
    }

    @Test
    fun collisionCheckIsCaseInsensitive() {
        assertEquals("Scan-1.zip", BundleNaming.nonCollidingName("Scan.zip", setOf("SCAN.zip")))
    }

    @Test
    fun sanitizeStripsPathsAndIllegalCharacters() {
        assertEquals("report.zip", BundleNaming.sanitizeZipName("../../etc/report.zip"))
        assertEquals("my_scan.zip", BundleNaming.sanitizeZipName("my:scan"))
        assertEquals("c_d_.zip", BundleNaming.sanitizeZipName("a/b\\c|d*.zip"))
        assertEquals(BundleNaming.DEFAULT_NAME, BundleNaming.sanitizeZipName(""))
        assertEquals(BundleNaming.DEFAULT_NAME, BundleNaming.sanitizeZipName(null))
        assertEquals(BundleNaming.DEFAULT_NAME, BundleNaming.sanitizeZipName("///"))
    }

    @Test
    fun sanitizeAppendsZipOnlyWhenMissing() {
        assertEquals("session.zip", BundleNaming.sanitizeZipName("session"))
        assertEquals("Session.ZIP", BundleNaming.sanitizeZipName("Session.ZIP"))
        assertEquals("review-bundle.zip", BundleNaming.sanitizeZipName(" review-bundle.zip "))
    }
}
