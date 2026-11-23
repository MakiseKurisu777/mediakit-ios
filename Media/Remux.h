#ifndef HLS_REMUX_H
#define HLS_REMUX_H

#include <stddef.h>

int hls_make_mp4(const char *input_path, const char *output_path, int external_audio,
                 double expected_duration, int (*cancelled)(void *), void *opaque,
                 char *message, size_t message_size);

#endif
