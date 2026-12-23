package dev.firstlightui.chunkedrecorder

import android.Manifest.permission.RECORD_AUDIO
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager.PERMISSION_GRANTED
import android.os.Handler
import android.os.Looper
import androidx.work.ExistingWorkPolicy
import androidx.work.WorkManager
import com.nativephp.mobile.bridge.BridgeFunction
import com.nativephp.mobile.bridge.BridgeResponse
import com.nativephp.mobile.ui.nativerender.NativeElementBridge
import org.json.JSONArray
import org.json.JSONObject
import java.net.URI

object ChunkedRecorderFunctions {
    class Start(activity: Activity) : Action(activity, "start")
    class Pause(activity: Activity) : Action(activity, "pause")
    class Resume(activity: Activity) : Action(activity, "resume")
    class Stop(activity: Activity) : Action(activity, "stop")
    class Status(activity: Activity) : Action(activity, "status")
    class Retry(activity: Activity) : Action(activity, "retry")
    class Cancel(activity: Activity) : Action(activity, "cancel")
    class Wipe(activity: Activity) : Action(activity, "wipe")

    abstract class Action(private val activity: Activity, private val action: String) : BridgeFunction {
        override fun execute(parameters: Map<String, Any>): Map<String, Any> = try {
            BridgeResponse.success(Recorder.command(activity, action, parameters))
        } catch (e: RecorderError) {
            BridgeResponse.error(e.code, e.code)
        } catch (_: Exception) {
            BridgeResponse.error("STORAGE_ERROR", "STORAGE_ERROR")
        }
    }
}

private fun invalid(): Nothing = throw RecorderError("INVALID_ARGUMENT")
private val idPattern = Regex("[A-Za-z0-9_-]{1,128}")
private val headerPattern = Regex("[!#$%&'*+.^_`|~0-9A-Za-z-]+")
private val reserved = setOf("host", "connection", "transfer-encoding", "content-length", "content-type",
    "cookie", "cookie2", "proxy-authorization", "upgrade", "expect", "trailer", "te")

internal fun options(id: String, p: Map<String, Any>): Recording {
    val url = p["url"] as? String ?: invalid()
    if (!url.endsWith("/{n}")) invalid()
    val uri = runCatching { URI(url.dropLast(3) + "0") }.getOrNull() ?: invalid()
    if (uri.scheme != "https" || uri.host == null || uri.userInfo != null || uri.rawQuery != null ||
        uri.rawFragment != null || uri.port !in -1..65535 || uri.port == 0) invalid()
    val slice = p["timesliceMs"] ?: 5000
    if (slice !is Number || slice.toDouble() != slice.toInt().toDouble() || slice.toInt() !in 1000..60000) invalid()
    val values = when (val h = p["headers"]) {
        null -> emptyMap<String, String>()
        is JSONObject -> h.keys().asSequence().associateWith { h.get(it) }
        is Map<*, *> -> h
        is JSONArray -> if (h.length() == 0) emptyMap<String, String>() else invalid()
        else -> invalid()
    }
    val seen = mutableSetOf<String>()
    val headers = values.entries.associate { (name, value) ->
        if (name !is String || !headerPattern.matches(name) || name.lowercase() in reserved ||
            !seen.add(name.lowercase()) || value !is String || value.any { it !in ' '..'~' }) invalid()
        name to value
    }
    return Recording(id, url, headers, slice.toInt())
}

internal object Recorder {
    private val commands = Any()
    private val main = Handler(Looper.getMainLooper())
    private var requestedMic = false
    private var database: RecordingStore? = null
    var current: Capture? = null
        private set

    fun store(context: Context): RecordingStore = database ?: RecordingStore(context).also { db ->
        database = db
        db.records.values.filter { it.uploaded < it.total && it.failed == 0 }.forEach {
            Uploads.schedule(context, it.token, ExistingWorkPolicy.KEEP)
        }
    }

    private fun snapshot(r: Recording): Map<String, Any> {
        val capture = current?.takeIf { it.record.token == r.token } ?: return r.snapshot()
        return r.snapshot(maxOf(r.elapsed, capture.elapsed), capture.level)
    }

    fun emit(r: Recording) {
        val payload = JSONObject(snapshot(r)).toString()
        main.post {
            if (synchronized(this) { database?.records?.containsKey(r.token) == true }) {
                NativeElementBridge.sendNativeEvent("FirstlightUI\\ChunkedRecorder\\Events\\RecordingUpdated", payload)
            }
        }
    }

    @Synchronized fun meter(capture: Capture) {
        if (current === capture) database?.records?.get(capture.record.token)?.let(::emit)
    }

    @Synchronized fun segment(context: Context, capture: Capture, bytes: ByteArray, ms: Long) {
        if (current !== capture) return
        try {
            val db = store(context)
            val r = db.records.getValue(capture.record.token)
            val saved = db.save(r.copy(total = r.total + 1, elapsed = ms), bytes)
            if (r.total == r.uploaded) Uploads.schedule(context, r.token, ExistingWorkPolicy.APPEND_OR_REPLACE)
            emit(saved)
        } catch (_: Exception) {
            throw RecorderError("STORAGE_ERROR")
        }
    }

