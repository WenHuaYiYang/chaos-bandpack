package com.chaos.chaosconnect

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.Locale
import java.util.concurrent.Executor

/** 保存目标的权限绑定在 SAF URI 上，文件通过 ContentResolver 写入。 */
internal class DocumentExports(
    private val activity: Activity,
    messenger: BinaryMessenger,
    private val io: Executor,
) {
    private val channel = MethodChannel(messenger, "com.chaos.chaosconnect/documents")
    private val resolver = activity.contentResolver
    private var picker: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "pickDirectory" -> pick(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), PICK_TREE, result)
                "pickFile" -> {
                    val name = call.argument<String>("name").orEmpty()
                    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = mimeType(name)
                        putExtra(Intent.EXTRA_TITLE, name)
                    }
                    pick(intent, PICK_FILE, result)
                }
                "cachePath" -> result.success(activity.cacheDir.absolutePath)
                "createDirectory" -> perform(result) {
                    create(
                        Uri.parse(call.argument<String>("uri")!!),
                        DocumentsContract.Document.MIME_TYPE_DIR,
                        call.argument<String>("name")!!,
                    ).toString()
                }
                "writeDocument" -> perform(result) {
                    val source = File(call.argument<String>("source")!!).canonicalFile
                    val cache = activity.cacheDir.canonicalFile
                    require(source.path.startsWith(cache.path + File.separator) && source.isFile)
                    write(Uri.parse(call.argument<String>("uri")!!), call.argument<String>("name"), source)
                    null
                }
                "deleteDocument" -> perform(result) {
                    DocumentsContract.deleteDocument(resolver, Uri.parse(call.argument<String>("uri")!!))
                    null
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun pick(intent: Intent, requestCode: Int, result: MethodChannel.Result) {
        if (picker != null) {
            result.error("busy", "文件选择器已打开。", null)
            return
        }
        picker = result
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        try {
            activity.startActivityForResult(intent, requestCode)
        } catch (_: Exception) {
            picker = null
            result.error("picker", "无法打开安卓文件选择器。", null)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK_TREE && requestCode != PICK_FILE) return false
        val result = picker ?: return true
        picker = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return true
        }
        try {
            val document = if (requestCode == PICK_TREE) {
                DocumentsContract.buildDocumentUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
            } else uri
            result.success(document.toString())
        } catch (_: IllegalArgumentException) {
            result.error("picker", "安卓没有返回有效的保存位置。", null)
        }
        return true
    }

    private fun perform(result: MethodChannel.Result, operation: () -> Any?) {
        io.execute {
            try {
                result.success(operation())
            } catch (_: SecurityException) {
                result.error("access", "安卓没有授权写入所选位置，请重新选择保存位置。", null)
            } catch (e: Exception) {
                result.error("storage", "无法写入所选位置。", e.localizedMessage)
            }
        }
    }

    private fun create(parent: Uri, mime: String, name: String): Uri =
        DocumentsContract.createDocument(resolver, parent, mime, name)
            ?: throw IOException("无法创建文件或文件夹 $name")

    private fun write(target: Uri, name: String?, source: File) {
        val uri = if (name == null) target else create(target, mimeType(name), name)
        try {
            val output = resolver.openOutputStream(uri, "w") ?: throw IOException("无法打开保存目标")
            output.use { out -> source.inputStream().use { it.copyTo(out) } }
        } catch (e: Exception) {
            if (name != null) runCatching { DocumentsContract.deleteDocument(resolver, uri) }
            throw e
        }
    }

    fun close() {
        channel.setMethodCallHandler(null)
        picker?.success(null)
        picker = null
    }

    private fun mimeType(name: String): String {
        val extension = name.substringAfterLast('.', "").lowercase(Locale.ROOT)
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: "application/octet-stream"
    }

    private companion object {
        const val PICK_TREE = 0x5341
        const val PICK_FILE = 0x5342
    }
}
