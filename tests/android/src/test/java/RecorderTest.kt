package dev.firstlightui.chunkedrecorder

import android.app.Activity
import android.database.sqlite.SQLiteDatabase
import android.media.AudioManager
import androidx.work.ListenableWorker.Result
import androidx.work.testing.TestWorkerBuilder
import androidx.work.testing.WorkManagerTestInitHelper
import okhttp3.*
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.util.concurrent.Executor
import javax.crypto.KeyGenerator

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [29])
class RecorderTest {
    private val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
    private val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    private val url = "https://audio.example.invalid/prefix/{n}"
    private val auth = mapOf("Authorization" to "Bearer synthetic-only")
    private val r = Recording("synthetic-id", url, auth, 5000)
    private val file = File(activity.noBackupFilesDir, "firstlight-recorder.db")
    private var db = RecordingStore(activity, key)
    private val field = Recorder::class.java.getDeclaredField("database").apply { isAccessible = true }

    @Before fun installTestKeyStore() { field.set(null, db) }
    @After fun close() {
        field.set(null, null)
        db.close()
        SQLiteDatabase.deleteDatabase(file)
    }

    @Test fun encryptedRecoveryAndAtomicAcknowledgement() {
        val first = "fake audio number one".toByteArray()
        val second = "fake audio number two".toByteArray()
        db.save(r.copy(total = 1, elapsed = 5000), first)
        db.save(r.copy(total = 2, elapsed = 5400), second)
        db.close()
        val bytes = file.readBytes().decodeToString()
        listOf("synthetic-only", "audio.example", "fake audio", r.id).forEach { assertFalse(bytes.contains(it)) }
        db = RecordingStore(activity, key)
        val paused = db.records.getValue(r.token)
        assertEquals("paused", paused.state)
        assertEquals("process_restart", paused.reason)
        assertEquals(5400L, paused.elapsed)
        assertEquals(auth, paused.headers)
        assertArrayEquals(first, db.next(paused))
        val ack = db.save(paused.copy(uploaded = 1))
        assertArrayEquals(second, db.next(ack))
        assertThrows(IllegalStateException::class.java) { db.next(paused) }
        val complete = db.save(ack.copy(state = "stopped", uploaded = 2))
        assertTrue(complete.headers.isEmpty() && complete.url.isEmpty())
        db.remove(r.token)
        assertTrue(db.records.isEmpty())
    }

    @Test fun swappedAudioIsRejected() {
        db.save(r.copy(total = 1), byteArrayOf(1))
        db.save(r.copy(total = 2), byteArrayOf(2))
        SQLiteDatabase.openOrCreateDatabase(file, null).use {
            it.execSQL("UPDATE spool SET data=(SELECT data FROM spool WHERE n=1) WHERE n=0")
        }
        assertThrows(java.security.GeneralSecurityException::class.java) { db.next(r) }
    }

    @Test fun bridgeValidationAndPermissionNeverExposeSecrets() {
        val valid = mapOf("id" to r.id, "url" to url, "headers" to JSONObject(auth))
        assertEquals(5000, options(r.id, valid).slice)
        for (ms in listOf(1000, 60000)) assertEquals(ms, options(r.id, valid + ("timesliceMs" to ms)).slice)
        val start = ChunkedRecorderFunctions.Start(activity)
        for (change in listOf("id" to "../test", "url" to "http://a.test/{n}", "url" to "https://user@a.test/{n}",
            "url" to "https://a.test/?a=/{n}", "url" to "https://a.test/0", "timesliceMs" to 999,
            "timesliceMs" to 60001, "headers" to mapOf("Host" to "evil"), "headers" to mapOf("X" to "a\nb"))) {
            val response = start.execute(valid + change)
            assertEquals("INVALID_ARGUMENT", response["code"])
            assertFalse(response.toString().contains("synthetic-only"))
        }
        assertEquals("PERMISSION_PENDING", start.execute(valid)["code"])
        assertTrue(db.records.isEmpty())
    }

