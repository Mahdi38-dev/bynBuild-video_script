package com.example.video_script_extractor

import android.media.MediaExtractor
import android.media.MediaMuxer
import android.media.MediaFormat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer

class MainActivity: FlutterActivity() {
    private val channelName = "video_script_extractor/audio"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                if (call.method != "extractAudio") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val input = call.argument<String>("input")
                val output = call.argument<String>("output")
                if (input.isNullOrBlank() || output.isNullOrBlank()) {
                    result.error("ARGS", "مسار الملف غير صحيح", null)
                    return@setMethodCallHandler
                }
                try {
                    extractAudio(input, output)
                    result.success(true)
                } catch (e: Exception) {
                    result.error("EXTRACT", e.message ?: "تعذر استخراج الصوت", null)
                }
            }
    }

    private fun extractAudio(input: String, output: String) {
        val extractor = MediaExtractor()
        var muxer: MediaMuxer? = null
        try {
            extractor.setDataSource(input)
            var audioTrack = -1
            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: ""
                if (mime.startsWith("audio/")) {
                    audioTrack = i
                    break
                }
            }
            if (audioTrack < 0) throw IllegalArgumentException("الفيديو لا يحتوي على مسار صوتي.")
            extractor.selectTrack(audioTrack)
            File(output).parentFile?.mkdirs()
            muxer = MediaMuxer(output, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            val format = extractor.getTrackFormat(audioTrack)
            val muxTrack = muxer.addTrack(format)
            muxer.start()
            val buffer = ByteBuffer.allocate(1024 * 1024)
            val info = android.media.MediaCodec.BufferInfo()
            while (true) {
                buffer.clear()
                val size = extractor.readSampleData(buffer, 0)
                if (size < 0) break
                info.offset = 0
                info.size = size
                info.presentationTimeUs = extractor.sampleTime
                info.flags = extractor.sampleFlags
                muxer.writeSampleData(muxTrack, buffer, info)
                extractor.advance()
            }
            muxer.stop()
        } finally {
            try { muxer?.release() } catch (_: Exception) {}
            extractor.release()
        }
    }
}
