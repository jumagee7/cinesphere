package com.majumaink.cinesphere

import android.util.Log
import com.arthenica.ffmpegkit.FFmpegKit
import com.arthenica.ffmpegkit.FFprobeKit
import com.arthenica.ffmpegkit.ReturnCode
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * Remuxes locally staged HLS media with FFmpegKitNext.
 *
 * The caller runs this on a worker thread. Segment lists are fed through FFmpeg's
 * concat demuxer so TS and fragmented-MP4 downloads use the same robust path.
 */
internal object FfmpegKitMuxer {
    private const val TAG = "FfmpegKitMuxer"

    fun mux(
        videoPath: String,
        audioPath: String?,
        outputPath: String,
        videoSegments: List<String>?,
        audioSegments: List<String>?,
        expectedDurationMs: Long?,
        onProgress: (Double) -> Unit
    ): Boolean {
        val output = File(outputPath)
        output.parentFile?.mkdirs()
        if (output.exists()) output.delete()

        val temporaryLists = mutableListOf<File>()
        try {
            val videoInput = createConcatInput(videoSegments, videoPath, "video", output.parentFile)
            if (videoInput.second != null) temporaryLists.add(videoInput.second!!)
            val audioInput = if (!audioPath.isNullOrBlank()) {
                createConcatInput(audioSegments, audioPath, "audio", output.parentFile).also {
                    if (it.second != null) temporaryLists.add(it.second!!)
                }
            } else null

            val args = mutableListOf(
                "-hide_banner", "-loglevel", "warning", "-y",
                "-fflags", "+genpts"
            )
            args.addAll(videoInput.first)
            if (audioInput != null) args.addAll(audioInput.first)
            args.addAll(listOf("-map", "0:v:0"))
            if (audioInput != null) {
                args.addAll(listOf("-map", "1:a:0?"))
            } else {
                args.addAll(listOf("-map", "0:a?"))
            }
            args.addAll(listOf(
                "-c", "copy",
                "-max_muxing_queue_size", "4096",
                "-avoid_negative_ts", "make_zero",
                "-movflags", "+faststart",
                output.absolutePath
            ))

            onProgress(0.05)
            // The platform channel invokes this helper on a dedicated worker thread.
            val completedRef = AtomicReference<com.arthenica.ffmpegkit.FFmpegSession?>()
            val completedLatch = CountDownLatch(1)
            val runningSession = FFmpegKit.executeWithArgumentsAsync(
                args.toTypedArray(),
                { session ->
                    completedRef.set(session)
                    completedLatch.countDown()
                },
                { log ->
                    Log.d(TAG, log.message)
                },
                { statistics ->
                    val expected = expectedDurationMs ?: 0L
                    if (expected > 0L) {
                        val fraction = (statistics.time / expected.toDouble()).coerceIn(0.0, 0.95)
                        onProgress(0.05 + fraction * 0.83)
                    }
                }
            )
            if (!completedLatch.await(6, TimeUnit.HOURS)) {
                FFmpegKit.cancel(runningSession.getSessionId())
                Log.e(TAG, "FFmpeg remux timed out.")
                output.delete()
                return false
            }
            val completed = completedRef.get()
            if (completed == null || !ReturnCode.isSuccess(completed.getReturnCode())) {
                Log.e(TAG, "FFmpeg remux failed: ${completed?.getOutput()}\n${completed?.getFailStackTrace()}")
                output.delete()
                return false
            }
            onProgress(0.88)

            if (!output.isFile || output.length() < 64 * 1024) {
                Log.e(TAG, "FFmpeg output is missing or unexpectedly small.")
                output.delete()
                return false
            }

            // Validate the resulting container and duration before exposing it as
            // a finished download. This catches truncated/first-fragment exports.
            val probe = FFprobeKit.executeWithArguments(arrayOf(
                "-v", "error",
                "-show_entries", "format=duration",
                "-of", "default=noprint_wrappers=1:nokey=1",
                output.absolutePath
            ))
            if (!ReturnCode.isSuccess(probe.getReturnCode())) {
                Log.e(TAG, "FFprobe rejected output: ${probe.getOutput()}")
                output.delete()
                return false
            }
            val actualDurationMs = probe.getOutput().trim().toDoubleOrNull()?.times(1000.0)?.toLong()
            if (actualDurationMs == null || actualDurationMs <= 0L) {
                Log.e(TAG, "FFprobe did not return a valid output duration: ${probe.getOutput()}")
                output.delete()
                return false
            }
            if (expectedDurationMs != null && expectedDurationMs > 0L &&
                actualDurationMs < (expectedDurationMs * 0.80).toLong()
            ) {
                Log.e(TAG, "Export is truncated: expected=${expectedDurationMs}ms actual=${actualDurationMs}ms")
                output.delete()
                return false
            }

            val streams = FFprobeKit.executeWithArguments(arrayOf(
                "-v", "error",
                "-show_entries", "stream=codec_type",
                "-of", "csv=p=0",
                output.absolutePath
            ))
            if (!ReturnCode.isSuccess(streams.getReturnCode()) ||
                !streams.getOutput().lineSequence().any { it.trim() == "video" }
            ) {
                Log.e(TAG, "Export has no readable video stream: ${streams.getOutput()}")
                output.delete()
                return false
            }

            onProgress(1.0)
            Log.i(TAG, "Validated MP4 export: ${output.length()} bytes, ${actualDurationMs}ms")
            return true
        } catch (error: Exception) {
            Log.e(TAG, "FFmpegKitNext export failed.", error)
            output.delete()
            return false
        } finally {
            temporaryLists.forEach { runCatching { it.delete() } }
        }
    }

    private fun createConcatInput(
        segments: List<String>?,
        fallbackPath: String,
        label: String,
        parent: File?
    ): Pair<List<String>, File?> {
        if (segments.isNullOrEmpty()) return listOf("-i", fallbackPath) to null
        val listFile = File(parent ?: File(fallbackPath).parentFile, ".ffmpeg_${label}_${System.nanoTime()}.ffconcat")
        listFile.writeText(buildString {
            append("ffconcat version 1.0\n")
            segments.forEach { path ->
                append("file ")
                append(quoteForConcat(File(path).absolutePath))
                append('\n')
            }
        })
        return listOf("-f", "concat", "-safe", "0", "-i", listFile.absolutePath) to listFile
    }

    private fun quoteForConcat(path: String): String =
        "'" + path.replace("'", "'\\''") + "'"

}
