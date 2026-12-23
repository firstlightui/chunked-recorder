package dev.firstlightui.chunkedrecorder

import android.content.Context
import androidx.work.*
import okhttp3.Call
import okhttp3.CookieJar
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.util.concurrent.TimeUnit

internal object Uploads {
    const val TAG = "dev.firstlightui.chunkedrecorder.upload"
    val calls = mutableMapOf<String, Call>()
    val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
        .cookieJar(CookieJar.NO_COOKIES).retryOnConnectionFailure(false)
        .callTimeout(45, TimeUnit.SECONDS).build()

    fun request(r: Recording, bytes: ByteArray): Request = Request.Builder()
        .url(r.url.removeSuffix("{n}") + r.uploaded)
        .apply { r.headers.forEach { (name, value) -> header(name, value) } }
        .put(bytes.toRequestBody("audio/aac".toMediaType())).build()

    fun schedule(context: Context, token: String, policy: ExistingWorkPolicy) {
        val work = OneTimeWorkRequestBuilder<UploadWorker>()
            .setInputData(workDataOf("token" to token)).addTag(TAG)
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 15, TimeUnit.SECONDS).build()
        WorkManager.getInstance(context).enqueueUniqueWork("$TAG.$token", policy, work)
    }

    fun cancel(context: Context, token: String) {
        calls.remove(token)?.cancel()
        WorkManager.getInstance(context).cancelUniqueWork("$TAG.$token")
    }

    fun transient(code: Int) = code == 0 || code == 429 || code in 500..599
}

class UploadWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    @Volatile private var active: Call? = null

    override fun onStopped() { active?.cancel() }

    override fun doWork(): Result {
        val token = inputData.getString("token") ?: return Result.failure()
        return try {
            drain(token, Uploads.client)
        } catch (_: Exception) {
            // The keystore or storage may be temporarily unavailable. Never report request details.
            Result.retry()
        }
    }

    internal fun drain(token: String, client: OkHttpClient): Result {
        while (!isStopped) {
            val (call, audio) = synchronized(Recorder) {
                val store = Recorder.store(applicationContext)
                val r = store.records[token] ?: return Result.success()
                if (r.failed != 0 || r.uploaded == r.total) return Result.success()
                if (token in Uploads.calls) return Result.retry()
                val bytes = try { store.next(r) } catch (_: Exception) {
                    Recorder.emit(store.save(r.copy(failed = 1)))
                    return Result.success()
                }
                client.newCall(Uploads.request(r, bytes)).also {
                    active = it
                    Uploads.calls[token] = it
                    if (isStopped) it.cancel()
                } to bytes
            }
            val code = try {
                call.execute().use { if (it.header("Location") != null) 302 else it.code }
            } catch (_: IOException) {
                0
            } catch (_: Exception) {
                400
            } finally {
                active = null
                audio.fill(0)
            }
            synchronized(Recorder) {
                // Cancel, wipe and credential replacement invalidate ownership before cancelling I/O.
                if (!Uploads.calls.remove(token, call)) return Result.success()
                if (isStopped) return Result.retry()
                val store = Recorder.store(applicationContext)
                val r = store.records[token] ?: return Result.success()
                when {
                    code == 201 || code == 204 -> Recorder.emit(store.save(r.copy(uploaded = r.uploaded + 1)))
                    Uploads.transient(code) -> return Result.retry()
                    code == 401 || code == 403 -> {
                        Recorder.emit(store.save(r.copy(failed = 1, needsCredentials = true, headers = emptyMap(), uploadStatus = code)))
                        return Result.success()
                    }
                    else -> {
                        val capture = Recorder.current?.takeIf { it.record.token == token }
                        val blocked = store.save(r.copy(failed = 1, uploadStatus = code, headers = emptyMap(),
                            state = if (capture == null) "stopped" else r.state))
                        capture?.interrupt("stop")
                        Recorder.emit(blocked)
                        return Result.success()
                    }
                }
            }
        }
        return Result.retry()
    }
}