    @Test fun pauseRequiresExplicitResumeAndExcludesOtherRecordings() {
        val id = mapOf("id" to r.id)
        db.save(r.copy(state = "paused", reason = "interruption"))
        assertEquals("BUSY", ChunkedRecorderFunctions.Start(activity).execute(mapOf("id" to "other", "url" to url))["code"])
        assertEquals("interruption", ChunkedRecorderFunctions.Status(activity).execute(id)["reason"])
        assertEquals("INVALID_ARGUMENT", ChunkedRecorderFunctions.Retry(activity).execute(id + ("url" to "https://other.test/{n}"))["code"])
        assertEquals("stopped", ChunkedRecorderFunctions.Stop(activity).execute(id)["state"])
        assertEquals("INVALID_STATE", ChunkedRecorderFunctions.Resume(activity).execute(id)["code"])
        assertNull(interruption(AudioManager.MODE_NORMAL, false, false, null, 5))
        assertEquals("route_changed", interruption(0, false, false, 5, 7))
        assertEquals("mic_lost", interruption(0, false, true, 5, 5))
        assertEquals("interruption", interruption(AudioManager.MODE_IN_CALL, false, true, 5, null))
    }

    private fun worker() = TestWorkerBuilder<UploadWorker>(activity.applicationContext, Executor { it.run() }).build()

    @Test fun stopDuringPutCountsEachCommittedSequenceOnceAndPersistsTheBlockedHead() {
        val id = mapOf("id" to r.id)
        val stop = ChunkedRecorderFunctions.Stop(activity)
        for (code in listOf(401, 403, 404, 409, 413, 422, 200, 202, 307, 408, 425, 429, 500, 503, 599)) {
            db.save(r.copy(total = 2, uploaded = 1, state = "paused"), byteArrayOf(8))
            db.save(r.copy(total = 3, uploaded = 1, state = "paused"), byteArrayOf(9))
            val client = Uploads.client.newBuilder().addInterceptor { chain ->
                assertEquals("/prefix/1", chain.request().url.encodedPath)
                val result = stop.execute(id)
                assertEquals("stopped", result["state"])
                assertEquals(3, result["total"])
                assertEquals(1, result["uploaded"])
                Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(code)
                    .message("synthetic").body(byteArrayOf().toResponseBody()).build()
            }.build()
            val backoff = code in listOf(429, 500, 503, 599)
            assertEquals(if (backoff) Result.retry() else Result.success(), worker().drain(r.token, client))
            db.close()
            db = RecordingStore(activity, key)
            field.set(null, db)
            val saved = db.records.getValue(r.token)
            assertEquals(3, stop.execute(id)["total"])
            assertEquals(1, saved.uploaded)
            assertEquals(if (backoff) 0 else code, saved.uploadStatus)
            assertEquals(if (backoff) 0 else 1, saved.failed)
            assertEquals(code == 401 || code == 403, saved.needsCredentials)
            if (code == 409) assertThrows(IllegalStateException::class.java) { db.next(saved) }
            else assertArrayEquals(byteArrayOf(8), db.next(saved))
            assertArrayEquals(byteArrayOf(9), db.next(saved.copy(uploaded = 2)))
            if (saved.terminal) {
                assertEquals("INVALID_STATE", ChunkedRecorderFunctions.Retry(activity).execute(id + ("url" to url))["code"])
            }
            db.remove(r.token)
        }
    }

