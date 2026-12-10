/*
 * LC3 decoding for Dart FFI.
 *
 * The JNI entry points in liblc3.cpp are reached through a MethodChannel that
 * only MainActivity registers, so only the interface engine could decode. The
 * background service runs its own Flutter engine, and audio from the glasses
 * arrives wherever the Bluetooth link is held — often there, with the
 * interface closed. These functions are called straight from Dart through
 * dart:ffi, which works the same in every engine and every isolate: there is
 * no channel to register.
 *
 * They also keep the decoder alive between calls. A stream decoded in chunks
 * with a fresh decoder per chunk loses the overlap and the pitch history at
 * every boundary; one decoder per stream does not, and can conceal a frame
 * that never arrived instead of skipping it.
 *
 * The glasses send 10 ms frames at 16 kHz, mono. Frame size in bytes is the
 * caller's: the glasses use 20.
 */

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "include/lc3.h"

#define G1X_EXPORT __attribute__((visibility("default"))) __attribute__((used))

#define G1X_FRAME_US 10000
#define G1X_SAMPLE_RATE 16000

/* Samples in one decoded frame: 160. */
G1X_EXPORT int g1x_lc3_frame_samples(void) {
    return lc3_frame_samples(G1X_FRAME_US, G1X_SAMPLE_RATE);
}

/* A decoder for one stream, or NULL. Free it with g1x_lc3_decoder_free. */
G1X_EXPORT void *g1x_lc3_decoder_new(void) {
    unsigned size = lc3_decoder_size(G1X_FRAME_US, G1X_SAMPLE_RATE);
    if (size == 0) return NULL;

    void *mem = malloc(size);
    if (mem == NULL) return NULL;

    /* liblc3 lays the decoder out at the start of the memory it is given,
     * so the handle and the allocation are the same pointer. */
    lc3_decoder_t decoder =
        lc3_setup_decoder(G1X_FRAME_US, G1X_SAMPLE_RATE, 0, mem);
    if (decoder == NULL) {
        free(mem);
        return NULL;
    }
    return (void *)decoder;
}

G1X_EXPORT void g1x_lc3_decoder_free(void *decoder) {
    free(decoder);
}

/*
 * Decodes `frames` consecutive frames of `frame_bytes` each from `in` into
 * `pcm`, which must hold frames * g1x_lc3_frame_samples() 16-bit samples.
 *
 * With `in` NULL, conceals `frames` lost frames instead: liblc3 extrapolates
 * from what it decoded last and fades out. `frame_bytes` is still the size
 * the stream's frames have.
 *
 * Returns how many frames were concealed rather than decoded (a corrupt
 * frame is concealed too), or -1 if the arguments are unusable — in which
 * case `pcm` is left untouched.
 */
G1X_EXPORT int g1x_lc3_decode(void *decoder, const uint8_t *in,
                              int frame_bytes, int frames, int16_t *pcm) {
    if (decoder == NULL || pcm == NULL || frames < 0) return -1;
    /* Checked for concealment too: the long-term postfilter picks its gain
     * from the frame size, lost frame or not. */
    if (frame_bytes < LC3_MIN_FRAME_BYTES || frame_bytes > LC3_MAX_FRAME_BYTES)
        return -1;

    const int samples = g1x_lc3_frame_samples();
    int concealed = 0;

    for (int i = 0; i < frames; i++) {
        const uint8_t *frame = in == NULL ? NULL : in + (size_t)i * frame_bytes;
        int ret = lc3_decode((lc3_decoder_t)decoder, frame, frame_bytes,
                             LC3_PCM_FORMAT_S16, pcm + (size_t)i * samples, 1);
        if (ret < 0) {
            /* Only for bad arguments, which were checked above; silence
             * rather than whatever the buffer held. */
            memset(pcm + (size_t)i * samples, 0, (size_t)samples * sizeof(int16_t));
            concealed++;
        } else if (ret > 0) {
            concealed++;
        }
    }
    return concealed;
}
