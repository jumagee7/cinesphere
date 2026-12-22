package com.majumaink.cinesphere

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.util.Log
import java.io.File
import java.nio.ByteBuffer
import kotlin.math.max

/**
 * Remuxes MPEG-TS or fMP4 HLS segments into a standalone MP4 file without
 * re-encoding. Supports:
 * - Multi-segment MPEG-TS remuxing segment-by-segment (prevents concatenated
 *   MPEG2TSExtractor truncation and PCR discontinuities that yield wrong duration)
 * - Single-stream TS (video + embedded audio inside [videoPath])
 * - Separate video and audio renditions ([audioPath] / [audioSegments])
 * - Backward AND forward PTS discontinuity sanitization with dynamic frame-step
 *   detection and expected-duration validation
 */
object TsMuxer {
    private const val TAG = "TsMuxer"
    private const val INITIAL_BUFFER_SIZE = 4 * 1024 * 1024
    private const val MIN_PTS_JUMP_THRESHOLD_US = 250_000L
    private const val DURATION_TOLERANCE = 0.25

    fun mux(
        videoPath: String,
        audioPath: String?,
        outputPath: String,
        videoSegments: List<String>? = null,
        audioSegments: List<String>? = null,
        expectedDurationMs: Long? = null,
        onProgress: ((Double) -> Unit)? = null
    ): Boolean {
        // Multi-segment inputs (especially fMP4 init+fragment files) must be
        // muxed segment-by-segment. Falling back to videoPath here can silently
        // export only the first fragment as a short but apparently valid MP4.
        val multiSegmentInput = !videoSegments.isNullOrEmpty() && videoSegments.size > 1
        val muxSuccess = if (multiSegmentInput) {
            val segments = videoSegments!!
            val segmentedSuccess = muxSegmentLists(
                segments,
                audioSegments,
                outputPath,
                expectedDurationMs,
                onProgress
            )
            if (segmentedSuccess) {
                true
            } else {
                // MPEG-TS extractors on some Android vendor builds fail to
                // expose samples from individual short HLS chunks even though
                // the exact same chunks are readable after concatenation.
                // The Dart pipeline supplies a concatenated TS file for TS
                // playlists, but for fMP4 it points at the first materialized
                // fragment. Only retry the concatenated path when it is a
                // distinct file; duration validation prevents exporting a
                // truncated fallback.
                val firstSegment = segments.firstOrNull()
                val hasConcatenatedFallback = firstSegment != null &&
                    runCatching {
                        File(videoPath).canonicalFile != File(firstSegment).canonicalFile
                    }.getOrDefault(videoPath != firstSegment)
                if (hasConcatenatedFallback) {
                    Log.w(
                        TAG,
                        "Segment-by-segment remux failed; retrying concatenated input " +
                            "(segments=${segments.size}, expectedDurationMs=$expectedDurationMs)"
                    )
                    muxSingleFiles(videoPath, audioPath, outputPath, expectedDurationMs)
                } else {
                    Log.e(
                        TAG,
                        "Segment remux failed and no safe concatenated fallback exists " +
                            "(segments=${segments.size}, videoPath=$videoPath)"
                    )
                    false
                }
            }
        } else if (muxSingleFiles(videoPath, audioPath, outputPath, expectedDurationMs)) {
            true
        } else if (!videoSegments.isNullOrEmpty()) {
            Log.w(TAG, "Single-file mux failed; trying segment-by-segment remux (${videoSegments.size} segments)")
            muxSegmentLists(videoSegments, audioSegments, outputPath, expectedDurationMs, onProgress)
        } else {
            false
        }

        // MediaMuxer already writes a valid MP4. Avoid the hand-written atom
        // relocation pass: it can drop top-level atoms or destroy the original
        // when a rename fails. The MP4 remains playable with moov at the end.
        return muxSuccess && File(outputPath).exists() && File(outputPath).length() > 0L
    }

