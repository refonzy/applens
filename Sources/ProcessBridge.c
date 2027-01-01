#include "ProcessBridge.h"
#include <libproc.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <limits.h>

int al_capacity(void) {
    int bytes = proc_listpids(PROC_ALL_PIDS,0,NULL,0);
    int n=bytes>0 ? bytes/(int)sizeof(pid_t)+256 : 2048;
    return n>32768?32768:(n<512?512:n);
}
const char *al_name(const ALRawProcess *p){return p->name;}
const char *al_app_path(const ALRawProcess *p){return p->app_path;}
uint32_t al_current_uid(void){return (uint32_t)getuid();}
static uint64_t ns(uint64_t ticks,mach_timebase_info_data_t tb) {
    long double value=(long double)ticks*tb.numer/tb.denom;
    return value>=18446744073709551616.0L?UINT64_MAX:(uint64_t)value;
}
int al_collect(ALRawProcess *out,int capacity) {
    if(!out||capacity<=0)return -1;
    int pcap=al_capacity();
    pid_t *pids=calloc((size_t)pcap,sizeof(pid_t));
    if(!pids)return -1;
    int got=proc_listpids(PROC_ALL_PIDS,0,pids,pcap*(int)sizeof(pid_t));
    if(got<0){free(pids);return -1;}
    int n=got/(int)sizeof(pid_t), count=0;
    mach_timebase_info_data_t tb={1,1}; mach_timebase_info(&tb);
    for(int i=0;i<n&&count<capacity;i++){
        pid_t pid=pids[i]; if(pid<=0)continue;
        ALRawProcess p={0};p.pid=pid;p.uid=UINT32_MAX;
        struct proc_bsdinfo b={0};
        if(proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&b,sizeof(b))==(int)sizeof(b)){
            p.ppid=(int32_t)b.pbi_ppid;p.uid=b.pbi_uid;
            p.start_id=b.pbi_start_tvsec*1000000ULL+b.pbi_start_tvusec;
            if(b.pbi_name[0])snprintf(p.name,sizeof(p.name),"%.*s",(int)sizeof(b.pbi_name),b.pbi_name);
            else snprintf(p.name,sizeof(p.name),"%.*s",(int)sizeof(b.pbi_comm),b.pbi_comm);
        }
        if(!p.name[0])proc_name(pid,p.name,sizeof(p.name));
        if(!p.name[0])continue;
        struct rusage_info_v4 ru={0};
        if(proc_pid_rusage(pid,RUSAGE_INFO_V4,(rusage_info_t*)&ru)==0){
            p.has_cpu=1;p.cpu_ns=ns(ru.ri_user_time+ru.ri_system_time,tb);
            p.has_memory=1;p.footprint=ru.ri_phys_footprint;
            p.has_disk=1;p.read_bytes=ru.ri_diskio_bytesread;p.write_bytes=ru.ri_diskio_byteswritten;
            if(!p.start_id)p.start_id=ru.ri_proc_start_abstime;
        }
        else {
            struct proc_taskinfo t={0};
            if(proc_pidinfo(pid,PROC_PIDTASKINFO,0,&t,sizeof(t))==(int)sizeof(t)){
                p.has_cpu=1;p.cpu_ns=ns(t.pti_total_user+t.pti_total_system,tb);
            }
        }
        // Keep only an outer .app bundle path, never argv, environment, or other executable paths.
        char path[PROC_PIDPATHINFO_MAXSIZE]={0};
        if(proc_pidpath(pid,path,sizeof(path))>0){
            char *part=strstr(path,".app/");
            if(part){
                size_t len=(size_t)(part-path)+4;
                if(len<sizeof(p.app_path)){memcpy(p.app_path,path,len);p.app_path[len]=0;}
            }
        }
        out[count++]=p;
    }
    free(pids);return count;
}
ALHostCPU al_host_cpu(void) {
    ALHostCPU result={0};host_cpu_load_info_data_t cpu={0};
    mach_msg_type_number_t n=HOST_CPU_LOAD_INFO_COUNT;
    mach_port_t host=mach_host_self();
    kern_return_t kr=host_statistics(host,HOST_CPU_LOAD_INFO,(host_info_t)&cpu,&n);
    mach_port_deallocate(mach_task_self(),host);
    if(kr==KERN_SUCCESS){result.valid=1;result.user=cpu.cpu_ticks[CPU_STATE_USER];result.system=cpu.cpu_ticks[CPU_STATE_SYSTEM];result.idle=cpu.cpu_ticks[CPU_STATE_IDLE];result.nice=cpu.cpu_ticks[CPU_STATE_NICE];}
    return result;
}

uint64_t al_active_wired_compressed(void) {
    vm_statistics64_data_t vm={0};
    mach_msg_type_number_t n=HOST_VM_INFO64_COUNT;
    vm_size_t page=0;
    mach_port_t host=mach_host_self();
    kern_return_t a=host_statistics64(host,HOST_VM_INFO64,(host_info64_t)&vm,&n);
    kern_return_t b=host_page_size(host,&page);
    mach_port_deallocate(mach_task_self(),host);
    if(a!=KERN_SUCCESS||b!=KERN_SUCCESS)return UINT64_MAX;
    // A deliberately labelled approximation, not Activity Monitor's proprietary memory-used total.
    return ((uint64_t)vm.active_count+vm.wire_count+vm.compressor_page_count)*(uint64_t)page;
}

// Compare identity and UID immediately before any application lifecycle request.
int al_matches_owned_process(int32_t pid, uint64_t start_id) {
    if (pid <= 1 || pid == getpid() || getuid() == 0 || start_id == 0) return 0;
    struct proc_bsdinfo b = {0};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &b, sizeof(b)) != (int)sizeof(b)) return 0;
    uint64_t start = b.pbi_start_tvsec * 1000000ULL + b.pbi_start_tvusec;
    return b.pbi_uid == (uint32_t)getuid() && b.pbi_ruid == (uint32_t)getuid() && start == start_id;
}