    @Test fun cancelDuringPutCannotAcknowledgeAReusedId() {
        WorkManagerTestInitHelper.initializeTestWorkManager(activity.applicationContext)
        db.save(r.copy(total = 1), byteArrayOf(1))
        val replacement = Recording(r.id, url, auth, 5000, total = 1)
        val client = Uploads.client.newBuilder().addInterceptor { chain ->
            assertEquals(true, ChunkedRecorderFunctions.Cancel(activity).execute(mapOf("id" to r.id))["ok"])
            assertTrue(chain.call().isCanceled())
            db.save(replacement, byteArrayOf(2))
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200)
                .message("late").body(byteArrayOf().toResponseBody()).build()
        }.build()
        assertEquals(Result.success(), worker().drain(r.token, client))
        assertEquals(listOf(replacement), db.records.values.toList())
        assertArrayEquals(byteArrayOf(2), db.next(replacement))
    }

    @Test fun wipeDeletesAllSpoolsEvenWhenAndroidKeystoreIsUnavailable() {
        WorkManagerTestInitHelper.initializeTestWorkManager(activity.applicationContext)
        db.save(r.copy(total = 1), byteArrayOf(1))
        db.save(Recording("another", url, auth, 5000, total = 1), byteArrayOf(2))
        assertTrue(file.exists())
        // Robolectric has no AndroidKeyStore provider. Surface that error but still erase the file.
        assertEquals("STORAGE_ERROR", ChunkedRecorderFunctions.Wipe(activity).execute(emptyMap())["code"])
        assertFalse(file.exists())
        assertNull(field.get(null))
    }

    @Test fun orderedPutRetriesTheSameBytesAndBlocksOnPermanentFailure() {
        db.save(r.copy(total = 1), byteArrayOf(8))
        db.save(r.copy(total = 2), byteArrayOf(9))
        val codes = ArrayDeque(listOf(503, 201, 401, 204))
        val seen = mutableListOf<String>()
        val client = Uploads.client.newBuilder().addInterceptor { chain ->
            val request = chain.request()
            val body = Buffer().also { request.body!!.writeTo(it) }
            assertEquals("PUT", request.method)
            assertEquals("audio/aac", request.body!!.contentType().toString())
            assertEquals(if (codes.size == 1) "new" else "Bearer synthetic-only", request.header("Authorization"))
            seen += "${request.url.encodedPath}:${body.readByte()}"
            Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(codes.removeFirst())
                .message("synthetic").body(byteArrayOf().toResponseBody()).build()
        }.build()
        assertFalse(client.followRedirects || client.followSslRedirects)
        assertSame(CookieJar.NO_COOKIES, client.cookieJar)
        assertEquals(Result.retry(), worker().drain(r.token, client))
        assertEquals(Result.success(), worker().drain(r.token, client))
        val failed = db.records.getValue(r.token)
        assertEquals(1, failed.uploaded)
        assertEquals(1, failed.failed)
        assertTrue(failed.headers.isEmpty())
        db.close()
        db = RecordingStore(activity, key)
        field.set(null, db)
        val id = mapOf("id" to r.id)
        assertEquals(true, ChunkedRecorderFunctions.Status(activity).execute(id)["needsCredentials"])
        assertEquals(Result.success(), worker().drain(r.token, client))
        WorkManagerTestInitHelper.initializeTestWorkManager(activity.applicationContext)
        val refreshed = ChunkedRecorderFunctions.Retry(activity).execute(id + mapOf("url" to url, "headers" to mapOf("Authorization" to "new")))
        assertEquals(false, refreshed["needsCredentials"])
        assertEquals(Result.success(), worker().drain(r.token, client))
        assertEquals(2, db.records.getValue(r.token).uploaded)
        assertEquals(listOf("/prefix/0:8", "/prefix/0:8", "/prefix/1:9", "/prefix/1:9"), seen)
    }
}

class FramingTest {
    @Test fun boundariesDoNotDriftAndTheTailIsFlushedOnlyOnce() {
        val output = mutableListOf<Pair<ByteArray, Long>>()
        val chunks = AdtsSegments(5000) { bytes, ms -> output.add(bytes to ms) }
        repeat(320) { chunks.append(ByteArray(256), (it + 1) * 32L) }
        chunks.flush(10240)
        chunks.flush(10240)
        assertEquals(listOf(5024L, 10016L, 10240L), output.map { it.second })
        assertEquals(listOf(157, 156, 7), output.map { it.first.size / 263 })
        output.forEach { (bytes, _) ->
            assertEquals("fff1544020fffc", bytes.take(7).joinToString("") { "%02x".format(it) })
        }
    }
}
