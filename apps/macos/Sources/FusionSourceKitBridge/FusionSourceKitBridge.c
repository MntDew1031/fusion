#include "FusionSourceKitBridge.h"
#include <dlfcn.h>
#include <stdbool.h>
#include <stdlib.h>

// sourcekitd's public C variant ABI contains three uint64_t values. Values borrow
// response storage; callers must normalize/copy bounded fields before disposal.
_Static_assert(sizeof(FusionSKValue) == 24, "Unexpected SourceKit variant ABI");
struct FusionSKClient {
    void *library;
    void (*initialize)(void);
    void (*shutdown)(void);
    void *(*uid)(const char *);
    size_t (*uid_length)(void *);
    const char *(*uid_pointer)(void *);
    void *(*create)(const char *, char **);
    void (*release)(void *);
    void *(*send)(void *);
    bool (*is_error)(void *);
    void (*dispose)(void *);
    FusionSKValue (*value)(void *);
    FusionSKValue (*member)(FusionSKValue, void *);
    int (*type)(FusionSKValue);
    size_t (*count)(FusionSKValue);
    FusionSKValue (*at)(FusionSKValue, size_t);
    int64_t (*integer)(FusionSKValue);
    size_t (*string_length)(FusionSKValue);
    const char *(*string_pointer)(FusionSKValue);
    void *(*variant_uid)(FusionSKValue);
};

#define LOAD(member, symbol) do { \
    *(void **)(&c->member) = dlsym(c->library, symbol); \
    if (!c->member) { dlclose(c->library); free(c); return 2; } \
} while (0)

int fusion_sk_open(const char *path, FusionSKClient **output) {
    if (!path || !output) return 1;
    *output = NULL;
    FusionSKClient *c = calloc(1, sizeof(*c));
    if (!c) return 1;
    c->library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!c->library) { free(c); return 2; }
    LOAD(initialize, "sourcekitd_initialize");
    LOAD(shutdown, "sourcekitd_shutdown");
    LOAD(uid, "sourcekitd_uid_get_from_cstr");
    LOAD(uid_length, "sourcekitd_uid_get_length");
    LOAD(uid_pointer, "sourcekitd_uid_get_string_ptr");
    LOAD(create, "sourcekitd_request_create_from_yaml");
    LOAD(release, "sourcekitd_request_release");
    LOAD(send, "sourcekitd_send_request_sync");
    LOAD(is_error, "sourcekitd_response_is_error");
    LOAD(dispose, "sourcekitd_response_dispose");
    LOAD(value, "sourcekitd_response_get_value");
    LOAD(member, "sourcekitd_variant_dictionary_get_value");
    LOAD(type, "sourcekitd_variant_get_type");
    LOAD(count, "sourcekitd_variant_array_get_count");
    LOAD(at, "sourcekitd_variant_array_get_value");
    LOAD(integer, "sourcekitd_variant_int64_get_value");
    LOAD(string_length, "sourcekitd_variant_string_get_length");
    LOAD(string_pointer, "sourcekitd_variant_string_get_ptr");
    LOAD(variant_uid, "sourcekitd_variant_uid_get_value");
    c->initialize(); *output = c; return 0;
}
void fusion_sk_close(FusionSKClient *c) {
    if (!c) return;
    c->shutdown();
    // Toolchain shutdown may retain process-global resources. The helper exits
    // after shutdown; do not dlclose code that could still have global callbacks.
    free(c);
}
int fusion_sk_request(FusionSKClient *c, const char *yaml, void **output) {
    if (!c || !yaml || !output) return 1;
    *output = NULL;
    char *error = NULL;
    void *request = c->create(yaml, &error);
    free(error);
    if (!request) return 3;
    void *response = c->send(request);
    c->release(request);
    if (!response) return 4;
    if (c->is_error(response)) { c->dispose(response); return 4; }
    *output = response; return 0;
}
void fusion_sk_dispose(FusionSKClient *c, void *r) { if (c && r) c->dispose(r); }
FusionSKValue fusion_sk_value(FusionSKClient *c, void *r) { return c->value(r); }
FusionSKValue fusion_sk_member(FusionSKClient *c, FusionSKValue v, const char *key) {
    if (c->type(v) != 1) return (FusionSKValue){{0,0,0}};
    return c->member(v, c->uid(key));
}
int fusion_sk_type(FusionSKClient *c, FusionSKValue v) { return c->type(v); }
size_t fusion_sk_count(FusionSKClient *c, FusionSKValue v) { return c->type(v) == 2 ? c->count(v) : 0; }
FusionSKValue fusion_sk_at(FusionSKClient *c, FusionSKValue v, size_t index) {
    if (c->type(v) != 2 || index >= c->count(v)) return (FusionSKValue){{0,0,0}};
    return c->at(v,index);
}
int64_t fusion_sk_integer(FusionSKClient *c, FusionSKValue v) { return c->type(v) == 3 ? c->integer(v) : 0; }
size_t fusion_sk_string_length(FusionSKClient *c, FusionSKValue v) {
    if (c->type(v) == 4) return c->string_length(v);
    if (c->type(v) == 5) { void *uid = c->variant_uid(v); return uid ? c->uid_length(uid) : 0; }
    return 0;
}
const char *fusion_sk_string_pointer(FusionSKClient *c, FusionSKValue v) {
    if (c->type(v) == 4) return c->string_pointer(v);
    if (c->type(v) == 5) { void *uid = c->variant_uid(v); return uid ? c->uid_pointer(uid) : NULL; }
    return NULL;
}
