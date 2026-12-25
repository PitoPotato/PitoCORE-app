package dev.pito.pitocore

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.MatrixCursor
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.FileNotFoundException
import java.io.IOException
import java.util.UUID

/** Stream the most recent filtered excerpt without putting a file on disk. */
class LogExcerpt : ContentProvider() {
    companion object {
        @Volatile private var current: Pair<Uri, ByteArray>? = null

        fun offer(context: Context, text: String): Uri {
            val uri = Uri.parse("content://${context.packageName}.logs/${UUID.randomUUID()}/logs.txt")
            current = uri to text.toByteArray()
            Handler(Looper.getMainLooper()).postDelayed({
                if (current?.first == uri) current = null
            }, 300000)
            return uri
        }
    }

    private fun data(uri: Uri) = current?.takeIf { it.first == uri }?.second ?: throw FileNotFoundException()
    override fun onCreate() = true
    override fun getType(uri: Uri) = "text/plain"

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw FileNotFoundException()
        return openPipeHelper(uri, "text/plain", null, data(uri)) { pipe, _, _, _, bytes ->
            try {
                ParcelFileDescriptor.AutoCloseOutputStream(pipe).use { it.write(bytes) }
            } catch (_: IOException) { /* The recipient closed its end. */ }
        }
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
                       selectionArgs: Array<out String>?, sortOrder: String?): MatrixCursor {
        val size = data(uri).size
        val columns = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        return MatrixCursor(columns).apply {
            addRow(columns.map { when (it) {
                OpenableColumns.DISPLAY_NAME -> "logs.txt"
                OpenableColumns.SIZE -> size
                else -> null
            } })
        }
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, args: Array<out String>?) = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, args: Array<out String>?) = 0
}
