package dev.firstlightui.chunkedrecorder

import android.annotation.SuppressLint
import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.*
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs

class RecorderService : Service() {
    private var session: Capture? = null
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val capture = synchronized(Recorder) {
            Recorder.current?.takeIf { it.instance == intent?.getStringExtra("instance") }
        }
        if (capture == null) {
            if (session == null || session?.finished == true) stopSelf(startId)
            return START_NOT_STICKY
        }
        session = capture
        try {
            val channel = "dev.firstlightui.chunkedrecorder"
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(channel, "Audio recording", NotificationManager.IMPORTANCE_LOW))
            val notification = Notification.Builder(this, channel)
                .setContentTitle("Recording audio").setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setOngoing(true).setVisibility(Notification.VISIBILITY_PRIVATE)
            packageManager.getLaunchIntentForPackage(packageName)?.let {
                notification.setContentIntent(PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE))
            }
            if (Build.VERSION.SDK_INT >= 30) {
                startForeground(0x464c43, notification.build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(0x464c43, notification.build())
            }
            capture.begin { stopSelf(startId) }
        } catch (_: Exception) {
            capture.failStart()
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        session?.interrupt("interruption")
        super.onDestroy()
    }
}

internal fun interruption(mode: Int, muted: Boolean, silenced: Boolean, previous: Int?, route: Int?): String? = when {
    mode == AudioManager.MODE_IN_CALL || mode == AudioManager.MODE_IN_COMMUNICATION || mode == AudioManager.MODE_RINGTONE -> "interruption"
    muted || silenced -> "mic_lost"
    previous != null && previous != route -> "route_changed"
    else -> null
}

internal class Capture(private val context: Context, val record: Recording) {
    val instance = UUID.randomUUID().toString()
    private val reason = AtomicReference<String?>()
    private var thread: Thread? = null
    @Volatile var finished = false
        private set
    @Volatile var elapsed = record.elapsed
        private set
    @Volatile var level = 0.0
        private set

    fun interrupt(why: String) { reason.compareAndSet(null, why) }

    fun failStart() = synchronized(Recorder) {
        if (Recorder.current === this) Recorder.ended(context, this, "capture_error")
        finished = true
    }

    fun begin(done: () -> Unit) = synchronized(Recorder) {
        if (Recorder.current !== this) return@synchronized done()
        thread = Thread({
            val wake = context.getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Firstlight:ChunkedRecorder")
            try {
                wake.acquire()
                capture()
            } catch (_: RecorderError) {
                reason.set("storage_error")
            } catch (_: SecurityException) {
                reason.set("mic_lost")
            } catch (_: Exception) {
                reason.set("capture_error")
            } finally {
                if (wake.isHeld) wake.release()
                synchronized(Recorder) {
                    if (Recorder.current === this) Recorder.ended(context, this, reason.get() ?: "capture_error")
                    finished = true
                }
                done()
            }
        }, "Firstlight-AAC").apply { start() }
    }

    // Never hold the store lock while waiting for the encoder's final partial segment.
    fun finish(why: String) {
        synchronized(Recorder) {
            if (Recorder.current !== this) return
            interrupt(why)
            if (thread == null) {
                Recorder.ended(context, this, why)
                finished = true
            }
        }
        awaitRelease()
    }

    fun awaitRelease() {
        val running = synchronized(Recorder) { thread } ?: return
        running.join(3500)
        if (running.isAlive) throw RecorderError("CAPTURE_ERROR")
    }

    @SuppressLint("MissingPermission")
    private fun capture() {
        val audio = context.getSystemService(AudioManager::class.java)
        val format = AudioFormat.Builder().setSampleRate(RATE).setChannelMask(AudioFormat.CHANNEL_IN_MONO)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build()
        val mic = AudioRecord.Builder().setAudioSource(MediaRecorder.AudioSource.MIC).setAudioFormat(format)
            .setBufferSizeInBytes(maxOf(RATE * 2, AudioRecord.getMinBufferSize(RATE, format.channelMask, format.encoding))).build()
        val chunks = AdtsSegments(record.slice) { bytes, ms ->
            try { Recorder.segment(context, this, bytes, record.elapsed + ms) } finally { bytes.fill(0) }
        }
        try {
            Aac(chunks).use { encoder ->
                encoder.start()
                if (reason.get() != null) return
                mic.startRecording()
                var route = mic.routedDevice?.id
                val pcm = ShortArray(1024)
                var lastEvent = 0L
                var lastRead = SystemClock.elapsedRealtime()
                while (reason.get() == null) {
                    val currentRoute = mic.routedDevice?.id
                    val why = try {
                        interruption(audio.mode, audio.isMicrophoneMute,
                            mic.activeRecordingConfiguration?.isClientSilenced == true, route, currentRoute)
                    } catch (_: SecurityException) { "mic_lost" }
                    if (why != null) { interrupt(why); break }
                    route = currentRoute
                    val count = try {
                        mic.read(pcm, 0, pcm.size, AudioRecord.READ_NON_BLOCKING)
                    } catch (_: SecurityException) { AudioRecord.ERROR_INVALID_OPERATION }
                    val now = SystemClock.elapsedRealtime()
                    if (count < 0 || now - lastRead > 1500 || mic.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                        interrupt("mic_lost")
                        break
                    }
                    if (count == 0) { SystemClock.sleep(12); continue }
                    lastRead = now
                    encoder.write(pcm, count)
                    elapsed = record.elapsed + encoder.ms
                    level = (0 until count).maxOf { abs(pcm[it].toInt()) } / 32768.0
                    if (now - lastEvent >= 250) {
                        Recorder.meter(this)
                        lastEvent = now
                    }
                }
                runCatching { mic.stop() }
                if (reason.get() != "cancel" && encoder.ms > 0) {
                    encoder.write(pcm, 0)
                    chunks.flush(encoder.ms)
                }
            }
        } finally {
            mic.release()
        }
    }
}
