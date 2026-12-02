package com.sinhaankur.structura

import org.junit.Assert.assertEquals
import org.junit.Test
import kotlin.math.cos
import kotlin.math.sin

/** Regression coverage for the pure synthetic-pose helper used by replay tests. */
class AcquisitionSelfTestPoseTest {

    @Test
    fun lookPoseAppliesYawAroundWorldY() {
        // At the box centre's X/Y and in front of it, look-at is identity.
        // A world-Y yaw therefore has a direct, independent quaternion oracle.
        val yawDeg = 30f
        val pose = ScanFusionSelfTest.lookPose(
            ex = ScanFusionSelfTest.CX0,
            ey = ScanFusionSelfTest.CY0,
            ez = ScanFusionSelfTest.CZ0 + 0.7f,
            yawDeg = yawDeg,
            pitchDeg = 0f,
            rollDeg = 0f,
        )
        val half = Math.toRadians(yawDeg.toDouble() / 2.0)

        assertEquals(0f, pose.qx, 1e-6f)
        assertEquals(sin(half).toFloat(), pose.qy, 1e-6f)
        assertEquals(0f, pose.qz, 1e-6f)
        assertEquals(cos(half).toFloat(), pose.qw, 1e-6f)
    }
}
