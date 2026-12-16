#include <jni.h>
#include <opus.h>
#include <vector>

extern "C" JNIEXPORT jlong JNICALL
Java_io_wife_mobile_voice_Opus_encoder(JNIEnv *, jclass, jint rate, jint bitrate, jboolean voice) {
    int error = 0;
    OpusEncoder *encoder = opus_encoder_create(rate, 1, voice ? OPUS_APPLICATION_VOIP : OPUS_APPLICATION_AUDIO,
                                               &error);
    if (error != OPUS_OK) return 0;
    opus_encoder_ctl(encoder, OPUS_SET_BITRATE(bitrate));
    opus_encoder_ctl(encoder, OPUS_SET_INBAND_FEC(1));
    opus_encoder_ctl(encoder, OPUS_SET_PACKET_LOSS_PERC(10));
    return reinterpret_cast<jlong>(encoder);
}

extern "C" JNIEXPORT jbyteArray JNICALL
Java_io_wife_mobile_voice_Opus_encode(JNIEnv *env, jclass, jlong handle, jshortArray pcm) {
    jsize n = env->GetArrayLength(pcm);
    jshort *samples = env->GetShortArrayElements(pcm, nullptr);
    unsigned char out[1500];
    opus_int32 size = opus_encode(reinterpret_cast<OpusEncoder *>(handle), samples, n, out, sizeof out);
    env->ReleaseShortArrayElements(pcm, samples, JNI_ABORT);
    if (size < 0) return nullptr;
    jbyteArray result = env->NewByteArray(size);
    env->SetByteArrayRegion(result, 0, size, reinterpret_cast<jbyte *>(out));
    return result;
}

extern "C" JNIEXPORT jlong JNICALL
Java_io_wife_mobile_voice_Opus_decoder(JNIEnv *, jclass, jint rate, jint channels) {
    int error = 0;
    OpusDecoder *decoder = opus_decoder_create(rate, channels, &error);
    return error == OPUS_OK ? reinterpret_cast<jlong>(decoder) : 0;
}

// A lost frame (packet == null) is filled in by the decoder.
extern "C" JNIEXPORT jshortArray JNICALL
Java_io_wife_mobile_voice_Opus_decode(JNIEnv *env, jclass, jlong handle, jbyteArray packet, jint samples, jint channels) {
    std::vector<opus_int16> pcm(samples * channels);
    jbyte *data = packet ? env->GetByteArrayElements(packet, nullptr) : nullptr;
    int n = opus_decode(reinterpret_cast<OpusDecoder *>(handle), reinterpret_cast<unsigned char *>(data),
                        packet ? env->GetArrayLength(packet) : 0, pcm.data(), samples, 0);
    if (data) env->ReleaseByteArrayElements(packet, data, JNI_ABORT);
    if (n < 0) n = 0;
    n *= channels;
    jshortArray result = env->NewShortArray(n);
    env->SetShortArrayRegion(result, 0, n, pcm.data());
    return result;
}

extern "C" JNIEXPORT void JNICALL
Java_io_wife_mobile_voice_Opus_free(JNIEnv *, jclass, jlong handle, jboolean encoder) {
    if (encoder) opus_encoder_destroy(reinterpret_cast<OpusEncoder *>(handle));
    else opus_decoder_destroy(reinterpret_cast<OpusDecoder *>(handle));
}
