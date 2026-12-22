#include "VibeVoiceSherpaOnnx.h"

#include <stdlib.h>
#include <string.h>

#include "sherpa-onnx/c-api/c-api.h"

struct VVSherpaRecognizer {
    const SherpaOnnxOfflineRecognizer *recognizer;
};

VVSherpaRecognizer *vv_sherpa_create_sense_voice(
    const char *model_path,
    const char *tokens_path,
    const char *language,
    int32_t use_itn,
    int32_t num_threads,
    const char *provider
) {
    if (!model_path || !tokens_path) {
        return NULL;
    }

    SherpaOnnxOfflineRecognizerConfig cfg;
    memset(&cfg, 0, sizeof(cfg));

    cfg.feat_config.sample_rate = 16000;
    cfg.feat_config.feature_dim = 80;

    cfg.model_config.sense_voice.model = model_path;
    cfg.model_config.sense_voice.language = (language && language[0] != '\0') ? language : "auto";
    cfg.model_config.sense_voice.use_itn = use_itn ? 1 : 0;

    cfg.model_config.tokens = tokens_path;
    cfg.model_config.num_threads = num_threads > 0 ? num_threads : 2;
    cfg.model_config.provider = (provider && provider[0] != '\0') ? provider : "cpu";
    cfg.model_config.debug = 0;

    cfg.decoding_method = "greedy_search";

    const SherpaOnnxOfflineRecognizer *recognizer = SherpaOnnxCreateOfflineRecognizer(&cfg);
    if (!recognizer) {
        return NULL;
    }

    VVSherpaRecognizer *handle = (VVSherpaRecognizer *)calloc(1, sizeof(VVSherpaRecognizer));
    if (!handle) {
        SherpaOnnxDestroyOfflineRecognizer(recognizer);
        return NULL;
    }
    handle->recognizer = recognizer;
    return handle;
}

char *vv_sherpa_transcribe_pcm(
    VVSherpaRecognizer *handle,
    int32_t sample_rate,
    const float *samples,
    int32_t num_samples
) {
    if (!handle || !handle->recognizer || !samples || num_samples <= 0) {
        return NULL;
    }

    const SherpaOnnxOfflineStream *stream = SherpaOnnxCreateOfflineStream(handle->recognizer);
    if (!stream) {
        return NULL;
    }

    SherpaOnnxAcceptWaveformOffline(stream, sample_rate, samples, num_samples);
    SherpaOnnxDecodeOfflineStream(handle->recognizer, stream);

    const SherpaOnnxOfflineRecognizerResult *result = SherpaOnnxGetOfflineStreamResult(stream);
    char *copy = NULL;
    if (result && result->text) {
        copy = strdup(result->text);
    }

    if (result) {
        SherpaOnnxDestroyOfflineRecognizerResult(result);
    }
    SherpaOnnxDestroyOfflineStream(stream);
    return copy;
}

void vv_sherpa_free_string(char *text) {
    if (text) {
        free(text);
    }
}

void vv_sherpa_destroy(VVSherpaRecognizer *handle) {
    if (!handle) {
        return;
    }
    if (handle->recognizer) {
        SherpaOnnxDestroyOfflineRecognizer(handle->recognizer);
        handle->recognizer = NULL;
    }
    free(handle);
}
