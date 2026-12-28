#ifndef PARACHUTE_ORT_SHIM_H
#define PARACHUTE_ORT_SHIM_H

#include "onnxruntime_c_api.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Loads `libonnxruntime.dylib` via `dlopen(RTLD_NODELETE)` and resolves the `OrtApi` vtable cleanly.
/// Returns NULL if the library cannot be loaded or the requested API version is unsupported.
/// Writes the negotiated API version (>= 18) to `out_api_version` if non-NULL.
const OrtApi* parachute_ort_load_api(const char* dylib_path, uint32_t* out_api_version);
uint32_t parachute_ort_api_version(void);

/// Small C wrappers for OrtApi calls that simplify Swift interop (error message extraction & tensor creation).
const char* parachute_ort_status_message(const OrtApi* api, OrtStatus* status);

#ifdef __cplusplus
}
#endif

#endif
