package com.kotodl.kotodl

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.DataInputStream
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer

/** MPEG-TS -> MP4 without re-encoding, the job ffmpeg's `-c copy` does on desktop. */
object Remuxer {
    /** One open input file and where its tracks go in the output. */
    private class Input(val extractor: MediaExtractor) {
        val tracks = HashMap<Int, Int>() // extractor track -> muxer track
        var aac = -1 // extractor track whose samples may be ADTS
        var base = 0L // its first sample's time
        var offset = 0L // how long after the other input it starts
    }

    /** [audio] is the sound's own stream, when [src] carries only the picture. */
    fun remux(src: String, dest: String, audio: String? = null) {
        val part = File("$dest.part")
        val inputs = ArrayList<Input>()
        var muxer: MediaMuxer? = null
        var ok = false
        try {
            val out = MediaMuxer(part.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            muxer = out
            var haveVideo = false
            var haveAudio = false
            for (path in listOfNotNull(src, audio)) {
                val input = Input(MediaExtractor())
                inputs.add(input)
                input.extractor.setDataSource(path)
                for (i in 0 until input.extractor.trackCount) {
                    val format = input.extractor.getTrackFormat(i)
                    val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                    val isVideo = mime.startsWith("video/")
                    if (isVideo && !haveVideo || mime.startsWith("audio/") && !haveAudio) {
                        if (isVideo) haveVideo = true else haveAudio = true
                        input.extractor.selectTrack(i)
                        input.tracks[i] = out.addTrack(format)
                        if (mime == MediaFormat.MIMETYPE_AUDIO_AAC) input.aac = i
                    }
                }
                input.base = maxOf(0L, input.extractor.sampleTime) // samples come in time order
            }
            if (!haveVideo && !haveAudio) throw IOException("No audio or video track")
            if (audio != null && !haveAudio) throw IOException("No audio track")
            if (audio != null) {
                // The extractor counts each file from zero, which would lose the gap between them.
                val starts = listOf(firstPts(src), firstPts(audio))
                val earliest = starts.min()
                for ((input, start) in inputs.zip(starts)) input.offset = start - earliest
            }
            out.start()
            val buffer = ByteBuffer.allocateDirect(8 shl 20)
            val info = MediaCodec.BufferInfo()
            var lastAac = -1L
            while (true) {
                // whichever input is furthest behind goes next, so the tracks stay interleaved
                val input = inputs.filter { it.extractor.sampleTrackIndex >= 0 }
                    .minByOrNull { it.extractor.sampleTime - it.base + it.offset } ?: break
                val extractor = input.extractor
                val size = extractor.readSampleData(buffer, 0)
                if (size < 0) break
                val index = extractor.sampleTrackIndex
                val track = input.tracks.getValue(index)
                val start = maxOf(0L, extractor.sampleTime - input.base + input.offset)
                val key = extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0
                val flags = if (key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                val frames = if (index == input.aac) adtsFrames(buffer, size) else null
                if (frames == null) {
                    info.set(0, size, start, flags)
                    out.writeSampleData(track, buffer, info)
                } else {
                    for ((n, frame) in frames.withIndex()) {
                        // rounding can put a frame on top of the next sample's first one
                        lastAac = maxOf(start + n * 1024_000_000L / frame.rate, lastAac + 1)
                        info.set(frame.offset, frame.size, lastAac, flags)
                        out.writeSampleData(track, buffer, info)
                    }
                }
                extractor.advance()
            }
            out.stop()
            ok = true
        } finally {
            for (input in inputs) input.extractor.release()
            try {
                muxer?.release()
            } catch (e: IllegalStateException) {
                // stop() already failed; release() may complain too
            }
            if (!ok) part.delete()
        }
        if (!part.renameTo(File(dest))) throw IOException("Can't save $dest")
    }

    /** The first presentation time in a transport stream, in microseconds. */
    private fun firstPts(path: String): Long {
        val packet = ByteArray(188)
        fun byte(i: Int) = packet[i].toInt() and 0xFF
        DataInputStream(File(path).inputStream().buffered()).use { input ->
            repeat(20_000) {
                input.readFully(packet)
                if (byte(0) != 0x47 || byte(1) and 0x40 == 0 || byte(3) and 0x10 == 0) return@repeat
                val at = if (byte(3) and 0x20 != 0) 5 + byte(4) else 4 // skip the adaptation field
                if (at + 14 > 188 || byte(at) != 0 || byte(at + 1) != 0 || byte(at + 2) != 1) return@repeat
                if (byte(at + 3) !in 0xC0..0xEF || byte(at + 7) and 0x80 == 0) return@repeat
                val pts = (byte(at + 9).toLong() and 0x0E shl 29) or
                    (byte(at + 10).toLong() shl 22) or (byte(at + 11).toLong() and 0xFE shl 14) or
                    (byte(at + 12).toLong() shl 7) or (byte(at + 13).toLong() shr 1)
                return pts * 100 / 9 // 90 kHz ticks
            }
        }
        throw IOException("No timestamp in $path")
    }

    private class Frame(val offset: Int, val size: Int, val rate: Int)

    private val RATES = intArrayOf(96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350)

    /**
     * Android's TS extractor hands out AAC as several ADTS frames in one sample, headers
     * included. MP4 wants one bare frame per sample, or the file plays without sound.
     * Returns where each frame's payload sits, or null if the sample isn't ADTS.
     */
    private fun adtsFrames(data: ByteBuffer, size: Int): List<Frame>? {
        fun byte(i: Int) = data.get(i).toInt() and 0xFF
        val frames = ArrayList<Frame>()
        var at = 0
        while (at < size) {
            if (at + 7 > size || byte(at) != 0xFF || byte(at + 1) and 0xF6 != 0xF0) return null
            val header = if (byte(at + 1) and 1 == 1) 7 else 9 // 9 with a CRC
            val length = (byte(at + 3) and 3 shl 11) or (byte(at + 4) shl 3) or (byte(at + 5) shr 5)
            val rate = RATES.getOrNull(byte(at + 2) shr 2 and 0xF) ?: return null
            if (length <= header || at + length > size) return null
            frames.add(Frame(at + header, length - header, rate))
            at += length
        }
        return frames
    }
}
