#include "CProcess.h"
#ifdef __APPLE__
#include <notify.h>
#include <sys/sysctl.h>
#include <utmpx.h>

int mv_power_records(mv_power_record *records, size_t capacity) {
    size_t count = 0;
    struct utmpx *entry;
    setutxent_wtmp(0); // newest first
    while (count < capacity && (entry = getutxent_wtmp())) {
        if (entry->ut_type != BOOT_TIME && entry->ut_type != SHUTDOWN_TIME) continue;
        records[count].is_boot = entry->ut_type == BOOT_TIME;
        records[count++].time = entry->ut_tv.tv_sec;
    }
    endutxent_wtmp();
    return (int)count;
}
int mv_boot_id(char *output, size_t capacity) {
    return sysctlbyname("kern.bootsessionuuid", output, &capacity, 0, 0);
}
// Posted by loginwindow once a shutdown or restart can no longer be cancelled.
static int shutdown_token = NOTIFY_TOKEN_INVALID;
void mv_watch_shutdown(void) {
    int changed;
    if (notify_register_check("com.apple.system.loginwindow.shutdownNoReturn", &shutdown_token) != NOTIFY_STATUS_OK)
        shutdown_token = NOTIFY_TOKEN_INVALID;
    else notify_check(shutdown_token, &changed); // the first check always reports a change
}
int mv_shutdown_imminent(void) {
    int changed = 0;
    return shutdown_token != NOTIFY_TOKEN_INVALID && notify_check(shutdown_token, &changed) == NOTIFY_STATUS_OK && changed;
}
#else
int mv_power_records(mv_power_record *records, size_t capacity) { (void)records; (void)capacity; return 0; }
int mv_boot_id(char *output, size_t capacity) { (void)output; (void)capacity; return -1; }
void mv_watch_shutdown(void) {}
int mv_shutdown_imminent(void) { return 0; }
#endif
