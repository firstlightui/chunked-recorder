package dev.firstlightui.chunkedrecorder

import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class AdtsPlaybackTest {
    @get:Rule val folder = TemporaryFolder()

    @Test fun syntheticToneDecodesSeparatelyAndConcatenatesLosslessly() {
        assumeTrue("Install ffmpeg to run the synthetic playback test", System.getenv("PATH").orEmpty().split(File.pathSeparator)
            .any { File(it, "ffmpeg").canExecute() })
        fun ffmpeg(vararg args: String) {
            val process = ProcessBuilder("ffmpeg", "-v", "error", "-xerror", *args)
                .directory(folder.root).redirectErrorStream(true).start()
            val output = process.inputStream.bufferedReader().readText()
            assertEquals(output, 0, process.waitFor())
        }
        ffmpeg("-f", "lavfi", "-i", "sine=frequency=700:sample_rate=32000:duration=11.2", "-c:a", "aac",
            "-b:a", "64k", "-f", "adts", "tone.aac")
        val tone = File(folder.root, "tone.aac").readBytes()
        val parts = mutableListOf<ByteArray>()
        val writer = AdtsSegments(5000) { bytes, _ -> parts.add(bytes) }
        var pos = 0
        var ms = 0L
        // Feed just the raw AAC access units MediaCodec would supply, without FFmpeg's ADTS headers.
        while (pos < tone.size) {
            val length = ((tone[pos + 3].toInt() and 3) shl 11) or
                ((tone[pos + 4].toInt() and 255) shl 3) or ((tone[pos + 5].toInt() and 224) shr 5)
            require(length >= 8 && pos + length <= tone.size)
            ms += 32
            writer.append(tone.copyOfRange(pos + 7, pos + length), ms)
            pos += length
        }
        writer.flush(ms)
        assertEquals(3, parts.size)
        val received = receive(parts)
        val joined = received.reduce { a, b -> a + b }
        assertArrayEquals(tone, joined)
        (received + listOf(joined)).forEachIndexed { i, bytes ->
            File(folder.root, "$i.aac").writeBytes(bytes)
            ffmpeg("-i", "$i.aac", "-f", "s16le", "$i.pcm")
            val duration = File(folder.root, "$i.pcm").length() / 64
            assertEquals(listOf(5024L, 4992L, ms - 10016, ms)[i], duration)
        }
        File(folder.root, "segment.bin").writeBytes(joined)
        ffmpeg("-i", "segment.bin", "-filter_complex", "[0:a]concat=n=1:v=0:a=1[out]", "-map", "[out]",
            "-ac", "1", "-c:a", "libopus", "-b:a", "64000", "session.ogg")
        ffmpeg("-i", "session.ogg", "-f", "null", "-")
    }

    private fun receive(parts: List<ByteArray>): List<ByteArray> {
        val certificate = HeldCertificate.Builder().addSubjectAlternativeName("localhost").build()
        val server = HandshakeCertificates.Builder().heldCertificate(certificate).build()
        val trust = HandshakeCertificates.Builder().addTrustedCertificate(certificate.certificate).build()
        val client = Uploads.client.newBuilder().sslSocketFactory(trust.sslSocketFactory(), trust.trustManager).build()
        return MockWebServer().use { endpoint ->
            endpoint.useHttps(server.sslSocketFactory(), false)
            endpoint.start()
            val path = "/prefix/r7/segments/s9/chunks/"
            val record = Recording("s9", endpoint.url(path).toString() + "{n}", mapOf("Authorization" to "Bearer synthetic"), 5000)
            endpoint.enqueue(MockResponse().setResponseCode(307).setHeader("Location", "/unexpected"))
            endpoint.enqueue(MockResponse().setResponseCode(403))
            client.newCall(Uploads.request(record, parts.first())).execute().use { assertEquals(307, it.code) }
            assertEquals(1, endpoint.requestCount)
            val retry = endpoint.takeRequest().body.readByteArray()
            client.newCall(Uploads.request(record, parts.first())).execute().use { assertEquals(403, it.code) }
            assertArrayEquals(retry, endpoint.takeRequest().body.readByteArray())
            parts.mapIndexed { index, bytes ->
                endpoint.enqueue(MockResponse().setResponseCode(204))
                val request = Uploads.request(record.copy(uploaded = index, headers = mapOf("Authorization" to "Bearer renewed")), bytes)
                client.newCall(request).execute().use { assertEquals(204, it.code) }
                val put = endpoint.takeRequest()
                assertEquals("PUT", put.method)
                assertEquals(path + index, put.path)
                assertEquals("Bearer renewed", put.getHeader("Authorization"))
                assertEquals("audio/aac", put.getHeader("Content-Type"))
                assertNull(put.getHeader("Cookie"))
                put.body.readByteArray()
            }
        }
    }
}
