#include "MP3Encoder.h"
#include "lame.h"
void *QLMP3Create(int inputRate, int outputRate, int bitrate) {
    lame_t encoder = lame_init();
    if (!encoder) return 0;
    lame_set_in_samplerate(encoder, inputRate);
    lame_set_out_samplerate(encoder, outputRate);
    lame_set_num_channels(encoder, 1);
    lame_set_mode(encoder, MONO);
    lame_set_brate(encoder, bitrate);
    lame_set_quality(encoder, 5);
    if (lame_init_params(encoder) < 0) { lame_close(encoder); return 0; }
    return encoder;
}
int QLMP3Encode(void *encoder, const short *samples, int count, unsigned char *output, int capacity) {
    return lame_encode_buffer((lame_t)encoder, samples, samples, count, output, capacity);
}
int QLMP3Finish(void *encoder, unsigned char *output, int capacity) { return lame_encode_flush((lame_t)encoder, output, capacity); }
void QLMP3Close(void *encoder) { if (encoder) lame_close((lame_t)encoder); }
