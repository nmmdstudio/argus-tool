package com.example.argus.mobile

import com.example.argus.mobile.data.PairingPayload
import com.example.argus.mobile.data.QrDecoder
import com.example.argus.mobile.data.SyncPermission
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class QrDecoderTest {

    private val payload = PairingPayload(
        hosts = listOf("192.168.1.42", "100.101.102.103"),
        fp = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
        tok = "c2VjcmV0LXRva2VuLWZvci10ZXN0cw",
        perm = SyncPermission.RW,
        name = "Studio Mac",
    )

    /** Renders [text] as a QR code into a luminance plane, the way a camera frame arrives. */
    private fun render(text: String, size: Int, dark: Byte, light: Byte): ByteArray {
        val matrix = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, size, size)
        return ByteArray(size * size) { index ->
            if (matrix.get(index % size, index / size)) dark else light
        }
    }

    @Test
    fun decodesAPairingQrCodeBackToThePayload() {
        val size = 480
        val frame = render(payload.encodeCompactJson(), size, dark = 0x10, light = 0xF0.toByte())
        val text = QrDecoder.decode(frame, size, size)
        assertEquals(payload.encodeCompactJson(), text)
        assertEquals(payload, PairingPayload.decode(text!!))
    }

    @Test
    fun decodesAnInvertedQrCode() {
        val size = 480
        val frame = render(payload.encodeCompactJson(), size, dark = 0xF0.toByte(), light = 0x10)
        assertEquals(payload.encodeCompactJson(), QrDecoder.decode(frame, size, size))
    }

    @Test
    fun returnsNullWhenThereIsNoCodeOrTheBufferIsTooSmall() {
        assertNull(QrDecoder.decode(ByteArray(320 * 240) { 0x80.toByte() }, 320, 240))
        assertNull(QrDecoder.decode(ByteArray(10), 320, 240))
        assertNull(QrDecoder.decode(ByteArray(0), 0, 0))
    }
}
