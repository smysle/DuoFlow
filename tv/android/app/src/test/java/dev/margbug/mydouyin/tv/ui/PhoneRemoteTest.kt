package dev.margbug.mydouyin.tv.ui

import dev.margbug.mydouyin.tv.core.Mode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** #306: a QR code naming loopback sends the phone to itself, so the modal asks for a LAN address instead. */
class PhoneRemoteTest {
    @Test
    fun onlyALanAddressIsReachableFromThePhone() {
        assertTrue(phoneCanReach("http://192.168.1.23:39279/remote?k=abc"))
        assertTrue(phoneCanReach("http://10.0.2.16:39279/remote?k=abc"))
        assertFalse(phoneCanReach("http://127.0.0.1:39279/remote?k=abc"))
        assertFalse(phoneCanReach("http://localhost:39279/remote?k=abc"))
        assertFalse(phoneCanReach(""))
    }

    @Test
    fun dataImageQrExtractsAndNormalizesBase64Payloads() {
        assertEquals(
            "iVBORw0KGgo+/",
            decodeDataImageBase64("data:image/png;base64, iVBORw0KGgo-_ "),
        )
        assertNull(decodeDataImageBase64("https://passport.ximalaya.com/qr"))
        assertNull(decodeDataImageBase64("data:image/png;base64,"))
    }

    @Test
    fun fanqieAccountEntryAppearsAndRoutesNonQrModesToPhoneOrCompanion() {
        val modes = accountSettingsModes()
        assertTrue(Mode.FANQIE in modes)
        assertFalse(Mode.TVBOX in modes)
        assertFalse(modeSupportsQrLogin(Mode.FANQIE))
        assertFalse(modeSupportsQrLogin(Mode.TIKTOK))
        assertFalse(modeSupportsQrLogin(Mode.LIVE))
        assertTrue(modeSupportsQrLogin(Mode.BILI))
        assertTrue(modeSupportsQrLogin(Mode.DOUYIN))
        assertTrue(modeSupportsQrLogin(Mode.XIMALAYA))
    }
}
