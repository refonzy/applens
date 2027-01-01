#ifndef APPLENS_PROCESS_BRIDGE_H
#define APPLENS_PROCESS_BRIDGE_H
#include <stdint.h>
#include <stddef.h>
typedef struct {
    int32_t pid, ppid;
    uint32_t uid;
    uint64_t start_id, cpu_ns, footprint, read_bytes, write_bytes;
    int has_cpu, has_memory, has_disk;
    char name[128];
    char app_path[1024];
} ALRawProcess;
typedef struct { uint64_t user, system, idle, nice; int valid; } ALHostCPU;
int al_capacity(void);
int al_collect(ALRawProcess *out, int capacity);
const char *al_name(const ALRawProcess *p);
const char *al_app_path(const ALRawProcess *p);
ALHostCPU al_host_cpu(void);
uint64_t al_active_wired_compressed(void);
uint32_t al_current_uid(void);
int al_matches_owned_process(int32_t pid, uint64_t start_id);
#endif
