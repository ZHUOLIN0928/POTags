#import <Foundation/Foundation.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <mach/mach.h>
#import <mach/host_info.h>
#import <mach/vm_statistics.h>
#import <os/lock.h>
#import <stdint.h>

typedef struct {
    double cpu_usage_pct;
    double available_mem_pct;
    uint64_t process_rss_mb;
    int32_t thermal_state;
    int32_t on_ac_power;
} PotagsSystemMetrics;

static os_unfair_lock g_cpu_lock = OS_UNFAIR_LOCK_INIT;
static uint64_t g_prev_total = 0;
static uint64_t g_prev_idle = 0;

void potags_sample_system_metrics(PotagsSystemMetrics *out) {
    if (!out) return;
    out->cpu_usage_pct = 25.0;
    out->available_mem_pct = 50.0;
    out->process_rss_mb = 0;
    out->thermal_state = 0;
    out->on_ac_power = 1;

    @autoreleasepool {
        mach_port_t host = mach_host_self();

        // 1. CPU utilization delta via HOST_CPU_LOAD_INFO
        host_cpu_load_info_data_t cpuinfo;
        mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
        if (host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpuinfo, &count) == KERN_SUCCESS) {
            uint64_t user = cpuinfo.cpu_ticks[CPU_STATE_USER];
            uint64_t sys = cpuinfo.cpu_ticks[CPU_STATE_SYSTEM];
            uint64_t nice = cpuinfo.cpu_ticks[CPU_STATE_NICE];
            uint64_t idle = cpuinfo.cpu_ticks[CPU_STATE_IDLE];
            uint64_t total = user + sys + nice + idle;
            os_unfair_lock_lock(&g_cpu_lock);
            uint64_t prev_total = g_prev_total;
            uint64_t prev_idle = g_prev_idle;
            g_prev_total = total;
            g_prev_idle = idle;
            os_unfair_lock_unlock(&g_cpu_lock);
            if (prev_total > 0 && total > prev_total) {
                uint64_t dt = total - prev_total;
                uint64_t di = (idle >= prev_idle) ? (idle - prev_idle) : 0;
                double busy = (dt > di) ? (double)(dt - di) / (double)dt * 100.0 : 0.0;
                out->cpu_usage_pct = busy < 0.0 ? 0.0 : (busy > 100.0 ? 100.0 : busy);
            } else if (total > 0) {
                double loads[3] = {0.0, 0.0, 0.0};
                if (getloadavg(loads, 1) == 1) {
                    NSUInteger cores = MAX((NSUInteger)1, NSProcessInfo.processInfo.activeProcessorCount);
                    double est = (loads[0] / (double)cores) * 100.0;
                    out->cpu_usage_pct = est < 0.0 ? 0.0 : (est > 100.0 ? 100.0 : est);
                }
            }
        }

        // 2. Available memory ratio (free + inactive + purgeable) / total physical RAM
        // On XNU, speculative_count is already accounted inside free_count.
        vm_statistics64_data_t vmstat;
        mach_msg_type_number_t vm_count = HOST_VM_INFO64_COUNT;
        uint64_t total_mem = NSProcessInfo.processInfo.physicalMemory;
        vm_size_t page_size = 0;
        host_page_size(host, &page_size);
        if (total_mem > 0 && page_size > 0 &&
            host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vmstat, &vm_count) == KERN_SUCCESS) {
            uint64_t avail_pages = (uint64_t)vmstat.free_count
                                 + (uint64_t)vmstat.inactive_count
                                 + (uint64_t)vmstat.purgeable_count;
            double avail_bytes = (double)avail_pages * (double)page_size;
            double pct = (avail_bytes / (double)total_mem) * 100.0;
            out->available_mem_pct = pct < 0.0 ? 0.0 : (pct > 100.0 ? 100.0 : pct);
        }
        mach_port_deallocate(mach_task_self(), host);

        // 3. Current process physical footprint (MB)
        task_vm_info_data_t task_vm;
        mach_msg_type_number_t task_count = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&task_vm, &task_count) == KERN_SUCCESS) {
            out->process_rss_mb = task_vm.phys_footprint / (1024ULL * 1024ULL);
        }

        // 4. Thermal state
        out->thermal_state = (int32_t)NSProcessInfo.processInfo.thermalState;

        // 5. AC vs Battery power source
        CFTypeRef blob = IOPSCopyPowerSourcesInfo();
        if (blob) {
            CFStringRef src = IOPSGetProvidingPowerSourceType(blob);
            if (src && CFStringCompare(src, CFSTR(kIOPSBatteryPowerValue), 0) == kCFCompareEqualTo) {
                out->on_ac_power = 0;
            } else {
                out->on_ac_power = 1;
            }
            CFRelease(blob);
        }
    }
}
