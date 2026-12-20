package com.you.life360monitor

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WebViewDeliveryTest {
    @Test fun bridgeGetsEveryFrameRegardlessOfPushFlag() {
        assertTrue(WebViewDelivery.shouldPush(bridgeMode = true, pushFlag = true))
        assertTrue(WebViewDelivery.shouldPush(bridgeMode = true, pushFlag = false))
    }

    @Test fun realSocketPageNeverGetsASecondCopy() {
        assertFalse(WebViewDelivery.shouldPush(bridgeMode = false, pushFlag = true))
        assertFalse(WebViewDelivery.shouldPush(bridgeMode = false, pushFlag = false))
    }
}
