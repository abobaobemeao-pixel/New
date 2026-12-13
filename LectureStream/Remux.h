#pragma once
#include <stdint.h>

// The app supplies only private local files in its staging directory.
int32_t CSRemux(const char *video, const char *audio, const char *output,
                int32_t (*cancelled)(void));
