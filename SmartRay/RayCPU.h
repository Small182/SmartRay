#ifndef RAY_CPU_H
#define RAY_CPU_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
void ray_cpu_initialize(void);
void *ray_cpu_cancel_new(void);
void ray_cpu_cancel_set(void *flag);
void ray_cpu_cancel_free(void *flag);
// Returned UTF-8 string owned by caller; release with ray_cpu_string_free.
char *ray_cpu_generate(const char *model, const char *projector, const char *prompt,
                       const uint8_t *jpeg, size_t jpeg_len, int max_tokens,
                       int threads, void *flag, int *status);
void ray_cpu_string_free(char *text);
#ifdef __cplusplus
}
#endif
#endif
