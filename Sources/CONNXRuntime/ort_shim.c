#include "ort_shim.h"
#include <dlfcn.h>
#include <stddef.h>

typedef const OrtApiBase* (*OrtGetApiBaseFn)(void);

uint32_t piishield_ort_api_version(void) {
    return ORT_API_VERSION;
}

const OrtApi* piishield_ort_load_api(const char* dylib_path, uint32_t* out_api_version) {
    if (out_api_version) *out_api_version = 0;
    if (!dylib_path) return NULL;

    // Keep C++ libonnxruntime.dylib resident (RTLD_NODELETE) to avoid unsafe C++ thread_local /
    // protobuf static destructor crashes on macOS when toggling AI OFF/ON.
    // Releasing OrtSession/OrtEnv still reclaims 100% of model weights (~385MB).
    void* handle = dlopen(dylib_path, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE);
    if (!handle) return NULL;

    OrtGetApiBaseFn get_base = (OrtGetApiBaseFn)dlsym(handle, "OrtGetApiBase");
    if (!get_base) return NULL;

    const OrtApiBase* base = get_base();
    if (!base || !base->GetApi) return NULL;

    // All OrtApi functions used by SemanticPIIEngine (Env, Session, CpuMemoryInfo, CreateTensorWithDataAsOrtValue,
    // Run, GetTensorTypeAndShape, Release*) are ABI-stable since ORT API v1; negotiate down cleanly to v18+.
    uint32_t negotiated = ORT_API_VERSION;
    const OrtApi* api = base->GetApi(ORT_API_VERSION);
    if (!api) {
        for (uint32_t v = ORT_API_VERSION - 1; v >= 18; --v) {
            api = base->GetApi(v);
            if (api) {
                negotiated = v;
                break;
            }
        }
    }
    if (!api) return NULL;

    if (out_api_version) *out_api_version = negotiated;
    return api;
}

const char* piishield_ort_status_message(const OrtApi* api, OrtStatus* status) {
    if (!api || !status) return "";
    return api->GetErrorMessage(status);
}
