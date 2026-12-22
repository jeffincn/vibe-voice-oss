#ifndef VIBE_VOICE_SHERPA_ONNX_H
#define VIBE_VOICE_SHERPA_ONNX_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VVSherpaRecognizer VVSherpaRecognizer;

/// Create an offline SenseVoiceSmall recognizer backed by sherpa-onnx.
/// Returns NULL if initialization fails.
VVSherpaRecognizer *vv_sherpa_create_sense_voice(
    const char *model_path,
    const char *tokens_path,
    const char *language,
    int32_t use_itn,
    int32_t num_threads,
    const char *provider
);

/// Transcribe mono float PCM samples (`-1.0 ... 1.0`).
/// Caller must release the returned C string with `vv_sherpa_free_string`.
char *vv_sherpa_transcribe_pcm(
    VVSherpaRecognizer *handle,
    int32_t sample_rate,
    const float *samples,
    int32_t num_samples
);

void vv_sherpa_free_string(char *text);
void vv_sherpa_destroy(VVSherpaRecognizer *handle);

#ifdef __cplusplus
}
#endif

#endif /* VIBE_VOICE_SHERPA_ONNX_H */
