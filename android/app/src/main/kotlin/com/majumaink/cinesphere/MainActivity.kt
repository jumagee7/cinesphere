package com.majumaink.cinesphere

import android.Manifest
import android.app.Activity
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.content.ContentValues
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.os.PowerManager
import android.provider.Settings
import android.util.Rational
import androidx.annotation.RequiresApi
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterFragmentActivity() {
    private val PIP_CHANNEL = "pip_channel"
    private val DEVICE_CHANNEL = "cinesphere/device"
    private val PREVIEW_CHANNEL = "cinesphere/video_preview"
    private val PREVIEW_CHANNEL_COMPAT = "com.gallary.mosa/video_preview"
    private val STATS_CHANNEL = "cinesphere/stats"
    private val STATS_CHANNEL_COMPAT = "com.example.movies/stats"
    private val EXTERNAL_PLAYER_CHANNEL = "cinesphere/external_player"
    private val DOWNLOAD_CHANNEL = "cinesphere/downloads"
    private val MEDIA_MUX_CHANNEL = "cinesphere/media_mux"
    private val MUX_PROGRESS_CHANNEL = "cinesphere/media_mux_progress"
    private val INSTALL_CHANNEL = "cinesphere/install"
    private val STORAGE_CHANNEL = "cinesphere/storage"

    private val REQ_PICK_DOWNLOAD_FOLDER = 9142
    private val REQ_PICK_UPDATE_APK = 9143
    private var pendingFolderPickResult: MethodChannel.Result? = null
    private var pendingUpdateApkPickResult: MethodChannel.Result? = null

    private var isPlaying = true
    private var enableAutoPip = false
    private lateinit var videoPreviewHandler: VideoPreviewHandler

    @Volatile
    private var muxProgressSink: EventChannel.EventSink? = null
    @Volatile
    private var lastMuxProgressAt = 0L

    // Network Stats
    private var lastRxBytes: Long = 0
    private var lastTime: Long = 0

    companion object {
        const val ACTION_PLAY = "ACTION_PLAY"
        const val ACTION_PAUSE = "ACTION_PAUSE"
        const val ACTION_REWIND = "ACTION_REWIND"
        const val ACTION_FORWARD = "ACTION_FORWARD"
    }

    private val pipReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                ACTION_PLAY -> {
                    isPlaying = true
                    flutterEngine?.dartExecutor?.let {
                        MethodChannel(it.binaryMessenger, PIP_CHANNEL).invokeMethod("play", null)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        updatePipActions()
                    }
                }
                ACTION_PAUSE -> {
                    isPlaying = false
                    flutterEngine?.dartExecutor?.let {
                        MethodChannel(it.binaryMessenger, PIP_CHANNEL).invokeMethod("pause", null)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        updatePipActions()
                    }
                }
                ACTION_REWIND -> {
                    flutterEngine?.dartExecutor?.let {
                        MethodChannel(it.binaryMessenger, PIP_CHANNEL).invokeMethod("rewind", null)
                    }
                }
                ACTION_FORWARD -> {
                    flutterEngine?.dartExecutor?.let {
                        MethodChannel(it.binaryMessenger, PIP_CHANNEL).invokeMethod("forward", null)
                    }
                }
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // 1. Device form channel (TV / Tablet detection + battery exemption)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DEVICE_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "isTelevision" -> result.success(hasLeanback())
                "isIgnoringBatteryOptimizations" -> {
                    val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                    result.success(pm.isIgnoringBatteryOptimizations(packageName))
                }
                "requestIgnoreBatteryOptimizations" -> {
                    // Direct exemption prompt; some OEM skins hide it, so fall
                    // back to the full optimisation list where the user can
                    // still find the app manually.
                    try {
                        startActivity(
                            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                                data = Uri.parse("package:$packageName")
                            }
                        )
                        result.success(true)
                    } catch (e: Exception) {
                        try {
                            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                            result.success(true)
                        } catch (e2: Exception) {
                            result.success(false)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        // 2. Video Preview Handler Channel
        videoPreviewHandler = VideoPreviewHandler(this)
        val previewHandler: (io.flutter.plugin.common.MethodCall, MethodChannel.Result) -> Unit = { call, result ->
            videoPreviewHandler.handleMethodCall(call, result)
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PREVIEW_CHANNEL).setMethodCallHandler(previewHandler)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PREVIEW_CHANNEL_COMPAT).setMethodCallHandler(previewHandler)

        // 3. Picture-in-Picture Channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PIP_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "enterPip" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        isPlaying = call.argument<Boolean>("isPlaying") ?: true
                        result.success(enterPipMode())
                    } else {
                        result.success(false)
                    }
                }
                "isPipSupported" -> {
                    result.success(Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                }
                "isInPip" -> {
                    val inPip = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && isInPictureInPictureMode
                    result.success(inPip)
                }
                "updatePlayState" -> {
                    isPlaying = call.argument<Boolean>("isPlaying") ?: true
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) updatePipActions()
                    result.success(true)
                }
                "setAutoPip" -> {
                    enableAutoPip = call.argument<Boolean>("enable") ?: false
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) updatePipActions()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        // 4. Live Bandwidth Stats Channel
        val statsHandler: (io.flutter.plugin.common.MethodCall, MethodChannel.Result) -> Unit = { call, result ->
            when (call.method) {
                "getNetworkSpeed" -> {
                    val currentRxBytes = android.net.TrafficStats.getTotalRxBytes()
                    val currentTime = System.currentTimeMillis()

                    if (lastRxBytes == 0L || lastTime == 0L) {
                        lastRxBytes = currentRxBytes
                        lastTime = currentTime
                        result.success(0L)
                    } else {
                        val timeDiff = currentTime - lastTime
                        if (timeDiff >= 500) {
                            val bytesDiff = currentRxBytes - lastRxBytes
                            val speedBps = (bytesDiff * 1000) / timeDiff
                            lastRxBytes = currentRxBytes
                            lastTime = currentTime
                            result.success(speedBps)
                        } else {
                            result.success(0L)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STATS_CHANNEL).setMethodCallHandler(statsHandler)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STATS_CHANNEL_COMPAT).setMethodCallHandler(statsHandler)

        // 5. External Player Channel (opens video intent with custom headers)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, EXTERNAL_PLAYER_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "openVideoWithHeaders") {
                val url     = call.argument<String>("url") ?: run { result.error("BAD_ARGS", "url is required", null); return@setMethodCallHandler }
                val headers = call.argument<Map<String, String>>("headers") ?: emptyMap()
                val title   = call.argument<String>("title") ?: ""
                try {
                    val uri = Uri.parse(url)
                    val mimeType = if (url.contains(".m3u8", ignoreCase = true) || url.contains("/hls", ignoreCase = true)) {
                        "application/x-mpegURL"
                    } else {
                        "video/*"
                    }
                    val intent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(uri, mimeType)
                        if (headers.isNotEmpty()) {
                            // MX Player format: alternating ["Header-Key", "Header-Value", ...]
                            val mxHeaders = mutableListOf<String>()
                            headers.forEach { (k, v) ->
                                mxHeaders.add(k)
                                mxHeaders.add(v)
                            }
                            putExtra("headers", mxHeaders.toTypedArray())

                            // VLC format: newline-delimited header lines
                            val headerLines = headers.entries.joinToString("\r\n") { "${it.key}: ${it.value}" }
                            putExtra("extra_headers", headerLines)
                        }
                        if (title.isNotEmpty()) putExtra("title", title)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    }
                    startActivity(intent)
                    result.success(true)
                } catch (e: Exception) {
                    result.success(false)
                }
            } else {
                result.notImplemented()
            }
        }

        // 6. Background download keep-alive (data-sync foreground service)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DOWNLOAD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "start", "update" -> {
                    val label = call.argument<String>("label") ?: "Downloading media…"
                    try {
                        DownloadKeepAliveService.start(this, label)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("FOREGROUND_START_FAILED", e.message, null)
                    }
                }
                "stop" -> {
                    DownloadKeepAliveService.stop(this)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        // 6b. Mux progress events (FFmpegKitNext remux fraction 0..1)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, MUX_PROGRESS_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    muxProgressSink = events
                }
                override fun onCancel(arguments: Any?) {
                    muxProgressSink = null
                }
            })

        // 7. HLS export (FFmpegKitNext remuxes staged TS/fMP4 into MP4)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MEDIA_MUX_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "muxTsToMp4") {
                val videoPath = call.argument<String>("videoPath")
                val audioPath = call.argument<String>("audioPath")
                val outputPath = call.argument<String>("outputPath")
                val videoSegments = call.argument<List<String>>("videoSegments")
                val audioSegments = call.argument<List<String>>("audioSegments")
                val expectedDurationMs = (call.argument<Number>("expectedDurationMs"))?.toLong()
                if (videoPath == null || outputPath == null) {
                    result.error("BAD_ARGS", "videoPath and outputPath are required", null)
                    return@setMethodCallHandler
                }
                // Remuxing a feature-length file takes seconds; keep the UI
                // thread free and answer once the muxer is done.
                Thread {
                    try {
                        val ok = FfmpegKitMuxer.mux(
                            videoPath = videoPath,
                            audioPath = audioPath,
                            outputPath = outputPath,
                            videoSegments = videoSegments,
                            audioSegments = audioSegments,
                            expectedDurationMs = expectedDurationMs,
                            onProgress = { fraction ->
                                // EventSink must be touched on the platform
                                // thread; throttle to ~10 updates/sec.
                                val now = System.currentTimeMillis()
                                if (fraction >= 1.0 || now - lastMuxProgressAt > 100) {
                                    lastMuxProgressAt = now
                                    runOnUiThread {
                                        muxProgressSink?.success(fraction)
                                    }
                                }
                            }
                        )
                        runOnUiThread {
                            if (ok) result.success(true)
                            else result.error(
                                "MUX_FAILED",
                                "FFmpegKitNext failed to produce a validated MP4.",
                                null
                            )
                        }
                    } catch (e: Exception) {
                        val detail = "${e.javaClass.simpleName}: ${e.message ?: "No native error message"}"
                        val stack = android.util.Log.getStackTraceString(e)
                        runOnUiThread {
                            result.error("MUX_EXCEPTION", detail, stack)
                        }
                    }
                }.start()
            } else {
                result.notImplemented()
            }
        }

        // 7b. Storage & SAF folder picker / export channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAndroidSdkInt" -> result.success(Build.VERSION.SDK_INT)
                "pickDownloadFolder" -> {
                    if (pendingFolderPickResult != null) {
                        result.error("BUSY", "Folder picker already open", null)
                        return@setMethodCallHandler
                    }
                    pendingFolderPickResult = result
                    try {
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                            )
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_DOWNLOAD_FOLDER)
                    } catch (e: Exception) {
                        pendingFolderPickResult = null
                        result.error("PICKER_FAILED", e.message, null)
                    }
                }
                "exportFileToTree" -> {
                    val localPath = call.argument<String>("localPath")
                    val treeUriStr = call.argument<String>("treeUri")
                    val subfolders = call.argument<List<String>>("subfolders") ?: emptyList()
                    val fileName = call.argument<String>("fileName")
                    if (localPath == null || treeUriStr == null || fileName == null) {
                        result.error("BAD_ARGS", "localPath, treeUri, and fileName are required", null)
                        return@setMethodCallHandler
                    }
                    Thread {
                        val exportedUri = try {
                            exportFileToSafTree(localPath, Uri.parse(treeUriStr), subfolders, fileName)
                        } catch (_: Exception) {
                            null
                        }
                        runOnUiThread { result.success(exportedUri) }
                    }.start()
                }
                "exportMp4ToDownloads" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName")
                    val subfolders = call.argument<List<String>>("subfolders") ?: emptyList()
                    if (sourcePath.isNullOrBlank() || fileName.isNullOrBlank()) {
                        result.error("BAD_ARGS", "sourcePath and fileName are required", null)
                        return@setMethodCallHandler
                    }
                    Thread {
                        try {
                            val uri = exportMp4ToDownloads(sourcePath, fileName, subfolders)
                            runOnUiThread { result.success(uri.toString()) }
                        } catch (e: Exception) {
                            runOnUiThread {
                                result.error("EXPORT_FAILED", e.message, null)
                            }
                        }
                    }.start()
                }
                "copyContentUriToCache" -> {
                    val uriStr = call.argument<String>("uri")
                    if (uriStr.isNullOrBlank()) {
                        result.error("BAD_ARGS", "uri is required", null)
                        return@setMethodCallHandler
                    }
                    Thread {
                        try {
                            val uri = Uri.parse(uriStr)
                            var displayName = "cast_download.mp4"
                            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                                if (cursor.moveToFirst()) {
                                    val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                                    if (index >= 0) displayName = cursor.getString(index) ?: displayName
                                }
                            }
                            val extension = displayName.substringAfterLast('.', "mp4")
                                .lowercase()
                                .filter { it.isLetterOrDigit() }
                                .ifBlank { "mp4" }
                            val targetDir = File(cacheDir, "cast_media").apply { mkdirs() }
                            val target = File(targetDir, "cast_${System.currentTimeMillis()}.$extension")
                            contentResolver.openInputStream(uri)?.use { input ->
                                target.outputStream().buffered().use { output -> input.copyTo(output) }
                            } ?: throw IllegalStateException("Could not open the selected download.")
                            runOnUiThread { result.success(target.absolutePath) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("CAST_COPY_FAILED", e.message, null) }
                        }
                    }.start()
                }
                "scanDownloadsVideos" -> {
                    if (!hasDeviceVideoReadPermission()) {
                        result.error(
                            "PERMISSION_DENIED",
                            "Video library permission is required to scan Downloads.",
                            null
                        )
                        return@setMethodCallHandler
                    }
                    Thread {
                        try {
                            val videos = queryDownloadsVideos()
                            runOnUiThread { result.success(videos) }
                        } catch (e: Exception) {
                            runOnUiThread {
                                result.error("SCAN_FAILED", e.message, null)
                            }
                        }
                    }.start()
                }
                "deleteSafUri" -> {
                    val uriStr = call.argument<String>("uri")
                    if (uriStr == null) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    val ok = try {
                        DocumentsContract.deleteDocument(contentResolver, Uri.parse(uriStr))
                    } catch (_: Exception) {
                        false
                    }
                    result.success(ok)
                }
                "getSafFileSize" -> {
                    val uriStr = call.argument<String>("uri")
                    if (uriStr == null) {
                        result.success(0L)
                        return@setMethodCallHandler
                    }
                    val size = querySafFileSize(Uri.parse(uriStr))
                    result.success(size)
                }
                else -> result.notImplemented()
            }
        }

        // 8. APK install channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, INSTALL_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "hasInstallPermission" -> {
                    val granted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        packageManager.canRequestPackageInstalls()
                    } else {
                        true // Not required before Android 8
                    }
                    result.success(granted)
                }
                "openInstallPermissionSettings" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        val intent = Intent(
                            android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:$packageName")
                        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(intent)
                    }
                    result.success(null)
                }
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("BAD_ARGS", "path is required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val file = File(path)
                        val uri: Uri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                            FileProvider.getUriForFile(
                                this,
                                "$packageName.fileprovider",
                                file
                            )
                        } else {
                            Uri.fromFile(file)
                        }
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        startActivity(intent)
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("INSTALL_FAILED", e.message, null)
                    }
                }
                "pickApk" -> {
                    if (pendingUpdateApkPickResult != null) {
                        result.error("PICKER_BUSY", "An APK picker is already open.", null)
                        return@setMethodCallHandler
                    }
                    pendingUpdateApkPickResult = result
                    try {
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/vnd.android.package-archive"
                            putExtra(Intent.EXTRA_MIME_TYPES, arrayOf(
                                "application/vnd.android.package-archive",
                                "application/octet-stream"
                            ))
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        startActivityForResult(intent, REQ_PICK_UPDATE_APK)
                    } catch (e: Exception) {
                        pendingUpdateApkPickResult = null
                        result.error("PICKER_FAILED", e.message, null)
                    }
                }
                "deviceAbis" -> {
                    // Device ABI preference, best first, used to pick the right
                    // release split. SUPPORTED_ABIS already leads with the best
                    // ABI the device can run, so a 32-bit phone reports
                    // armeabi-v7a and is never handed the arm64 build (which
                    // Android would reject with NO_MATCHING_ABIS).
                    val abis = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                        Build.SUPPORTED_ABIS.toList()
                    } else {
                        emptyList<String>()
                    }
                    result.success(abis)
                }
                else -> result.notImplemented()
            }
        }

        // 9. Register BroadcastReceiver for PiP remote actions
        val filter = IntentFilter().apply {
            addAction(ACTION_PLAY)
            addAction(ACTION_PAUSE)
            addAction(ACTION_REWIND)
            addAction(ACTION_FORWARD)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(pipReceiver, filter, RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(pipReceiver, filter)
        }
    }

    private fun hasDeviceVideoReadPermission(): Boolean {
        if (Build.VERSION.SDK_INT >= 34 &&
            checkSelfPermission("android.permission.READ_MEDIA_VISUAL_USER_SELECTED") ==
                PackageManager.PERMISSION_GRANTED
        ) {
            return true
        }
        val permission = when {
            Build.VERSION.SDK_INT >= 33 -> Manifest.permission.READ_MEDIA_VIDEO
            Build.VERSION.SDK_INT >= 23 -> Manifest.permission.READ_EXTERNAL_STORAGE
            else -> return true
        }
        return checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
    }

    @Suppress("DEPRECATION")
    private fun queryDownloadsVideos(): List<Map<String, Any?>> {
        val downloadsPath =
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
                .absolutePath
        val usesRelativePath = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
        val pathColumn = if (usesRelativePath) {
            MediaStore.MediaColumns.RELATIVE_PATH
        } else {
            MediaStore.MediaColumns.DATA
        }
        val pathPattern = if (usesRelativePath) {
            "${Environment.DIRECTORY_DOWNLOADS}/%"
        } else {
            "$downloadsPath/%"
        }
        val projection = if (usesRelativePath) {
            arrayOf(
                MediaStore.Video.Media._ID,
                MediaStore.Video.Media.DISPLAY_NAME,
                MediaStore.MediaColumns.RELATIVE_PATH,
                MediaStore.Video.Media.SIZE,
                MediaStore.Video.Media.DURATION
            )
        } else {
            arrayOf(
                MediaStore.Video.Media._ID,
                MediaStore.Video.Media.DISPLAY_NAME,
                MediaStore.MediaColumns.DATA,
                MediaStore.Video.Media.SIZE,
                MediaStore.Video.Media.DURATION
            )
        }
        val collection = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        val rows = mutableListOf<Map<String, Any?>>()

        contentResolver.query(
            collection,
            projection,
            "$pathColumn LIKE ?",
            arrayOf(pathPattern),
            "${MediaStore.Video.Media.DISPLAY_NAME} COLLATE NOCASE ASC"
        )?.use { cursor ->
            val idColumn = cursor.getColumnIndexOrThrow(MediaStore.Video.Media._ID)
            val nameColumn =
                cursor.getColumnIndexOrThrow(MediaStore.Video.Media.DISPLAY_NAME)
            val pathIndex = cursor.getColumnIndexOrThrow(pathColumn)
            val sizeColumn = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.SIZE)
            val durationColumn =
                cursor.getColumnIndexOrThrow(MediaStore.Video.Media.DURATION)

            while (cursor.moveToNext()) {
                val id = cursor.getLong(idColumn)
                val storedPath = cursor.getString(pathIndex).orEmpty()
                val relativePath = if (usesRelativePath) {
                    storedPath
                } else {
                    val relativeDirectory = storedPath
                        .removePrefix("$downloadsPath/")
                        .substringBeforeLast('/', "")
                    if (relativeDirectory.isEmpty()) {
                        "${Environment.DIRECTORY_DOWNLOADS}/"
                    } else {
                        "${Environment.DIRECTORY_DOWNLOADS}/$relativeDirectory/"
                    }
                }
                rows.add(
                    mapOf(
                        "id" to id,
                        "uri" to ContentUris.withAppendedId(collection, id).toString(),
                        "displayName" to cursor.getString(nameColumn).orEmpty(),
                        "relativePath" to relativePath,
                        "sizeBytes" to cursor.getLong(sizeColumn),
                        "durationMs" to cursor.getLong(durationColumn)
                    )
                )
            }
        }
        return rows
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // API 31+ enters PiP via setAutoEnterEnabled instead; calling enterPip
        // there as well causes a second, visible transition.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            Build.VERSION.SDK_INT < Build.VERSION_CODES.S &&
            enableAutoPip && isPlaying
        ) {
            enterPipMode()
        }
    }

    @RequiresApi(Build.VERSION_CODES.O)
    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        flutterEngine?.dartExecutor?.let {
            MethodChannel(it.binaryMessenger, PIP_CHANNEL)
                .invokeMethod("pipModeChanged", mapOf("isInPip" to isInPictureInPictureMode))
        }
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun enterPipMode(): Boolean {
        if (isFinishing || isDestroyed) return false
        return try {
            enterPictureInPictureMode(buildPipParams())
        } catch (_: Exception) {
            false
        }
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun updatePipActions() {
        setPictureInPictureParams(buildPipParams())
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun buildPipParams(): PictureInPictureParams {
        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(Rational(16, 9))
            .setActions(buildPipActions())
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            // Android 12+ ignores onUserLeaveHint for gesture navigation, so the
            // system needs to be told it may move the activity into PiP itself.
            builder.setAutoEnterEnabled(enableAutoPip && isPlaying)
        }
        return builder.build()
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun buildPipActions(): List<RemoteAction> {
        val actions = mutableListOf<RemoteAction>()

        val rewindIntent = PendingIntent.getBroadcast(
            this,
            1,
            Intent(ACTION_REWIND).setPackage(packageName),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        actions.add(
            RemoteAction(
                Icon.createWithResource(this, R.drawable.ic_pip_rewind),
                "Rewind",
                "Rewind 10 seconds",
                rewindIntent
            )
        )

        if (isPlaying) {
            val pauseIntent = PendingIntent.getBroadcast(
                this,
                2,
                Intent(ACTION_PAUSE).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            actions.add(
                RemoteAction(
                    Icon.createWithResource(this, R.drawable.ic_pip_pause),
                    "Pause",
                    "Pause video",
                    pauseIntent
                )
            )
        } else {
            val playIntent = PendingIntent.getBroadcast(
                this,
                3,
                Intent(ACTION_PLAY).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            actions.add(
                RemoteAction(
                    Icon.createWithResource(this, R.drawable.ic_pip_play),
                    "Play",
                    "Play video",
                    playIntent
                )
            )
        }

        val forwardIntent = PendingIntent.getBroadcast(
            this,
            4,
            Intent(ACTION_FORWARD).setPackage(packageName),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        actions.add(
            RemoteAction(
                Icon.createWithResource(this, R.drawable.ic_pip_forward),
                "Forward",
                "Forward 10 seconds",
                forwardIntent
            )
        )

        return actions
    }

    private fun hasLeanback(): Boolean {
        val pm = packageManager
        return pm.hasSystemFeature(PackageManager.FEATURE_LEANBACK) ||
            pm.hasSystemFeature("android.hardware.type.television") ||
            pm.hasSystemFeature("android.software.leanback_only")
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_PICK_UPDATE_APK) {
            val pending = pendingUpdateApkPickResult
            pendingUpdateApkPickResult = null
            if (pending == null) return
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                pending.success(null)
                return
            }
            try {
                val source = contentResolver.openInputStream(data.data!!)
                    ?: throw IllegalStateException("Could not read the selected APK.")
                val destination = File(cacheDir, "vyro_selected_update.apk")
                source.use { input -> destination.outputStream().use { output -> input.copyTo(output) } }
                val signature = ByteArray(4)
                val read = destination.inputStream().use { it.read(signature) }
                if (destination.length() < 4L || read != 4 ||
                    signature[0] != 0x50.toByte() || signature[1] != 0x4b.toByte() ||
                    signature[2] != 0x03.toByte() || signature[3] != 0x04.toByte()) {
                    destination.delete()
                    throw IllegalArgumentException("The selected file is not a valid APK archive.")
                }
                pending.success(destination.absolutePath)
            } catch (e: Exception) {
                pending.error("APK_READ_FAILED", e.message, null)
            }
            return
        }
        if (requestCode == REQ_PICK_DOWNLOAD_FOLDER) {
            val pending = pendingFolderPickResult
            pendingFolderPickResult = null
            if (pending == null) return
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                pending.success(null)
                return
            }
            val treeUri = data.data!!
            try {
                val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                contentResolver.takePersistableUriPermission(treeUri, flags)
            } catch (_: Exception) {
            }
            val displayPath = resolveDisplayPathFromTreeUri(treeUri)
            val writablePath = if (displayPath != null && probeWritableDirectory(displayPath)) {
                displayPath
            } else {
                null
            }
            pending.success(
                mapOf(
                    "treeUri" to treeUri.toString(),
                    "displayPath" to (displayPath ?: treeUri.lastPathSegment ?: "Selected Folder"),
                    "writablePath" to writablePath
                )
            )
        }
    }

    private fun resolveDisplayPathFromTreeUri(treeUri: Uri): String? {
        return try {
            val docId = DocumentsContract.getTreeDocumentId(treeUri) ?: return null
            val parts = docId.split(":", limit = 2)
            val volume = parts[0]
            val rel = if (parts.size > 1) parts[1] else ""
            if (volume.equals("primary", ignoreCase = true)) {
                val root = Environment.getExternalStorageDirectory().absolutePath
                if (rel.isEmpty()) root else "$root/$rel"
            } else if (volume.equals("home", ignoreCase = true)) {
                val docs = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS).absolutePath
                if (rel.isEmpty()) docs else "$docs/$rel"
            } else {
                val base = "/storage/$volume"
                if (rel.isEmpty()) base else "$base/$rel"
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun probeWritableDirectory(path: String): Boolean {
        return try {
            val dir = File(path)
            if (!dir.exists() && !dir.mkdirs()) return false
            val probe = File(dir, ".vyro_probe_${System.currentTimeMillis()}")
            probe.writeText("ok")
            probe.delete()
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun exportFileToSafTree(
        localPath: String,
        treeUri: Uri,
        subfolders: List<String>,
        fileName: String
    ): String? {
        val source = File(localPath)
        if (!source.exists() || source.length() <= 0L) return null

        val rootDocId = DocumentsContract.getTreeDocumentId(treeUri) ?: return null
        var currentDirUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, rootDocId)

        for (rawFolder in subfolders) {
            val folderName = rawFolder.trim()
            if (folderName.isEmpty()) continue
            val existing = findSafChild(treeUri, currentDirUri, folderName)
            currentDirUri = existing
                ?: DocumentsContract.createDocument(
                    contentResolver,
                    currentDirUri,
                    DocumentsContract.Document.MIME_TYPE_DIR,
                    folderName
                )
                ?: return null
        }

        // Remove any prior copy with the same display name so retries stay clean
        findSafChild(treeUri, currentDirUri, fileName)?.let { oldDoc ->
            try {
                DocumentsContract.deleteDocument(contentResolver, oldDoc)
            } catch (_: Exception) {
            }
        }

        val mime = if (fileName.endsWith(".mp4", ignoreCase = true)) "video/mp4" else "application/octet-stream"
        val destDocUri = DocumentsContract.createDocument(
            contentResolver,
            currentDirUri,
            mime,
            fileName
        ) ?: return null

        var copied = false
        try {
            contentResolver.openOutputStream(destDocUri, "w")?.use { out ->
                source.inputStream().use { input ->
                    val buf = ByteArray(128 * 1024)
                    while (true) {
                        val read = input.read(buf)
                        if (read <= 0) break
                        out.write(buf, 0, read)
                    }
                    out.flush()
                }
            } ?: return null
            copied = true
            return destDocUri.toString()
        } finally {
            if (copied) {
                try {
                    source.delete()
                } catch (_: Exception) {
                }
            } else {
                try {
                    DocumentsContract.deleteDocument(contentResolver, destDocUri)
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun exportMp4ToDownloads(
        sourcePath: String,
        rawFileName: String,
        rawSubfolders: List<String> = emptyList()
    ): Uri {
        val fileName = rawFileName
            .substringAfterLast('/')
            .substringAfterLast('\\')
            .ifBlank { "video.mp4" }
        val subfolders = rawSubfolders.mapNotNull { folder ->
            val safeFolder = folder.trim()
                .replace(Regex("[^A-Za-z0-9._ -]"), "_")
                .trim('.', ' ')
                .take(80)
            safeFolder.takeIf { it.isNotEmpty() && it != ".." }
        }
        val sourceUri = Uri.parse(sourcePath)
        val sourceFile = if (sourceUri.scheme == "content") null else File(
            if (sourceUri.scheme == "file") sourceUri.path ?: sourcePath else sourcePath
        )
        if (sourceFile != null && (!sourceFile.exists() || sourceFile.length() <= 0L)) {
            throw IllegalArgumentException("The MP4 source file is missing or empty.")
        }

        val expectedBytes = if (sourceFile != null) {
            sourceFile.length()
        } else {
            var size = -1L
            try {
                contentResolver.query(
                    sourceUri,
                    arrayOf(android.provider.OpenableColumns.SIZE),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    if (cursor.moveToFirst() && !cursor.isNull(0)) {
                        size = cursor.getLong(0)
                    }
                }
            } catch (_: Exception) {
            }
            size
        }

        fun copyTo(output: java.io.OutputStream): Long {
            val input = if (sourceUri.scheme == "content") {
                contentResolver.openInputStream(sourceUri)
                    ?: throw IllegalStateException("Could not open the MP4 source.")
            } else {
                sourceFile!!.inputStream()
            }
            input.use { stream ->
                output.use { out ->
                    val buffer = ByteArray(128 * 1024)
                    var total = 0L
                    while (true) {
                        val read = stream.read(buffer)
                        if (read < 0) break
                        out.write(buffer, 0, read)
                        total += read
                    }
                    out.flush()
                    return total
                }
            }
        }

        fun verifyCopied(written: Long) {
            if (expectedBytes > 0L && written != expectedBytes) {
                throw java.io.IOException(
                    "MP4 export truncated: wrote $written of $expectedBytes bytes."
                )
            }
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
                put(MediaStore.MediaColumns.MIME_TYPE, "video/mp4")
                put(
                    MediaStore.MediaColumns.RELATIVE_PATH,
                    (listOf(Environment.DIRECTORY_DOWNLOADS, "Vyro") + subfolders)
                        .joinToString("/")
                )
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                values
            ) ?: throw IllegalStateException("Could not create an MP4 in Downloads.")
            try {
                val output = contentResolver.openOutputStream(uri, "w")
                    ?: throw IllegalStateException("Could not write the MP4 export.")
                verifyCopied(copyTo(output))
                val ready = ContentValues().apply {
                    put(MediaStore.MediaColumns.IS_PENDING, 0)
                }
                contentResolver.update(uri, ready, null, null)
                return uri
            } catch (e: Exception) {
                contentResolver.delete(uri, null, null)
                throw e
            }
        }

        @Suppress("DEPRECATION")
        val downloadsDir = File(
            Environment.getExternalStoragePublicDirectory(
                Environment.DIRECTORY_DOWNLOADS
            ),
            "Vyro"
        )
        val targetDir = subfolders.fold(downloadsDir) { directory, folder ->
            File(directory, folder)
        }
        if (!targetDir.exists() && !targetDir.mkdirs()) {
            throw IllegalStateException("Could not create the Downloads/Vyro folder.")
        }
        var target = File(targetDir, fileName)
        var suffix = 2
        while (target.exists()) {
            target = File(downloadsDir, "${fileName.removeSuffix(".mp4")} ($suffix).mp4")
            suffix++
        }
        try {
            verifyCopied(target.outputStream().use { copyTo(it) })
        } catch (e: Exception) {
            target.delete()
            throw e
        }
        return Uri.fromFile(target)
    }

    private fun findSafChild(treeUri: Uri, parentDocUri: Uri, displayName: String): Uri? {
        val parentDocId = DocumentsContract.getDocumentId(parentDocUri)
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME
        )
        contentResolver.query(childrenUri, projection, null, null, null)?.use { cursor ->
            val idIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            while (cursor.moveToNext()) {
                val name = if (nameIdx >= 0) cursor.getString(nameIdx) else null
                if (name != null && name == displayName && idIdx >= 0) {
                    val childId = cursor.getString(idIdx)
                    return DocumentsContract.buildDocumentUriUsingTree(treeUri, childId)
                }
            }
        }
        return null
    }

    private fun querySafFileSize(uri: Uri): Long {
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (idx >= 0 && !cursor.isNull(idx)) {
                        val size = cursor.getLong(idx)
                        if (size > 0) return size
                    }
                }
            }
        } catch (_: Exception) {
        }
        return try {
            contentResolver.openAssetFileDescriptor(uri, "r")?.use { it.length } ?: 0L
        } catch (_: Exception) {
            0L
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        try {
            unregisterReceiver(pipReceiver)
        } catch (_: Exception) {}
        if (::videoPreviewHandler.isInitialized) {
            videoPreviewHandler.dispose()
        }
    }
}

/** Removes the temporary updater APK only after Android confirms this app was replaced. */
class UpdateInstalledReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val apk = File(context.getExternalFilesDir(null) ?: context.cacheDir, "vyro_update.apk")
        try {
            if (apk.exists()) apk.delete()
        } catch (_: Exception) {
        }
        // Older installs may have used the cache fallback if external app
        // storage was unavailable when the APK was received.
        try {
            val cachedApk = File(context.cacheDir, "vyro_update.apk")
            if (cachedApk.exists()) cachedApk.delete()
        } catch (_: Exception) {
        }
    }
}
