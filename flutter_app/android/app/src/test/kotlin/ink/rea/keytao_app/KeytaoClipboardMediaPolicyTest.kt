package ink.rea.keytao_app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoClipboardMediaPolicyTest {
    @Test
    fun `mime acceptance supports exact type family and universal wildcards`() {
        assertTrue(mimeAccepted("image/png", arrayOf("image/png")))
        assertTrue(mimeAccepted("image/png", arrayOf("text/plain", "image/*")))
        assertTrue(mimeAccepted("application/pdf", arrayOf("*/*")))
        assertFalse(mimeAccepted("image/png", arrayOf("image/jpeg", "video/*")))
        assertFalse(mimeAccepted("image/png", emptyArray()))
        assertFalse(mimeAccepted("imageevil/png", arrayOf("image/*")))
    }
}