    private fun muxSingleFiles(
        videoPath: String,
        audioPath: String?,
        outputPath: String,
        expectedDurationMs: Long?
    ): Boolean {
        val extractors = mutableListOf<MediaExtractor>()
        var muxer: MediaMuxer? = null
        var success = false
        try {
            val out = File(outputPath)
            out.parentFile?.mkdirs()
            if (out.exists()) out.delete()

            muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)

            val video = openTrack(videoPath, "video/", extractors)
            if (video == null) {
                Log.w(TAG, "No video track found in $videoPath")
                return false
            }
            val videoOut = muxer.addTrack(video.second)
            val videoStepUs = estimateStepUs(video.second, isAudio = false)

            // Look for audio in explicit audioPath first; fall back to videoPath
            // when video and audio are muxed into a single TS stream.
            var audio: Pair<MediaExtractor, MediaFormat>? = null
            var audioOut = -1
            var audioStepUs = 21_333L
            val audioSourcePath = audioPath ?: videoPath
            val candidate = openTrack(audioSourcePath, "audio/", extractors)
            if (candidate != null) {
                try {
                    audioOut = muxer.addTrack(candidate.second)
                    audio = candidate
                    audioStepUs = estimateStepUs(candidate.second, isAudio = true)
                } catch (e: Exception) {
                    Log.w(TAG, "Skipping incompatible audio format: ${e.message}")
                    candidate.first.release()
                    extractors.remove(candidate.first)
                }
            }

            muxer.start()
            val bufferHolder = arrayOf(ByteBuffer.allocateDirect(INITIAL_BUFFER_SIZE))
            val info = MediaCodec.BufferInfo()

            val videoWritten = writeTrackMonotonic(
                extractor = video.first,
                outTrack = videoOut,
                bufferHolder = bufferHolder,
                info = info,
                muxer = muxer,
                initialFrameStepUs = videoStepUs
            )
            val maxAudioPtsUs = if (videoWritten.lastPtsUs > 0) {
                videoWritten.lastPtsUs + 2_000_000L
            } else {
                null
            }
            var audioWritten = 0
            if (audio != null) {
                audioWritten = writeTrackMonotonic(
                    extractor = audio.first,
                    outTrack = audioOut,
                    bufferHolder = bufferHolder,
                    info = info,
                    muxer = muxer,
                    initialFrameStepUs = audioStepUs,
                    maxAllowedPtsUs = maxAudioPtsUs
                ).samples
            }

            muxer.stop()
            val totalWritten = videoWritten.samples + audioWritten
            if (videoWritten.samples <= 0 || totalWritten <= 0 || out.length() <= 0L) {
                Log.w(TAG, "Remux produced 0 video samples or empty file for $outputPath")
                return false
            }

            if (expectedDurationMs != null && expectedDurationMs > 10_000L) {
                val actualMs = max(readMp4DurationMs(outputPath), videoWritten.lastPtsUs / 1000L)
                if (!isDurationPlausible(actualMs, expectedDurationMs)) {
                    Log.w(
                        TAG,
                        "muxSingleFiles duration out of range (${actualMs}ms vs expected ${expectedDurationMs}ms)"
                    )
                    return false
                }
            }

            success = true
            return true
        } catch (e: Exception) {
            Log.w(TAG, "muxSingleFiles failed: ${e.message}", e)
            return false
        } finally {
            try {
                muxer?.release()
            } catch (_: Exception) {
            }
            extractors.forEach {
                try {
                    it.release()
                } catch (_: Exception) {
                }
            }
            if (!success) {
                try {
                    File(outputPath).delete()
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun muxSegmentLists(
        videoSegments: List<String>,
        audioSegments: List<String>?,
        outputPath: String,
        expectedDurationMs: Long?,
        onProgress: ((Double) -> Unit)? = null
    ): Boolean {
        val firstVideo = videoSegments.firstOrNull { File(it).exists() } ?: return false
        var muxer: MediaMuxer? = null
        var probeVideoExt: MediaExtractor? = null
        var probeAudioExt: MediaExtractor? = null
        var success = false

        try {
            val out = File(outputPath)
            out.parentFile?.mkdirs()
            if (out.exists()) out.delete()

            val probeList = mutableListOf<MediaExtractor>()
            var videoProbe: Pair<MediaExtractor, MediaFormat>? = null
            for (seg in videoSegments) {
                if (!File(seg).exists()) continue
                val opened = try {
                    openTrack(seg, "video/", probeList)
                } catch (e: Exception) {
                    Log.w(TAG, "Skipping unreadable video probe segment $seg: ${e.message}")
                    null
                }
                if (opened != null) {
                    videoProbe = opened
                    break
                }
            }
            if (videoProbe == null) return false
            probeVideoExt = videoProbe.first
            val videoStepDefaultUs = estimateStepUs(videoProbe.second, isAudio = false)

            muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            val videoOut = muxer.addTrack(videoProbe.second)

            val hasSeparateAudio = !audioSegments.isNullOrEmpty()
            val audioCandidates = if (hasSeparateAudio) audioSegments!! else videoSegments
            var audioOut = -1
            var audioStepDefaultUs = 21_333L
            for (seg in audioCandidates.take(5)) {
                if (!File(seg).exists()) continue
                val audioProbe = try {
                    openTrack(seg, "audio/", probeList)
                } catch (_: Exception) {
                    null
                }
                if (audioProbe != null) {
                    try {
                        audioOut = muxer.addTrack(audioProbe.second)
                        audioStepDefaultUs = estimateStepUs(audioProbe.second, isAudio = true)
                        probeAudioExt = audioProbe.first
                        break
                    } catch (_: Exception) {
                        audioProbe.first.release()
                    }
                }
            }

            probeVideoExt.release()
            probeVideoExt = null
            probeAudioExt?.release()
            probeAudioExt = null

            muxer.start()
            val bufferHolder = arrayOf(ByteBuffer.allocateDirect(INITIAL_BUFFER_SIZE))
            val info = MediaCodec.BufferInfo()

            // Progress weights: video dominates; audio gets a small slice
            // only when an audio track was actually found.
            val videoProgressWeight = if (audioOut != -1) 0.85 else 1.0
            val audioProgressWeight = if (audioOut != -1) 0.15 else 0.0

            var videoSamples = 0
            var videoSegsWritten = 0
            var videoOffsetUs = 0L
            var videoLastPts = -1L
            var videoFirstBase: Long? = null
            var videoLastRawPts: Long? = null
            var videoStepUs = videoStepDefaultUs

            for (vi in videoSegments.indices) {
                val seg = videoSegments[vi]
                val list = mutableListOf<MediaExtractor>()
                try {
                    val opened = openTrack(seg, "video/", list) ?: continue
                    val res = writeTrackMonotonic(
                        extractor = opened.first,
                        outTrack = videoOut,
                        bufferHolder = bufferHolder,
                        info = info,
                        muxer = muxer,
                        initialOffsetUs = videoOffsetUs,
                        initialLastPtsUs = videoLastPts,
                        firstSampleBaseRef = videoFirstBase,
                        initialLastRawPtsUs = videoLastRawPts,
                        initialFrameStepUs = videoStepUs
                    )
                    videoSamples += res.samples
                    if (res.samples > 0) videoSegsWritten++
                    videoOffsetUs = res.offsetUs
                    videoLastPts = res.lastPtsUs
                    videoFirstBase = res.firstRawPtsUs
                    videoLastRawPts = res.lastRawPtsUs
                    videoStepUs = res.frameStepUs
                } catch (e: Exception) {
                    Log.w(TAG, "Skipping corrupt video segment $seg: ${e.message}")
                } finally {
                    list.forEach { try { it.release() } catch (_: Exception) {} }
                    onProgress?.invoke(
                        videoProgressWeight * (vi + 1).toDouble() / videoSegments.size
                    )
                }
            }

            // Reject silently truncated output: if too many segments failed to
            // yield video samples the MP4 would be missing chunks even when the
            // duration check still passes.
            if (videoSegsWritten * 10 < videoSegments.size * 9) {
                Log.w(
                    TAG,
                    "muxSegmentLists coverage too low ($videoSegsWritten/${videoSegments.size} segments)"
                )
                return false
            }

            val maxAudioPtsUs = if (videoLastPts > 0) videoLastPts + 2_000_000L else null

            if (audioOut != -1) {
                val aSegs = if (hasSeparateAudio && audioSegments != null) {
                    audioSegments
                } else {
                    videoSegments
                }
                var audioOffsetUs = 0L
                var audioLastPts = -1L
                var audioFirstBase: Long? = null
                var audioLastRawPts: Long? = null
                var audioStepUs = audioStepDefaultUs

                for (ai in aSegs.indices) {
                    val seg = aSegs[ai]
                    val list = mutableListOf<MediaExtractor>()
                    try {
                        val opened = openTrack(seg, "audio/", list) ?: continue
                        val res = writeTrackMonotonic(
                            extractor = opened.first,
                            outTrack = audioOut,
                            bufferHolder = bufferHolder,
                            info = info,
                            muxer = muxer,
                            initialOffsetUs = audioOffsetUs,
                            initialLastPtsUs = audioLastPts,
                            firstSampleBaseRef = audioFirstBase,
                            initialLastRawPtsUs = audioLastRawPts,
                            initialFrameStepUs = audioStepUs,
                            maxAllowedPtsUs = maxAudioPtsUs
                        )
                        audioOffsetUs = res.offsetUs
                        audioLastPts = res.lastPtsUs
                        audioFirstBase = res.firstRawPtsUs
                        audioLastRawPts = res.lastRawPtsUs
                        audioStepUs = res.frameStepUs
                    } catch (e: Exception) {
                        Log.w(TAG, "Skipping corrupt audio segment $seg: ${e.message}")
                    } finally {
                        list.forEach { try { it.release() } catch (_: Exception) {} }
                        onProgress?.invoke(
                            videoProgressWeight +
                                audioProgressWeight * (ai + 1).toDouble() / aSegs.size
                        )
                    }
                }
            }

            muxer.stop()
            val actualMs = readMp4DurationMs(outputPath)
            Log.i(
                TAG,
                "muxSegmentLists completed ($videoSamples video samples, actual=${actualMs}ms, expected=${expectedDurationMs}ms)"
            )
            if (expectedDurationMs != null &&
                expectedDurationMs > 10_000L &&
                !isDurationPlausible(actualMs, expectedDurationMs)
            ) {
                Log.w(
                    TAG,
                    "muxSegmentLists duration out of range (${actualMs}ms vs expected ${expectedDurationMs}ms)"
                )
                return false
            }
            success = videoSamples > 0 && out.length() > 0L
            return success
        } catch (e: Exception) {
            Log.w(TAG, "muxSegmentLists failed: ${e.message}", e)
            return false
        } finally {
            try { probeVideoExt?.release() } catch (_: Exception) {}
            try { probeAudioExt?.release() } catch (_: Exception) {}
            try { muxer?.release() } catch (_: Exception) {}
            if (!success) {
                try { File(outputPath).delete() } catch (_: Exception) {}
            }
        }
    }

    private fun estimateStepUs(format: MediaFormat, isAudio: Boolean): Long {
        if (!isAudio && format.containsKey(MediaFormat.KEY_FRAME_RATE)) {
            val fps = try {
                format.getInteger(MediaFormat.KEY_FRAME_RATE).toDouble()
            } catch (_: Exception) {
                try {
                    format.getFloat(MediaFormat.KEY_FRAME_RATE).toDouble()
                } catch (_: Exception) {
                    0.0
                }
            }
            if (fps in 10.0..120.0) {
                return (1_000_000.0 / fps).toLong().coerceIn(8_000L, 100_000L)
            }
        }
        if (isAudio && format.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
            val sr = try {
                format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } catch (_: Exception) {
                0
            }
            if (sr in 8_000..192_000) {
                return (1024L * 1_000_000L / sr).coerceIn(5_000L, 64_000L)
            }
        }
        return if (isAudio) 21_333L else 33_333L
    }

    private fun readMp4DurationMs(path: String): Long {
        val extractor = MediaExtractor()
        return try {
            extractor.setDataSource(path)
            var maxUs = 0L
            for (i in 0 until extractor.trackCount) {
                val fmt = extractor.getTrackFormat(i)
                if (fmt.containsKey(MediaFormat.KEY_DURATION)) {
                    maxUs = max(maxUs, fmt.getLong(MediaFormat.KEY_DURATION))
                }
            }
            maxUs / 1000L
        } catch (_: Exception) {
            0L
        } finally {
            try { extractor.release() } catch (_: Exception) {}
        }
    }

    private fun openTrack(
        path: String,
        mimePrefix: String,
        extractors: MutableList<MediaExtractor>
    ): Pair<MediaExtractor, MediaFormat>? {
        if (!File(path).exists()) return null
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(path)
            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith(mimePrefix)) {
                    extractor.selectTrack(i)
                    extractors.add(extractor)
                    return extractor to format
                }
            }
        } catch (_: Exception) {
        }
        extractor.release()
        return null
    }

