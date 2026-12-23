package dev.firstlightui.chunkedrecorder

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.SystemClock
import java.io.ByteArrayOutputStream
import java.nio.ByteOrder

internal const val RATE = 32000

// One AAC-LC access unit per ADTS frame. Keep the encoder running across chunk boundaries
// so concatenation doesn't introduce a fresh encoder delay every five seconds.
internal class AdtsSegments(private val slice: Int, private val publish: (ByteArray, Long) -> Unit) {
    private val buffer = ByteArrayOutputStream()
    private var samples = 0L
    private var boundary = slice.toLong()

    fun append(frame: ByteArray, capturedMs: Long) {
        val size = frame.size + 7
        require(size in 8..8191)
        // MPEG-4, no CRC, LC, frequency index 5 (32 kHz), channel configuration 1.
        buffer.write(byteArrayOf(0xff.toByte(), 0xf1.toByte(), 0x54, (0x40 or (size shr 11)).toByte(),
            (size shr 3).toByte(), ((size shl 5) or 31).toByte(), 0xfc.toByte()))
        buffer.write(frame)
        samples += 1024
        val ms = samples * 1000 / RATE
        if (ms >= boundary) {
            flush(minOf(ms, capturedMs))
            boundary += slice
        }
    }

    fun flush(ms: Long) {
        if (buffer.size() == 0) return
        publish(buffer.toByteArray(), ms)
        buffer.reset()
    }
}

internal class Aac(private val chunks: AdtsSegments) : AutoCloseable {
    private val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
    private val info = MediaCodec.BufferInfo()
    private var samples = 0L
    val ms get() = samples * 1000 / RATE

    fun start() {
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, RATE, 1).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, 64000)
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
        }
        codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        codec.start()
    }

    fun write(pcm: ShortArray, count: Int) {
        val deadline = SystemClock.elapsedRealtime() + 2000
        var offset = 0
        do {
            check(SystemClock.elapsedRealtime() < deadline)
            val index = codec.dequeueInputBuffer(10000)
            if (index < 0) {
                drain(false)
                continue
            }
            val input = checkNotNull(codec.getInputBuffer(index)).order(ByteOrder.nativeOrder()).asShortBuffer()
            val length = minOf(input.remaining(), count - offset)
            input.put(pcm, offset, length)
            codec.queueInputBuffer(index, 0, length * 2, samples * 1000000 / RATE,
                if (count == 0) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0)
            samples += length
            offset += length
            drain(count == 0)
            if (count == 0) return
        } while (offset < count || count == 0)
    }

    private fun drain(ending: Boolean) {
        val deadline = SystemClock.elapsedRealtime() + 2000
        while (true) {
            check(SystemClock.elapsedRealtime() < deadline)
            val index = codec.dequeueOutputBuffer(info, if (ending) 10000L else 0L)
            if (index == MediaCodec.INFO_TRY_AGAIN_LATER && !ending) return
            if (index < 0) continue
            try {
                if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                    val frame = ByteArray(info.size)
                    checkNotNull(codec.getOutputBuffer(index)).get(frame)
                    chunks.append(frame, ms)
                }
            } finally {
                codec.releaseOutputBuffer(index, false)
            }
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
        }
    }

    override fun close() = codec.release()
}