    fun ended(context: Context, capture: Capture, why: String) {
        current = null
        val db = store(context)
        val r = db.records.getValue(capture.record.token)
        val stopped = why == "stop" || (r.terminal && why != "storage_error" && why != "capture_error")
        val next = if (stopped) r.copy(state = "stopped", reason = "") else r.copy(state = "paused", reason = why)
        val saved = try { db.save(next) } catch (_: Exception) {
            r.copy(state = "paused", reason = "storage_error").also { db.records[r.token] = it }
        }
        emit(saved)
    }

    private fun start(activity: Activity, db: RecordingStore, r: Recording): Map<String, Any> {
        if (activity.checkSelfPermission(RECORD_AUDIO) != PERMISSION_GRANTED) {
            if (activity.isDestroyed || activity.isFinishing ||
                (requestedMic && !activity.shouldShowRequestPermissionRationale(RECORD_AUDIO))) {
                throw RecorderError("PERMISSION_DENIED")
            }
            requestedMic = true
            activity.runOnUiThread {
                if (!activity.isDestroyed && !activity.isFinishing) activity.requestPermissions(arrayOf(RECORD_AUDIO), 0x464c)
            }
            throw RecorderError("PERMISSION_PENDING")
        }
        requestedMic = false
        val context = activity.applicationContext
        db.save(r)
        val capture = Capture(context, r)
        current = capture
        try {
            context.startForegroundService(Intent(context, RecorderService::class.java).putExtra("instance", capture.instance))
                ?: throw RecorderError("CAPTURE_ERROR")
        } catch (_: Exception) {
            capture.failStart()
            throw RecorderError("CAPTURE_ERROR")
        }
        emit(r)
        return snapshot(r)
    }

    fun command(activity: Activity, action: String, p: Map<String, Any>): Map<String, Any> = synchronized(commands) {
        val context = activity.applicationContext
        val id = if (action == "wipe") "" else (p["id"] as? String)?.takeIf(idPattern::matches) ?: invalid()
        val input = if (action == "start" || action == "retry") options(id, p) else null
        val capture = synchronized(this) { current?.takeIf { action == "wipe" || it.record.id == id } }
        if (action == "cancel" || action == "wipe") {
            synchronized(this) {
                if (capture != null && current === capture) {
                    capture.interrupt("cancel")
                    current = null
                }
                if (action == "wipe") {
                    Uploads.calls.values.forEach { it.cancel() }
                    Uploads.calls.clear()
                    WorkManager.getInstance(context).cancelAllWorkByTag(Uploads.TAG)
                    database?.close()
                    database = null
                    RecordingStore.wipe(context)
                } else {
                    val db = store(context)
                    db.records.values.find { it.id == id }?.let {
                        Uploads.cancel(context, it.token)
                        db.remove(it.token)
                    }
                }
            }
            capture?.awaitRelease()
            return mapOf("ok" to true)
        }
        if (action == "pause" || action == "stop") capture?.finish(if (action == "pause") "user" else "stop")
        synchronized(this) {
            val db = store(context)
            val existing = db.records.values.find { it.id == id }
            if (action == "start") {
                if (db.records.values.any { it.state != "stopped" }) throw RecorderError("BUSY")
                if (existing != null) throw RecorderError("INVALID_STATE")
                return start(activity, db, checkNotNull(input))
            }
            val r = existing ?: throw RecorderError("NOT_FOUND")
            when (action) {
                "status" -> snapshot(r)
                "pause" -> if (r.state == "paused") snapshot(r) else throw RecorderError("INVALID_STATE")
                "resume" -> {
                    if (r.state != "paused" || r.terminal) throw RecorderError("INVALID_STATE")
                    start(activity, db, r.copy(state = "recording", reason = ""))
                }
                "stop" -> when {
                    r.state == "stopped" -> snapshot(r)
                    capture != null && r.reason == "storage_error" -> throw RecorderError("STORAGE_ERROR")
                    capture != null && r.reason == "capture_error" -> throw RecorderError("CAPTURE_ERROR")
                    r.state == "paused" -> db.save(r.copy(state = "stopped", reason = "")).also(::emit).snapshot()
                    else -> throw RecorderError("INVALID_STATE")
                }
                "retry" -> {
                    if (r.url.isEmpty() || r.terminal) throw RecorderError("INVALID_STATE")
                    if (r.url != input?.url) invalid()
                    val saved = db.save(r.copy(headers = input.headers, failed = 0, needsCredentials = false, uploadStatus = 0))
                    Uploads.calls.remove(r.token)?.cancel()
                    if (r.uploaded < r.total) Uploads.schedule(context, r.token, ExistingWorkPolicy.REPLACE)
                    emit(saved)
                    snapshot(saved)
                }
                else -> invalid()
            }
        }
    }
}
