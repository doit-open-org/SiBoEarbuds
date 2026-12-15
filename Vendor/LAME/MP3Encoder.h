#pragma once
#ifdef __cplusplus
extern "C" {
#endif
void *QLMP3Create(int inputRate, int outputRate, int bitrate);
int QLMP3Encode(void *encoder, const short *samples, int count, unsigned char *output, int capacity);
int QLMP3Finish(void *encoder, unsigned char *output, int capacity);
void QLMP3Close(void *encoder);
#ifdef __cplusplus
}
#endif
