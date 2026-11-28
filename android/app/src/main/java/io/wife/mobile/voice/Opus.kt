package io.wife.mobile.voice

/** libopus (app/src/main/cpp/wife.cpp). */
object Opus {
    init { System.loadLibrary("wife") }

    @JvmStatic external fun encoder(rate: Int, bitrate: Int, voice: Boolean): Long
    @JvmStatic external fun encode(handle: Long, pcm: ShortArray): ByteArray?
    fun decoder(rate: Int) = decoder(rate, 1)
    @JvmStatic external fun decoder(rate: Int, channels: Int): Long
    /** ``packet`` null: a lost frame, filled in by the decoder. */
    fun decode(handle: Long, packet: ByteArray?, samples: Int) = decode(handle, packet, samples, 1)
    @JvmStatic external fun decode(handle: Long, packet: ByteArray?, samples: Int, channels: Int): ShortArray
    @JvmStatic external fun free(handle: Long, encoder: Boolean)
}
