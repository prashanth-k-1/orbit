package app.orbit

import android.content.ContentUris
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.provider.MediaStore
import android.util.Base64
import android.util.Size
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream

/** Lets the Mac browse the phone's photos, videos and downloads, and copy them over. */
object Gallery {
    private val sources = mapOf(
        "photos" to MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
        "videos" to MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
        "files" to MediaStore.Downloads.EXTERNAL_CONTENT_URI,
        "all" to MediaStore.Files.getContentUri("external"),
    )
    /** "all" = photos and videos together (MediaStore's files table, images + videos only). */
    private const val ALL_SELECTION = "${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (${MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE}, ${MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO})"

    /** Newest items of one kind (photos / videos / files), optionally one album. */
    fun list(ctx: Context, kind: String, album: String?, page: Int): JSONObject {
        val base = sources[kind] ?: sources.getValue("photos")
        val items = JSONArray()
        val albums = LinkedHashMap<String, Int>()
        val per = 60
        runCatching {
            ctx.contentResolver.query(
                base,
                arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.SIZE,
                    MediaStore.MediaColumns.DATE_MODIFIED, MediaStore.MediaColumns.BUCKET_DISPLAY_NAME,
                    MediaStore.MediaColumns.MIME_TYPE),
                if (kind == "all") ALL_SELECTION else null, null, "${MediaStore.MediaColumns.DATE_MODIFIED} DESC"
            )?.use { c ->
                var index = 0
                while (c.moveToNext()) {
                    val bucket = c.getString(4) ?: "Other"
                    albums[bucket] = (albums[bucket] ?: 0) + 1
                    if (album != null && album != bucket) continue
                    if (index++ < page * per || items.length() >= per) continue
                    items.put(JSONObject()
                        .put("id", c.getLong(0))
                        .put("name", c.getString(1) ?: "file")
                        .put("size", c.getLong(2))
                        .put("date", c.getLong(3) * 1000)
                        .put("mime", c.getString(5) ?: ""))
                }
            }
        }.onFailure { OrbitLink.diag("gallery list: $it") }
        val albumList = JSONArray()
        if (kind != "files") albums.entries.sortedByDescending { it.value }.take(30)
            .forEach { albumList.put(JSONObject().put("name", it.key).put("count", it.value)) }
        return JSONObject().put("t", "gallery_list").put("kind", kind).put("album", album ?: "")
            .put("page", page).put("items", items).put("albums", albumList).put("total", albums.values.sum())
            .put("allowed", Screenshots.hasPermission(ctx))
    }

    /** Small JPEG previews for the grid (a few per message). */
    fun thumbs(ctx: Context, kind: String, ids: List<Long>): List<JSONObject> {
        if (sources[kind] == null) return emptyList()
        val out = ArrayList<JSONObject>()
        var batch = JSONObject()
        for (id in ids) {
            val uri = uri(ctx, kind, id) ?: continue
            val bmp: Bitmap = runCatching { ctx.contentResolver.loadThumbnail(uri, Size(360, 360), null) }.getOrNull()
                ?: continue
            val bytes = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.JPEG, 80, bytes)
            batch.put(id.toString(), Base64.encodeToString(bytes.toByteArray(), Base64.NO_WRAP))
            if (batch.length() >= 6) {
                out.add(JSONObject().put("t", "gallery_thumbs").put("kind", kind).put("thumbs", batch)); batch = JSONObject()
            }
        }
        if (batch.length() > 0) out.add(JSONObject().put("t", "gallery_thumbs").put("kind", kind).put("thumbs", batch))
        return out
    }

    /** The item's own content URI. For "all" it's the image or video URI (same id), so thumbnails and copies work. */
    fun uri(ctx: Context, kind: String, id: Long): Uri? {
        if (kind != "all") return sources[kind]?.let { ContentUris.withAppendedId(it, id) }
        val mime = runCatching {
            ctx.contentResolver.query(ContentUris.withAppendedId(sources.getValue("all"), id),
                arrayOf(MediaStore.MediaColumns.MIME_TYPE), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
        }.getOrNull() ?: return null
        val base = if (mime.startsWith("video")) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        return ContentUris.withAppendedId(base, id)
    }
}
