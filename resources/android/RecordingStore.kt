package dev.firstlightui.chunkedrecorder

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal class RecorderError(val code: String) : Exception(code)

internal data class Recording(
    val id: String, val url: String, val headers: Map<String, String>, val slice: Int,
    val token: String = UUID.randomUUID().toString(),
    val state: String = "recording", val reason: String = "",
    val elapsed: Long = 0, val total: Int = 0, val uploaded: Int = 0, val failed: Int = 0,
    val needsCredentials: Boolean = false,
    val uploadStatus: Int = 0,
) {
    val terminal get() = uploadStatus != 0 && !needsCredentials

    fun snapshot(ms: Long = elapsed, level: Double = 0.0): Map<String, Any> = mapOf(
        "id" to id, "state" to state, "reason" to reason, "elapsedMs" to ms,
        "level" to level, "total" to total, "uploaded" to uploaded, "failed" to failed,
        "needsCredentials" to needsCredentials, "uploadStatus" to uploadStatus,
    )

    fun encode(): ByteArray = JSONObject(snapshot()).put("url", url).put("headers", JSONObject(headers))
        .put("slice", slice).toString().toByteArray()

    companion object {
        fun decode(token: String, bytes: ByteArray): Recording = with(JSONObject(bytes.decodeToString())) {
            val headers = getJSONObject("headers")
            Recording(getString("id"), getString("url"), headers.keys().asSequence().associateWith { headers.getString(it) },
                getInt("slice"), token, getString("state"), getString("reason"), getLong("elapsedMs"),
                getInt("total"), getInt("uploaded"), getInt("failed"), getBoolean("needsCredentials"), optInt("uploadStatus"))
        }
    }
}

private const val ALIAS = "dev.firstlightui.chunkedrecorder.v1"

private fun spoolKey(): SecretKey {
    val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    return store.getKey(ALIAS, null) as? SecretKey ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
        init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256).build())
        generateKey()
    }
}

// All callers hold the recorder lock. Only random generation tokens and sequence numbers are indexed.
internal class RecordingStore(context: Context, private val key: SecretKey = spoolKey()) {
    private val db = SQLiteDatabase.openOrCreateDatabase(File(context.noBackupFilesDir, "firstlight-recorder.db"), null)
    val records = mutableMapOf<String, Recording>()

    init {
        db.execSQL("CREATE TABLE IF NOT EXISTS spool(token TEXT, n INTEGER, data BLOB, PRIMARY KEY(token,n))")
        db.rawQuery("PRAGMA secure_delete=ON", null).use { it.moveToFirst() }
        db.rawQuery("SELECT token,data FROM spool WHERE n=-1", null).use { rows ->
            while (rows.moveToNext()) {
                val token = rows.getString(0)
                records[token] = Recording.decode(token, open(token, -1, rows.getBlob(1)))
            }
        }
        records.values.filter { it.state == "recording" }.forEach {
            save(if (it.terminal) it.copy(state = "stopped") else it.copy(state = "paused", reason = "process_restart"))
        }
    }

    private fun open(token: String, n: Int, bytes: ByteArray): ByteArray = Cipher.getInstance("AES/GCM/NoPadding").run {
        init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, 12))
        updateAAD("$token:$n".toByteArray())
        doFinal(bytes, 12, bytes.size - 12)
    }

    private fun put(token: String, n: Int, bytes: ByteArray) {
        val sealed = Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.ENCRYPT_MODE, key)
            updateAAD("$token:$n".toByteArray())
            iv + doFinal(bytes)
        }
        db.execSQL("INSERT OR REPLACE INTO spool VALUES(?,?,?)", arrayOf(token, n, sealed))
    }

    fun next(r: Recording): ByteArray = db.rawQuery("SELECT data FROM spool WHERE token=? AND n=?",
        arrayOf(r.token, r.uploaded.toString())).use {
        check(it.moveToFirst())
        open(r.token, r.uploaded, it.getBlob(0))
    }

    // Commit the counters and the corresponding insert/ack together, even across process death.
    fun save(record: Recording, audio: ByteArray? = null): Recording {
        val r = if (record.state == "stopped" && record.total == record.uploaded)
            record.copy(headers = emptyMap(), url = "") else record
        db.beginTransaction()
        try {
            if (audio != null) put(r.token, r.total - 1, audio)
            put(r.token, -1, r.encode())
            val removeBefore = if (r.uploadStatus == 409) r.uploaded + 1 else r.uploaded
            db.execSQL("DELETE FROM spool WHERE token=? AND n>=0 AND n<?", arrayOf<Any>(r.token, removeBefore))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        records[r.token] = r
        return r
    }

    fun remove(token: String) {
        db.delete("spool", "token=?", arrayOf(token))
        records.remove(token)
    }

    fun close() = db.close()

    companion object {
        fun wipe(context: Context) {
            try {
                KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(ALIAS)
            } finally {
                val file = File(context.noBackupFilesDir, "firstlight-recorder.db")
                if (file.exists()) check(SQLiteDatabase.deleteDatabase(file))
            }
        }
    }
}