    private data class TrackWriteResult(
        val samples: Int,
        val lastPtsUs: Long,
        val offsetUs: Long,
        val firstRawPtsUs: Long?,
        val lastRawPtsUs: Long?,
        val frameStepUs: Long
    )

    private fun writeTrackMonotonic(
        extractor: MediaExtractor,
        outTrack: Int,
        bufferHolder: Array<ByteBuffer>,
        info: MediaCodec.BufferInfo,
        muxer: MediaMuxer,
        initialOffsetUs: Long = 0L,
        initialLastPtsUs: Long = -1L,
        firstSampleBaseRef: Long? = null,
        initialLastRawPtsUs: Long? = null,
        initialFrameStepUs: Long = 33_333L,
        maxAllowedPtsUs: Long? = null
    ): TrackWriteResult {
        var samples = 0
        var lastPtsUs = initialLastPtsUs
        var firstRawPts: Long? = firstSampleBaseRef
        var offsetUs = initialOffsetUs
        var lastRawPts: Long? = initialLastRawPtsUs
        var frameStepUs = initialFrameStepUs

        while (true) {
            var buffer = bufferHolder[0]
            var size = try {
                extractor.readSampleData(buffer, 0)
            } catch (_: IllegalArgumentException) {
                val needed = max(buffer.capacity() * 2, 8 * 1024 * 1024)
                buffer = ByteBuffer.allocateDirect(needed)
                bufferHolder[0] = buffer
                extractor.readSampleData(buffer, 0)
            }
            if (size < 0) break

            val rawPts = extractor.sampleTime
            if (firstRawPts == null && rawPts >= 0) {
                firstRawPts = rawPts
                if (initialLastPtsUs < 0 && rawPts > 0) {
                    // Normalize timeline to start near 0 when first sample carries an MPEG-TS PCR offset
                    offsetUs = -rawPts
                }
            }

            if (lastRawPts != null && rawPts >= 0) {
                val rawDelta = rawPts - lastRawPts
                if (rawDelta in 5_000L..100_000L) {
                    frameStepUs = rawDelta
                }
            }

            val jumpThresholdUs = max(MIN_PTS_JUMP_THRESHOLD_US, frameStepUs * 8)
            // Detect timestamp resets and segment discontinuities relative to
            // the cadence of this track rather than allowing drift to accumulate.
            if (lastRawPts != null && rawPts >= 0) {
                val backwardJump = rawPts + jumpThresholdUs < lastRawPts ||
                    (lastPtsUs >= 0 && rawPts + offsetUs + jumpThresholdUs < lastPtsUs)
                val forwardJump = lastPtsUs >= 0 &&
                    (rawPts + offsetUs - lastPtsUs > jumpThresholdUs)
                if (backwardJump || forwardJump) {
                    val expectedNext = max(0L, lastPtsUs) + frameStepUs
                    offsetUs = expectedNext - rawPts
                }
            }
            if (rawPts >= 0) {
                lastRawPts = rawPts
            }

            var pts = if (rawPts >= 0) rawPts + offsetUs else max(0L, lastPtsUs + frameStepUs)
            if (pts < 0L) pts = 0L
            if (pts <= lastPtsUs) pts = lastPtsUs + frameStepUs

            if (maxAllowedPtsUs != null && pts > maxAllowedPtsUs) {
                break
            }

            info.offset = 0
            info.size = size
            info.presentationTimeUs = pts
            info.flags = if (extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0) {
                MediaCodec.BUFFER_FLAG_KEY_FRAME
            } else {
                0
            }
            muxer.writeSampleData(outTrack, buffer, info)
            lastPtsUs = pts
            samples++
            extractor.advance()
        }
        return TrackWriteResult(
            samples = samples,
            lastPtsUs = lastPtsUs,
            offsetUs = offsetUs,
            firstRawPtsUs = firstRawPts,
            lastRawPtsUs = lastRawPts,
            frameStepUs = frameStepUs
        )
    }

    private fun isDurationPlausible(actualMs: Long, expectedMs: Long): Boolean {
        if (actualMs <= 0L) return true
        val lowerBound = (expectedMs * (1.0 - DURATION_TOLERANCE)).toLong()
        val upperBound = (expectedMs * (1.0 + DURATION_TOLERANCE)).toLong()
        return actualMs in lowerBound..upperBound
    }
}
