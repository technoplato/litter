package com.litter.android.state

import org.junit.Assert.assertEquals
import org.junit.Test

class AppLaunchStateDefaultsTest {
    @Test
    fun freshLaunchDefaultsToGPT55XHigh() {
        val snapshot = AppLaunchStateSnapshot()

        assertEquals("gpt-5.5", snapshot.selectedModel)
        assertEquals("xhigh", snapshot.reasoningEffort)
    }
}
