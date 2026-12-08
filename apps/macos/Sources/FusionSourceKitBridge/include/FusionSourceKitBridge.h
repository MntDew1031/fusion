#ifndef FUSION_SOURCEKIT_BRIDGE_H
#define FUSION_SOURCEKIT_BRIDGE_H
#include <stdint.h>
#include <stddef.h>

// Minimal dynamic ABI boundary, verified against the installed Apple sourcekitd.h.
// This target does not link or bundle a toolchain framework. The reviewed native
// launcher must validate the library identity before a helper uses this API.
typedef struct FusionSKClient FusionSKClient;
typedef struct { uint64_t data[3]; } FusionSKValue;
int fusion_sk_open(const char *library_path, FusionSKClient **client);
void fusion_sk_close(FusionSKClient *client);
int fusion_sk_request(FusionSKClient *client, const char *yaml, void **response);
void fusion_sk_dispose(FusionSKClient *client, void *response);
FusionSKValue fusion_sk_value(FusionSKClient *client, void *response);
FusionSKValue fusion_sk_member(FusionSKClient *client, FusionSKValue value, const char *key);
int fusion_sk_type(FusionSKClient *client, FusionSKValue value);
size_t fusion_sk_count(FusionSKClient *client, FusionSKValue value);
FusionSKValue fusion_sk_at(FusionSKClient *client, FusionSKValue value, size_t index);
int64_t fusion_sk_integer(FusionSKClient *client, FusionSKValue value);
size_t fusion_sk_string_length(FusionSKClient *client, FusionSKValue value);
const char *fusion_sk_string_pointer(FusionSKClient *client, FusionSKValue value);
#endif
