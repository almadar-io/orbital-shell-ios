#include <stdint.h>

typedef struct OrbitalKernelHandle OrbitalKernelHandle;

OrbitalKernelHandle *orbital_kernel_init(const char *resolved_schema_json, const char *client_id, const char *halves);
void orbital_kernel_destroy(OrbitalKernelHandle *handle);
int64_t orbital_kernel_post(OrbitalKernelHandle *handle, const char *message_json);
void orbital_kernel_run(OrbitalKernelHandle *handle, uint64_t now_ms);
void orbital_kernel_on_landed(OrbitalKernelHandle *handle, void (*told)(void *context), void *context);
char *orbital_kernel_take(OrbitalKernelHandle *handle);
void orbital_kernel_free_string(char *s);
int64_t orbital_kernel_outstanding_strings(void);
