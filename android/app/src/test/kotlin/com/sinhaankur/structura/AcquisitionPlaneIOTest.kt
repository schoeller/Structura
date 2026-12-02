package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/** Pure JVM tests: this loads AcquisitionPlaneIO, never the Android renderer. */
class AcquisitionPlaneIOTest {

    @Test
    fun chromaPlaneByteCountsUseTheirOwnRowAndPixelStrides() {
        // Four chroma columns and three rows, with deliberately different U/V layouts.
        val uBytes = AcquisitionPlaneIO.requiredBytes(
            rowStride = 9, pixelStride = 2, pixelBytes = 1, width = 4, height = 3)
        val vBytes = AcquisitionPlaneIO.requiredBytes(
            rowStride = 7, pixelStride = 1, pixelBytes = 1, width = 4, height = 3)

        assertEquals(9 * 2 + 2 * 3 + 1, uBytes)
        assertEquals(7 * 2 + 4, vBytes)
        assertTrue("the fixture must not allow one shared UV size", uBytes != vBytes)
    }

    @Test
    fun copyIntoOwnedBufferCopiesTheRequestedPrefixWithoutMovingTheSource() {
        val source = ByteBuffer.wrap(byteArrayOf(1, 2, 3, 4, 5, 6))
        source.position(2) // ARCore may leave a plane buffer at a non-zero position.
        val owned = ByteBuffer.allocateDirect(4)

        AcquisitionPlaneIO.copyInto(owned, source, bytes = 4)

        assertEquals("source position is caller-owned", 2, source.position())
        assertEquals(0, owned.position())
        assertEquals(4, owned.limit())
        val copied = ByteArray(4)
        owned.get(copied)
        // Image.Plane data starts at buffer offset zero even if the caller's
        // current position is nonzero; the copy leaves that position untouched.
        assertArrayEquals(byteArrayOf(1, 2, 3, 4), copied)
    }

    @Test
    fun finalPixelOfLastRowDoesNotRequireTrailingPadding() {
        val required = AcquisitionPlaneIO.requiredBytes(
            rowStride = 40, pixelStride = 1, pixelBytes = 1, width = 16, height = 12)
        val source = ByteBuffer.allocateDirect(required)
        for (i in 0 until required) source.put(i.toByte())
        val owned = ByteBuffer.allocateDirect(required)
        AcquisitionPlaneIO.copyInto(owned, source, required)
        assertEquals(required, owned.remaining())
        assertEquals(required, source.position())
    }

    @Test
    fun shortSourceNeverLeavesStaleBytesInAnOwnedBuffer() {
        val source = ByteBuffer.wrap(byteArrayOf(1, 2))
        val owned = ByteBuffer.allocateDirect(4)
        assertThrows(IllegalArgumentException::class.java) {
            AcquisitionPlaneIO.copyInto(owned, source, bytes = 4)
        }
    }
}
