#include "CProcess.h"
#ifdef __APPLE__
#include <IOKit/IOKitLib.h>
#include <string.h>

// The request the AppleSMC driver expects. Apple does not publish it; the size must be 80 bytes.
typedef struct {
    uint32_t key;
    uint8_t version[8];
    uint8_t limits[16];
    struct { uint32_t size, type; uint8_t attributes; } info;
    uint8_t result, status, command;
    uint32_t index;
    uint8_t bytes[32];
} smc_message;
_Static_assert(sizeof(smc_message) == 80, "AppleSMC message size");
enum { SMC_READ = 5, SMC_KEY_AT_INDEX = 8, SMC_KEY_INFO = 9 };
#define FOUR(a, b, c, d) ((uint32_t)(a) << 24 | (uint32_t)(b) << 16 | (uint32_t)(c) << 8 | (uint32_t)(d))

static int request(io_connect_t smc, smc_message *input, smc_message *output) {
    size_t size = sizeof *output;
    memset(output, 0, sizeof *output);
    return IOConnectCallStructMethod(smc, 2, input, sizeof *input, output, &size) == KERN_SUCCESS && output->result == 0;
}
static int read_key(io_connect_t smc, uint32_t key, uint32_t type, smc_message *output) {
    smc_message input = {.key = key, .command = SMC_KEY_INFO};
    if (!request(smc, &input, output) || output->info.type != type || output->info.size != 4) return 0;
    input.info.size = 4;
    input.command = SMC_READ;
    return request(smc, &input, output);
}
static int append(io_connect_t smc, uint32_t key, mv_smc_reading *reading) {
    smc_message output;
    float value;
    if (!read_key(smc, key, FOUR('f', 'l', 't', ' '), &output)) return 0;
    memcpy(&value, output.bytes, sizeof value);
    for (int i = 0; i < 4; i++) reading->key[i] = (char)(key >> (24 - 8 * i));
    reading->key[4] = 0;
    reading->value = value;
    return 1;
}
int mv_smc_temperatures(const char *key, mv_smc_reading *readings, size_t capacity) {
    io_service_t service = IOServiceGetMatchingService(0, IOServiceMatching("AppleSMC"));
    io_connect_t smc;
    if (!service) return 0;
    kern_return_t opened = IOServiceOpen(service, mach_task_self(), 0, &smc);
    IOObjectRelease(service);
    if (opened != KERN_SUCCESS) return 0;
    size_t count = 0;
    smc_message output;
    if (key) {
        if (strlen(key) == 4 && capacity > 0) count = (size_t)append(smc, FOUR(key[0], key[1], key[2], key[3]), readings);
    } else if (read_key(smc, FOUR('#', 'K', 'E', 'Y'), FOUR('u', 'i', '3', '2'), &output)) {
        uint32_t total = FOUR(output.bytes[0], output.bytes[1], output.bytes[2], output.bytes[3]);
        for (uint32_t i = 0; i < total && count < capacity; i++) {
            smc_message input = {.command = SMC_KEY_AT_INDEX, .index = i};
            if (request(smc, &input, &output) && output.key >> 24 == 'T') count += (size_t)append(smc, output.key, &readings[count]);
        }
    }
    IOServiceClose(smc);
    return (int)count;
}
#else
int mv_smc_temperatures(const char *key, mv_smc_reading *readings, size_t capacity) { (void)key; (void)readings; (void)capacity; return 0; }
#endif
