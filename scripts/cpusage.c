#include <stdio.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/host_info.h>
#include <unistd.h>

int main(void) {
    host_basic_info_data_t basic;
    mach_msg_type_number_t cnt = HOST_BASIC_INFO_COUNT;
    host_info(mach_host_self(), HOST_BASIC_INFO, (host_info_t)&basic, &cnt);
    natural_t ncpu = basic.max_cpus;

    host_cpu_load_info_data_t a, b;
    cnt = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&a, &cnt) != KERN_SUCCESS) return 1;
    usleep(300000);  /* 0.3 秒真实采样间隔 */
    cnt = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&b, &cnt) != KERN_SUCCESS) return 1;

    unsigned long long u = b.cpu_ticks[CPU_STATE_USER]   - a.cpu_ticks[CPU_STATE_USER];
    unsigned long long s = b.cpu_ticks[CPU_STATE_SYSTEM] - a.cpu_ticks[CPU_STATE_SYSTEM];
    unsigned long long i = b.cpu_ticks[CPU_STATE_IDLE]   - a.cpu_ticks[CPU_STATE_IDLE];
    unsigned long long n = b.cpu_ticks[CPU_STATE_NICE]   - a.cpu_ticks[CPU_STATE_NICE];
    unsigned long long total = u + s + i + n;
    if (total == 0) { printf("0.0\n"); return 0; }
    double busy = 100.0 * (double)(u + s + n) / (double)total;
    printf("%.1f\n", busy);
    return 0;
}
