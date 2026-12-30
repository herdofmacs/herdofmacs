#ifndef HERDOFMACS_PROCESS_H
#define HERDOFMACS_PROCESS_H
#include <stddef.h>
// Set by HERD_VERSION in the build environment; see Package.swift.
const char *mv_version(void);
// `disclaim` starts the child without this app's macOS permissions, or fails with -ENOTSUP.
int mv_run(const char *executable, char *const argv[], char *const envp[],
           const char *directory, int output_fd, double timeout, int interactive,
           int disclaim, int *timed_out);
// Memory-only stdout capture. Stderr is discarded; overflow fails closed.
int mv_capture(const char *executable, char *const argv[], char *const envp[],
               const char *directory, unsigned char *output, size_t capacity,
               size_t *output_size, double timeout);
// Memory-only stdin delivery. Both stdout and stderr are discarded.
int mv_send(const char *executable, char *const argv[], char *const envp[],
            const char *directory, const unsigned char *input, size_t input_size,
            double timeout);
// Terminal settings are restored before signals are forwarded; errors clear output.
int mv_read_password(int terminal_fd, const char *prompt, unsigned char *output,
                     size_t capacity, size_t *output_size);
void mv_install_signal_handlers(void);
int mv_cancelled(void);
void mv_request_reload(int signal_number);
int mv_take_reload(void);
// Boot and shutdown history, newest first. Returns the number of records.
typedef struct { int is_boot; double time; } mv_power_record;
int mv_power_records(mv_power_record *records, size_t capacity);
// Temperatures in °C from the System Management Controller: one key, or all of them when `key` is NULL.
typedef struct { char key[5]; double value; } mv_smc_reading;
int mv_smc_temperatures(const char *key, mv_smc_reading *readings, size_t capacity);
int mv_boot_id(char *output, size_t capacity);
// Call the watch once at launch; imminent then reports a shutdown under way.
void mv_watch_shutdown(void);
int mv_shutdown_imminent(void);
#endif
