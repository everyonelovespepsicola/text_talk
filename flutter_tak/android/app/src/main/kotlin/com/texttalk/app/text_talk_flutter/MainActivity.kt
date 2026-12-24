package com.texttalk.app.text_talk_flutter

import android.app.DownloadManager
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val filesChannel = "com.texttalk.app/files"
    private val torChannel = "com.texttalk.app/tor"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, filesChannel)
            .setMethodCallHandler { call, result ->
                if (call.method == "openInExplorer") {
                    val path = call.argument<String>("path") ?: ""
                    result.success(openFilesExplorer(path))
                } else {
                    result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, torChannel)
            .setMethodCallHandler { call, result ->
                if (call.method == "getNativeLibraryDir") {
                    result.success(applicationInfo.nativeLibraryDir ?: "")
                } else {
                    result.notImplemented()
                }
            }
    }

    private fun openFilesExplorer(filePath: String): Boolean {
        // 1. Try opening Download/TextTalk directly in the system Files app when applicable.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && filePath.contains("Download/TextTalk")) {
            try {
                val docUri: Uri = DocumentsContract.buildDocumentUri(
                    "com.android.externalstorage.documents",
                    "primary:Download/TextTalk"
                )
                val folderIntent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(docUri, DocumentsContract.Document.MIME_TYPE_DIR)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                startActivity(folderIntent)
                return true
            } catch (_: Exception) {
                // Fall back to Downloads viewer below.
            }
        }

        // 2. Open system Downloads / Files viewer.
        return try {
            val downloadsIntent = Intent(DownloadManager.ACTION_VIEW_DOWNLOADS).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(downloadsIntent)
            true
        } catch (_: Exception) {
            false
        }
    }
}
