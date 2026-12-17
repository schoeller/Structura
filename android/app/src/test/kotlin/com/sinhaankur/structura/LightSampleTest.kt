package com.sinhaankur.structura

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The ARCore gamma→linear colour-correction conversion (CONTRACT.md erratum
 * E-1, review finding F-1): ARCore reports three GAMMA-space RGB scale
 * factors, and the STR1 field is linear RGB — each factor to the power 2.2,
 * clamped at 0. Pure JVM: no ARCore type involved.
 */
class LightSampleTest {

    @Test
    fun oneOneOneStaysOneOneOne() {
        assertArrayEquals(
            floatArrayOf(1f, 1f, 1f), rgbCorrectionFromGamma(1f, 1f, 1f), 0f)
    }

    @Test
    fun halfIsRisenToThePowerTwoPointTwo() {
        // 0.5^2.2 ≈ 0.21763764 (within 1e-6), on every channel.
        val expected = Math.pow(0.5, 2.2).toFloat()
        val out = rgbCorrectionFromGamma(0.5f, 0.5f, 0.5f)
        for (i in 0..2) assertEquals(expected, out[i], 1e-6f)
        assertEquals(0.2176376f, out[0], 1e-6f) // sanity: ≈0.2176
    }

    @Test
    fun zeroNegativeNaNAndInfiniteClampToZero() {
        assertArrayEquals(floatArrayOf(0f, 0f, 0f), rgbCorrectionFromGamma(0f, 0f, 0f), 0f)
        assertArrayEquals(
            floatArrayOf(0f, 0f, 0f), rgbCorrectionFromGamma(-0.4f, 0f, -1f), 0f)
        assertArrayEquals(
            floatArrayOf(0f, 0f, 0f), rgbCorrectionFromGamma(Float.NaN, 0f, 0f), 0f)
        assertArrayEquals(
            floatArrayOf(0f, 0f, 0f),
            rgbCorrectionFromGamma(Float.POSITIVE_INFINITY, Float.NEGATIVE_INFINITY, 0f), 0f)
    }

    @Test
    fun channelsConvertIndependently() {
        val out = rgbCorrectionFromGamma(0.5f, 1f, 0.25f)
        assertEquals(Math.pow(0.5, 2.2).toFloat(), out[0], 1e-6f)
        assertEquals(1f, out[1], 0f)
        assertEquals(Math.pow(0.25, 2.2).toFloat(), out[2], 1e-6f)
    }
}
