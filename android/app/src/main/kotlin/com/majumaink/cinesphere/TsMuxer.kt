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
 * - Single-stream TS (video + embedded audio inside [videoPath])
 * - Separate video and audio renditions ([audioPath])
 * - Discontinuous/reset PTS across concatenated segments (monotonic PTS sanitizer)
 * - Segment-by-segment fallback when concatenated MediaExtractor fails
 */
object TsMuxer {
    private const val TAG = "TsMuxer"
    private const val INITIAL_BUFFER_SIZE = 4 * 1024 * 1024

    fun mux(
        videoPath: String,
        audioPath: String?,
        outputPath: String,
        videoSegments: List<String>? = null,
        audioSegments: List<String>? = null
    ): Boolean {
        if (muxSingleFiles(videoPath, audioPath, outputPath)) {
            return true
        }
        if (!videoSegments.isNullOrEmpty()) {
            Log.w(TAG, "Concatenated mux failed; trying segment-by-segment remux (${videoSegments.size} segments)")
            return muxSegmentLists(videoSegments, audioSegments, outputPath)
        }
        return false
    }

    private fun muxSingleFiles(
        videoPath: String,
        audioPath: String?,
        outputPath: String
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

            // Look for audio in explicit audioPath first; fall back to videoPath
            // when video and audio are muxed into a single TS stream.
            var audio: Pair<MediaExtractor, MediaFormat>? = null
            var audioOut = -1
            val audioSourcePath = audioPath ?: videoPath
            val candidate = openTrack(audioSourcePath, "audio/", extractors)
            if (candidate != null) {
                try {
                    audioOut = muxer.addTrack(candidate.second)
                    audio = candidate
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
                frameStepUs = 33_333L
            )
            var audioWritten = 0
            if (audio != null) {
                audioWritten = writeTrackMonotonic(
                    extractor = audio.first,
                    outTrack = audioOut,
                    bufferHolder = bufferHolder,
                    info = info,
                    muxer = muxer,
                    frameStepUs = 21_333L
                ).samples
            }

            muxer.stop()
            val totalWritten = videoWritten.samples + audioWritten
            success = videoWritten.samples > 0 && totalWritten > 0 && out.length() > 0
            if (!success) {
                Log.w(TAG, "Remux produced 0 video samples or empty file for $outputPath")
            }
            return success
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
        outputPath: String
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
            val videoProbe = openTrack(firstVideo, "video/", probeList) ?: return false
            probeVideoExt = videoProbe.first

            muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            val videoOut = muxer.addTrack(videoProbe.second)

            val separateAudio = !audioSegments.isNullOrEmpty()
            val firstAudio = if (separateAudio) {
                audioSegments!!.firstOrNull { File(it).exists() }
            } else {
                firstVideo
            }
            var audioOut = -1
            if (firstAudio != null) {
                val audioProbe = openTrack(firstAudio, "audio/", probeList)
                if (audioProbe != null) {
                    try {
                        audioOut = muxer.addTrack(audioProbe.second)
                        probeAudioExt = audioProbe.first
                    } catch (_: Exception) {
                        audioProbe.first.release()
                    }
                }
            }

            probeVideoExt?.release()
            probeVideoExt = null
            probeAudioExt?.release()
            probeAudioExt = null

            muxer.start()
            val bufferHolder = arrayOf(ByteBuffer.allocateDirect(INITIAL_BUFFER_SIZE))
            val info = MediaCodec.BufferInfo()

            var videoSamples = 0
            var videoOffsetUs = 0L
            var videoLastPts = -1L
            var videoFirstBase: Long? = null
            var videoLastRawPts: Long? = null

            for (seg in videoSegments) {
                val list = mutableListOf<MediaExtractor>()
                val opened = openTrack(seg, "video/", list) ?: continue
                try {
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
                        frameStepUs = 33_333L
                    )
                    videoSamples += res.samples
                    videoOffsetUs = res.offsetUs
                    videoLastPts = res.lastPtsUs
                    videoFirstBase = res.firstRawPtsUs
                    videoLastRawPts = res.lastRawPtsUs
                } finally {
                    list.forEach { try { it.release() } catch (_: Exception) {} }
                }
            }

            if (audioOut != -1) {
                val aSegs = if (separateAudio) audioSegments!! else videoSegments
                var audioOffsetUs = 0L
                var audioLastPts = -1L
                var audioFirstBase: Long? = null
                var audioLastRawPts: Long? = null

                for (seg in aSegs) {
                    val list = mutableListOf<MediaExtractor>()
                    val opened = openTrack(seg, "audio/", list) ?: continue
                    try {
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
                            frameStepUs = 21_333L
                        )
                        audioOffsetUs = res.offsetUs
                        audioLastPts = res.lastPtsUs
                        audioFirstBase = res.firstRawPtsUs
                        audioLastRawPts = res.lastRawPtsUs
                    } finally {
                        list.forEach { try { it.release() } catch (_: Exception) {} }
                    }
                }
            }

            muxer.stop()
            success = videoSamples > 0 && out.length() > 0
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
        val lastRawPtsUs: Long?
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
        frameStepUs: Long = 33_333L
    ): TrackWriteResult {
        var samples = 0
        var lastPtsUs = initialLastPtsUs
        var firstRawPts: Long? = firstSampleBaseRef
        var offsetUs = initialOffsetUs
        var lastRawPts: Long? = initialLastRawPtsUs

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
                    // Normalize timeline to start near 0 when first sample carries a huge MPEG-TS PCR offset
                    offsetUs = -rawPts
                }
            }

            // Detect backward PTS jump / segment discontinuity across concatenated streams or segments
            if (lastRawPts != null && rawPts >= 0 &&
                (rawPts + 500_000L < lastRawPts || (lastPtsUs >= 0 && rawPts + offsetUs + 500_000L < lastPtsUs))
            ) {
                val expectedNext = max(0L, lastPtsUs) + frameStepUs
                offsetUs = expectedNext - rawPts
            }
            if (rawPts >= 0) {
                lastRawPts = rawPts
            }

            var pts = if (rawPts >= 0) rawPts + offsetUs else max(0L, lastPtsUs + 1L)
            if (pts < 0L) pts = 0L
            if (pts <= lastPtsUs) pts = lastPtsUs + 1L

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
            lastRawPtsUs = lastRawPts
        )
    }
}
