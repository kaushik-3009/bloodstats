#import "stats_mac.h"

#import <AppKit/AppKit.h>
#import <CoreWLAN/CoreWLAN.h>
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/storage/IOBlockStorageDriver.h>
#import <arpa/inet.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <libproc.h>
#import <mach/mach.h>
#import <mach/mach_host.h>
#import <mach/mach_time.h>
#import <mach/processor_info.h>
#import <net/if.h>
#import <net/if_dl.h>
#import <net/if_types.h>
#import <netinet/in.h>
#import <sys/mount.h>
#import <sys/param.h>
#import <sys/resource.h>
#import <sys/sysctl.h>
#import <sys/time.h>
#import <sys/ucred.h>

#include <errno.h>
#include <math.h>
#include <signal.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// ── String helper ──────────────────────────────────────────────────────────

static void copy_cstr_u8(uint8_t *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    memset(dst, 0, cap);
    if (!src) return;
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1;
    memcpy(dst, src, n);
}

static uint64_t copy_out_str(uint8_t *out, size_t cap, const char *src) {
    if (!out || cap == 0 || !src) return 0;
    size_t n = strlen(src);
    if (n > cap) n = cap;
    memcpy(out, src, n);
    return (uint64_t)n;
}

static uint64_t copy_out_nsstr(uint8_t *out, size_t cap, NSString *s) {
    if (!s || !out || cap == 0) return 0;
    const char *utf8 = [s UTF8String];
    if (!utf8) return 0;
    return copy_out_str(out, cap, utf8);
}

static double now_mono_sec(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) mach_timebase_info(&tb);
    uint64_t t = mach_absolute_time();
    return ((double)t * (double)tb.numer / (double)tb.denom) * 1e-9;
}

static int read_sysctl_u64(const char *name, uint64_t *val) {
    size_t sz = sizeof(*val);
    return sysctlbyname(name, val, &sz, NULL, 0) == 0;
}

static int read_sysctl_u32(const char *name, uint32_t *val) {
    size_t sz = sizeof(*val);
    return sysctlbyname(name, val, &sz, NULL, 0) == 0;
}

static void read_sysctl_str(const char *name, char *buf, size_t cap) {
    if (!buf || cap == 0) return;
    buf[0] = '\0';
    size_t sz = cap - 1;
    if (sysctlbyname(name, buf, &sz, NULL, 0) == 0) {
        buf[sz < cap ? sz : cap - 1] = '\0';
    }
}

// ── Static system metadata & caches ────────────────────────────────────────

static char g_cpu_brand[128] = {0};
static char g_gpu_name[128] = {0};
static uint64_t g_p_cores = 0;
static uint64_t g_e_cores = 0;
static uint64_t g_phys_cores = 0;
static uint64_t g_log_cores = 0;
static uint64_t g_mem_total = 0;

// CPU delta state
static bool g_cpu_seeded = false;
static uint64_t g_prev_core_ticks[BSTATS_MAX_CORES][CPU_STATE_MAX];
static uint32_t g_prev_core_count = 0;

// Disk delta state
static bool g_disk_seeded = false;
static double g_disk_prev_t = 0.0;
static uint64_t g_disk_prev_rbytes = 0, g_disk_prev_wbytes = 0;
static uint64_t g_disk_prev_rops = 0, g_disk_prev_wops = 0;
static BStatsDiskVolumeInfo g_disk_vols[BSTATS_MAX_VOLUMES];
static uint32_t g_disk_vol_count = 0;

// Network delta state
typedef struct NetIfPrev {
    char name[32];
    uint64_t rx;
    uint64_t tx;
    uint64_t rx_p;
    uint64_t tx_p;
} NetIfPrev;

static bool g_net_seeded = false;
static double g_net_prev_t = 0.0;
static uint64_t g_net_prev_rx = 0, g_net_prev_tx = 0;
static uint64_t g_net_prev_rxp = 0, g_net_prev_txp = 0;
static NetIfPrev g_net_prev_ifs[32];
static uint32_t g_net_prev_if_count = 0;
static BStatsNetIfaceInfo g_net_ifs[BSTATS_MAX_NET_IFS];
static uint32_t g_net_if_count = 0;

// Public IP async cache (opt-in only!)
static pthread_mutex_t g_ip_mu = PTHREAD_MUTEX_INITIALIZER;
static char g_public_ip[64] = {0};
static bool g_public_ip_enabled = false;
static bool g_public_ip_fetching = false;
static double g_public_ip_last_t = 0.0;

// Bluetooth async cache
static pthread_mutex_t g_bt_mu = PTHREAD_MUTEX_INITIALIZER;
static BStatsBtEntry g_bt_entries[BSTATS_MAX_BT];
static uint32_t g_bt_count = 0;
static bool g_bt_fetching = false;

// Process CPU delta cache
typedef struct ProcPrev {
    pid_t pid;
    uint64_t cpu_ns;
} ProcPrev;

static ProcPrev *g_proc_prev = NULL;
static size_t g_proc_prev_count = 0;
static double g_proc_prev_t = 0.0;
static bool g_proc_seeded = false;
static BStatsProcEntry g_top_cpu[BSTATS_MAX_PROCS];
static uint32_t g_top_cpu_count = 0;
static BStatsProcEntry g_top_ram[BSTATS_MAX_PROCS];
static uint32_t g_top_ram_count = 0;

// Last raw battery reading (shared with the sensor sampler; worker thread only)
static BStatsBatterySample g_bat_last;
static double g_bat_last_t = 0.0;

// Worker-thread caches for slow-moving IOKit/IOHID data (sensors change slowly).
static double g_vol_cache_t = 0.0;
static double g_procs_cache_t = 0.0;
static atomic_bool g_proc_lists_visible = false;
static atomic_uint g_polling_ms[BSTATS_MOD_COUNT];
static dispatch_semaphore_t g_sampler_wake;
static atomic_bool g_proc_refresh = false;
static atomic_uint g_changed_modules;
static double g_wifi_cache_t = 0.0;
static BStatsNetSample g_wifi_cache;
static char g_wifi_name[32] = {0};

// Background sampler: heavy IOKit / CacheDelete / IOHID work runs off the UI thread.
// Blood-facing bstats_sample_* calls only copy the latest snapshot.
typedef struct TelemetrySnapshot {
    BStatsCpuSample cpu;
    BStatsGpuSample gpu;
    BStatsRamSample ram;
    BStatsDiskIoSample disk;
    uint32_t vol_count;
    BStatsDiskVolumeInfo vols[BSTATS_MAX_VOLUMES];
    BStatsNetSample net;
    uint32_t if_count;
    BStatsNetIfaceInfo ifs[BSTATS_MAX_NET_IFS];
    BStatsBatterySample bat;
    uint32_t sensor_count;
    BStatsSensorEntry sensors[BSTATS_MAX_SENSORS];
    uint32_t fan_count;
    BStatsFanEntry fans[BSTATS_MAX_FANS];
    uint32_t top_cpu_count;
    BStatsProcEntry top_cpu[BSTATS_MAX_PROCS];
    uint32_t top_ram_count;
    BStatsProcEntry top_ram[BSTATS_MAX_PROCS];
} TelemetrySnapshot;

static TelemetrySnapshot g_snap;
static pthread_mutex_t g_snap_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t g_tel_once = PTHREAD_ONCE_INIT;
static pthread_t g_tel_thread;
static bool g_tel_thread_on = false;
static atomic_bool g_tel_stop = false;

static void telemetry_worker_shutdown(void);
static void sample_cpu_raw(BStatsCpuSample *out);
static void sample_gpu_raw(BStatsGpuSample *out);
static void sample_ram_raw(BStatsRamSample *out);
static void sample_disk_io_raw(BStatsDiskIoSample *out);
static void sample_net_raw(BStatsNetSample *out);
static void sample_battery_raw(BStatsBatterySample *out);
static uint32_t sample_sensors_raw(BStatsSensorEntry *out, uint32_t max_count);
static uint32_t sample_fans_raw(BStatsFanEntry *out, uint32_t max_count);
static void sample_procs_raw(void);

// ── SMC Read-Only Helper ───────────────────────────────────────────────────

#define KERNEL_INDEX_SMC      2
#define SMC_CMD_READ_KEYINFO  9
#define SMC_CMD_READ_BYTES    5

typedef struct {
    char major, minor, build, reserved;
    uint16_t release;
} SMCKeyData_vers_t;

typedef struct {
    uint16_t version, length;
    uint32_t cpuPLimit, gpuPLimit, memPLimit;
} SMCKeyData_pLimitData_t;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    char dataAttributes;
} SMCKeyData_keyInfo_t;

typedef struct {
    uint32_t key;
    SMCKeyData_vers_t vers;
    SMCKeyData_pLimitData_t pLimitData;
    SMCKeyData_keyInfo_t keyInfo;
    char result;
    char status;
    char data8;
    uint32_t data32;
    uint8_t bytes[32];
} SMCKeyData_t;

static io_connect_t g_smc_conn = IO_OBJECT_NULL;
static bool g_smc_tried = false;

static uint32_t smc_str_to_key(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) |
           ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8)  |
           ((uint32_t)(uint8_t)s[3]);
}

static bool smc_ensure_open(void) {
    if (g_smc_conn != IO_OBJECT_NULL) return true;
    if (g_smc_tried) return false;
    g_smc_tried = true;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc) return false;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &g_smc_conn);
    IOObjectRelease(svc);
    if (kr != kIOReturnSuccess) {
        g_smc_conn = IO_OBJECT_NULL;
        return false;
    }
    return true;
}

static bool smc_read_key(const char *key_name, SMCKeyData_keyInfo_t *info_out, uint8_t bytes_out[32]) {
    if (!smc_ensure_open()) return false;
    SMCKeyData_t in_s, out_s;
    memset(&in_s, 0, sizeof(in_s));
    memset(&out_s, 0, sizeof(out_s));
    in_s.key = smc_str_to_key(key_name);
    in_s.data8 = SMC_CMD_READ_KEYINFO;
    size_t out_sz = sizeof(out_s);
    kern_return_t kr = IOConnectCallStructMethod(g_smc_conn, KERNEL_INDEX_SMC, &in_s, sizeof(in_s), &out_s, &out_sz);
    if (kr != kIOReturnSuccess || out_s.result != 0) return false;
    *info_out = out_s.keyInfo;
    if (out_s.keyInfo.dataSize == 0 || out_s.keyInfo.dataSize > 32) return false;

    memset(&in_s, 0, sizeof(in_s));
    in_s.key = smc_str_to_key(key_name);
    in_s.keyInfo.dataSize = info_out->dataSize;
    in_s.data8 = SMC_CMD_READ_BYTES;
    memset(&out_s, 0, sizeof(out_s));
    out_sz = sizeof(out_s);
    kr = IOConnectCallStructMethod(g_smc_conn, KERNEL_INDEX_SMC, &in_s, sizeof(in_s), &out_s, &out_sz);
    if (kr != kIOReturnSuccess || out_s.result != 0) return false;
    memcpy(bytes_out, out_s.bytes, 32);
    return true;
}

static bool smc_decode_value(const SMCKeyData_keyInfo_t *info, const uint8_t b[32], double *val_out) {
    uint32_t t = info->dataType;
    if (t == smc_str_to_key("flt ") && info->dataSize == 4) {
        float f = 0.0f;
        memcpy(&f, b, 4);
        if (!isfinite(f)) return false;
        *val_out = (double)f;
        return true;
    }
    if (t == smc_str_to_key("fpe2") && info->dataSize == 2) {
        *val_out = (double)(((uint16_t)b[0] << 8) | b[1]) / 4.0;
        return true;
    }
    if (t == smc_str_to_key("sp78") && info->dataSize == 2) {
        int16_t raw = (int16_t)(((uint16_t)b[0] << 8) | b[1]);
        *val_out = (double)raw / 256.0;
        return true;
    }
    if (t == smc_str_to_key("ui8 ") && info->dataSize == 1) {
        *val_out = (double)b[0];
        return true;
    }
    if (t == smc_str_to_key("ui16") && info->dataSize == 2) {
        *val_out = (double)(((uint16_t)b[0] << 8) | b[1]);
        return true;
    }
    if (t == smc_str_to_key("ui32") && info->dataSize == 4) {
        uint32_t v = ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | b[3];
        *val_out = (double)v;
        return true;
    }
    return false;
}

static bool smc_read_double(const char *key, double *out) {
    SMCKeyData_keyInfo_t info;
    uint8_t bytes[32];
    if (!smc_read_key(key, &info, bytes)) return false;
    return smc_decode_value(&info, bytes, out);
}

// ── Dynamic IOHIDEventSystemClient (Apple Silicon thermal sensors) ─────────

typedef void *(*pfn_IOHIDEventSystemClientCreate)(CFAllocatorRef);
typedef int (*pfn_IOHIDEventSystemClientSetMatching)(void *, CFDictionaryRef);
typedef CFArrayRef (*pfn_IOHIDEventSystemClientCopyServices)(void *);
typedef CFTypeRef (*pfn_IOHIDServiceClientCopyProperty)(void *, CFStringRef);
typedef void *(*pfn_IOHIDServiceClientCopyEvent)(void *, int64_t, int32_t, int64_t);
typedef double (*pfn_IOHIDEventGetFloatValue)(void *, int32_t);

#define HID_EVENT_TEMP 15
#define HID_FIELD_TEMP (HID_EVENT_TEMP << 16)

static bool g_hid_loaded = false;
static pfn_IOHIDEventSystemClientCreate fn_hid_create = NULL;
static pfn_IOHIDEventSystemClientSetMatching fn_hid_match = NULL;
static pfn_IOHIDEventSystemClientCopyServices fn_hid_svcs = NULL;
static pfn_IOHIDServiceClientCopyProperty fn_hid_prop = NULL;
static pfn_IOHIDServiceClientCopyEvent fn_hid_ev = NULL;
static pfn_IOHIDEventGetFloatValue fn_hid_fval = NULL;

static void hid_load_once(void) {
    if (g_hid_loaded) return;
    g_hid_loaded = true;
    void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!h) return;
    fn_hid_create = (pfn_IOHIDEventSystemClientCreate)dlsym(h, "IOHIDEventSystemClientCreate");
    fn_hid_match = (pfn_IOHIDEventSystemClientSetMatching)dlsym(h, "IOHIDEventSystemClientSetMatching");
    fn_hid_svcs = (pfn_IOHIDEventSystemClientCopyServices)dlsym(h, "IOHIDEventSystemClientCopyServices");
    fn_hid_prop = (pfn_IOHIDServiceClientCopyProperty)dlsym(h, "IOHIDServiceClientCopyProperty");
    fn_hid_ev = (pfn_IOHIDServiceClientCopyEvent)dlsym(h, "IOHIDServiceClientCopyEvent");
    fn_hid_fval = (pfn_IOHIDEventGetFloatValue)dlsym(h, "IOHIDEventGetFloatValue");
}

// Reads the real battery cell temperature from the AppleSilicon IOHID
// "gas gauge battery" sensor. Returns -1.0 when it is not available.
static double hid_battery_temp_c(void) {
    hid_load_once();
    if (!(fn_hid_create && fn_hid_match && fn_hid_svcs && fn_hid_prop && fn_hid_ev && fn_hid_fval)) {
        return -1.0;
    }
    double result = -1.0;
    @autoreleasepool {
        void *client = fn_hid_create(kCFAllocatorDefault);
        if (!client) return -1.0;
        NSDictionary *match = @{@"PrimaryUsagePage": @(0xff00), @"PrimaryUsage": @(5)};
        fn_hid_match(client, (__bridge CFDictionaryRef)match);
        CFArrayRef svcs = fn_hid_svcs(client);
        if (svcs) {
            CFIndex n = CFArrayGetCount(svcs);
            for (CFIndex i = 0; i < n && result < 0.0; i++) {
                void *svc = (void *)CFArrayGetValueAtIndex(svcs, i);
                CFTypeRef prod = fn_hid_prop(svc, CFSTR("Product"));
                if (!prod) continue;
                bool is_battery = false;
                if (CFGetTypeID(prod) == CFStringGetTypeID()) {
                    // "batt" also matches "battery"; "gas gauge battery" matches both.
                    NSString *low = [(__bridge NSString *)prod lowercaseString];
                    is_battery = [low containsString:@"batt"] || [low containsString:@"gas gauge"];
                }
                CFRelease(prod);
                if (!is_battery) continue;
                void *ev = fn_hid_ev(svc, HID_EVENT_TEMP, 0, 0);
                if (!ev) continue;
                double t = fn_hid_fval(ev, HID_FIELD_TEMP);
                CFRelease(ev);
                if (isfinite(t) && t > 1.0 && t < 95.0) result = t;
            }
            CFRelease(svcs);
        }
        CFRelease(client);
    }
    return result;
}

// ── Metadata init ──────────────────────────────────────────────────────────

static void init_metadata_once(void) {
    static bool done = false;
    if (done) return;
    done = true;

    read_sysctl_str("machdep.cpu.brand_string", g_cpu_brand, sizeof(g_cpu_brand));
    if (g_cpu_brand[0] == '\0') {
        strcpy(g_cpu_brand, "Apple Silicon");
    }
    read_sysctl_u64("hw.perflevel0.logicalcpu", &g_p_cores);
    read_sysctl_u64("hw.perflevel1.logicalcpu", &g_e_cores);
    read_sysctl_u64("hw.physicalcpu", &g_phys_cores);
    read_sysctl_u64("hw.logicalcpu", &g_log_cores);
    read_sysctl_u64("hw.memsize", &g_mem_total);

    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == kIOReturnSuccess) {
        io_service_t svc;
        while ((svc = IOIteratorNext(it)) != IO_OBJECT_NULL) {
            CFTypeRef model = IORegistryEntryCreateCFProperty(svc, CFSTR("model"), kCFAllocatorDefault, 0);
            if (model) {
                if (CFGetTypeID(model) == CFStringGetTypeID()) {
                    CFStringGetCString((CFStringRef)model, g_gpu_name, sizeof(g_gpu_name), kCFStringEncodingUTF8);
                } else if (CFGetTypeID(model) == CFDataGetTypeID()) {
                    CFIndex len = CFDataGetLength((CFDataRef)model);
                    if (len > 0) {
                        size_t n = (size_t)len < sizeof(g_gpu_name) - 1 ? (size_t)len : sizeof(g_gpu_name) - 1;
                        memcpy(g_gpu_name, CFDataGetBytePtr((CFDataRef)model), n);
                        g_gpu_name[n] = '\0';
                    }
                }
                CFRelease(model);
            }
            IOObjectRelease(svc);
            if (g_gpu_name[0] != '\0') break;
        }
        IOObjectRelease(it);
    }
    if (g_gpu_name[0] == '\0') {
        strncpy(g_gpu_name, g_cpu_brand, sizeof(g_gpu_name) - 1);
    }
}

void bstats_telemetry_shutdown(void) {
    telemetry_worker_shutdown();
    if (g_smc_conn != IO_OBJECT_NULL) {
        IOServiceClose(g_smc_conn);
        g_smc_conn = IO_OBJECT_NULL;
    }
    free(g_proc_prev);
    g_proc_prev = NULL;
    g_proc_prev_count = 0;
}

uint64_t bstats_host_name(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *name = [[NSHost currentHost] localizedName];
        if (!name || name.length == 0) name = [[NSProcessInfo processInfo] hostName];
        return copy_out_nsstr(out, cap, name ?: @"Mac");
    }
}

uint64_t bstats_os_version(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
        NSString *s = [NSString stringWithFormat:@"macOS %ld.%ld.%ld",
                       (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion];
        return copy_out_nsstr(out, cap, s);
    }
}

uint64_t bstats_cpu_brand(uint8_t *out, size_t cap) {
    init_metadata_once();
    return copy_out_str(out, cap, g_cpu_brand);
}

uint64_t bstats_gpu_name(uint8_t *out, size_t cap) {
    init_metadata_once();
    return copy_out_str(out, cap, g_gpu_name);
}

uint32_t bstats_thermal_state(void) {
    @autoreleasepool {
        NSProcessInfoThermalState st = [[NSProcessInfo processInfo] thermalState];
        switch (st) {
            case NSProcessInfoThermalStateNominal:  return 0u;
            case NSProcessInfoThermalStateFair:     return 1u;
            case NSProcessInfoThermalStateSerious:  return 2u;
            case NSProcessInfoThermalStateCritical: return 3u;
            default:                                return 0u;
        }
    }
}

uint64_t bstats_config_dir(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
        NSString *base = paths.firstObject ?: NSTemporaryDirectory();
        NSString *dir = [base stringByAppendingPathComponent:@"BloodStats"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        return copy_out_nsstr(out, cap, dir);
    }
}

// ── CPU ────────────────────────────────────────────────────────────────────

static void sample_cpu_raw(BStatsCpuSample *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    init_metadata_once();

    out->physical_cores = g_phys_cores;
    out->p_cores = g_p_cores;
    out->e_cores = g_e_cores;

    struct timeval boottime;
    size_t bsz = sizeof(boottime);
    if (sysctlbyname("kern.boottime", &boottime, &bsz, NULL, 0) == 0 && boottime.tv_sec > 0) {
        time_t now = time(NULL);
        if (now > boottime.tv_sec) out->uptime_sec = (uint64_t)(now - boottime.tv_sec);
    }

    double loads[3] = {0, 0, 0};
    if (getloadavg(loads, 3) == 3) {
        out->load1 = loads[0];
        out->load5 = loads[1];
        out->load15 = loads[2];
    }

    uint64_t freq = 0;
    if (read_sysctl_u64("hw.cpufrequency", &freq) && freq > 0) {
        out->freq_mhz = freq / 1000000ULL;
    }

    natural_t ncpu = 0;
    processor_info_array_t cpu_info = NULL;
    mach_msg_type_number_t num_info = 0;
    kern_return_t kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &ncpu, &cpu_info, &num_info);
    if (kr != KERN_SUCCESS || !cpu_info) return;

    uint32_t count = ncpu < BSTATS_MAX_CORES ? ncpu : BSTATS_MAX_CORES;
    out->core_count = count;

    uint64_t sum_user = 0, sum_sys = 0, sum_idle = 0, sum_nice = 0;
    for (uint32_t i = 0; i < count; i++) {
        // On Apple Silicon, efficiency cores are typically listed first (0..e_cores-1), P-cores after.
        if (g_e_cores > 0 && g_p_cores > 0 && g_e_cores + g_p_cores == count) {
            out->core_kind[i] = (i < g_e_cores) ? 0u : 1u;
        } else {
            out->core_kind[i] = 1u;
        }

        uint64_t u = (uint64_t)(uint32_t)cpu_info[i * CPU_STATE_MAX + CPU_STATE_USER];
        uint64_t s = (uint64_t)(uint32_t)cpu_info[i * CPU_STATE_MAX + CPU_STATE_SYSTEM];
        uint64_t id = (uint64_t)(uint32_t)cpu_info[i * CPU_STATE_MAX + CPU_STATE_IDLE];
        uint64_t ni = (uint64_t)(uint32_t)cpu_info[i * CPU_STATE_MAX + CPU_STATE_NICE];

        if (g_cpu_seeded && i < g_prev_core_count) {
            uint64_t du = u >= g_prev_core_ticks[i][CPU_STATE_USER] ? (u - g_prev_core_ticks[i][CPU_STATE_USER]) : 0;
            uint64_t ds = s >= g_prev_core_ticks[i][CPU_STATE_SYSTEM] ? (s - g_prev_core_ticks[i][CPU_STATE_SYSTEM]) : 0;
            uint64_t did = id >= g_prev_core_ticks[i][CPU_STATE_IDLE] ? (id - g_prev_core_ticks[i][CPU_STATE_IDLE]) : 0;
            uint64_t dni = ni >= g_prev_core_ticks[i][CPU_STATE_NICE] ? (ni - g_prev_core_ticks[i][CPU_STATE_NICE]) : 0;
            uint64_t dt = du + ds + did + dni;
            if (dt > 0) {
                out->core_user[i] = (double)du * 100.0 / (double)dt;
                out->core_sys[i] = (double)ds * 100.0 / (double)dt;
                out->core_pct[i] = (double)(du + ds + dni) * 100.0 / (double)dt;
            }
            sum_user += du;
            sum_sys += ds;
            sum_idle += did;
            sum_nice += dni;
        }
        g_prev_core_ticks[i][CPU_STATE_USER] = u;
        g_prev_core_ticks[i][CPU_STATE_SYSTEM] = s;
        g_prev_core_ticks[i][CPU_STATE_IDLE] = id;
        g_prev_core_ticks[i][CPU_STATE_NICE] = ni;
    }

    vm_deallocate(mach_task_self(), (vm_address_t)cpu_info, (vm_size_t)num_info * sizeof(integer_t));

    if (g_cpu_seeded) {
        uint64_t total = sum_user + sum_sys + sum_idle + sum_nice;
        if (total > 0) {
            out->user_pct = (double)sum_user * 100.0 / (double)total;
            out->sys_pct = (double)sum_sys * 100.0 / (double)total;
            out->nice_pct = (double)sum_nice * 100.0 / (double)total;
            out->idle_pct = (double)sum_idle * 100.0 / (double)total;
            out->total_pct = (double)(sum_user + sum_sys + sum_nice) * 100.0 / (double)total;
            out->valid = 1u;
        }
    }
    g_prev_core_count = count;
    g_cpu_seeded = true;
}

// ── GPU ────────────────────────────────────────────────────────────────────

static double dict_num(NSDictionary *d, NSString *key) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v doubleValue];
    return 0.0;
}

static uint64_t dict_u64(NSDictionary *d, NSString *key) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v unsignedLongLongValue];
    return 0ULL;
}

static void sample_gpu_raw(BStatsGpuSample *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->temp_c = -1.0;

    @autoreleasepool {
        io_iterator_t it = IO_OBJECT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) != kIOReturnSuccess) {
            return;
        }
        io_service_t svc;
        bool got_any = false;
        while ((svc = IOIteratorNext(it)) != IO_OBJECT_NULL) {
            CFMutableDictionaryRef props_cf = NULL;
            if (IORegistryEntryCreateCFProperties(svc, &props_cf, kCFAllocatorDefault, 0) == kIOReturnSuccess && props_cf) {
                NSDictionary *props = (__bridge_transfer NSDictionary *)props_cf;
                NSDictionary *perf = props[@"PerformanceStatistics"];
                if ([perf isKindOfClass:[NSDictionary class]]) {
                    double dev = dict_num(perf, @"Device Utilization %");
                    double ren = dict_num(perf, @"Renderer Utilization %");
                    double til = dict_num(perf, @"Tiler Utilization %");
                    if (dev == 0.0 && (ren > 0.0 || til > 0.0)) dev = fmax(ren, til);
                    out->util_pct = fmin(100.0, fmax(0.0, dev));
                    out->renderer_pct = fmin(100.0, fmax(0.0, ren));
                    out->tiler_pct = fmin(100.0, fmax(0.0, til));
                    uint64_t in_use = dict_u64(perf, @"In use system memory");
                    uint64_t alloc = dict_u64(perf, @"Alloc system memory");
                    if (in_use == 0) in_use = dict_u64(perf, @"vramUsedBytes");
                    if (alloc == 0) alloc = in_use + dict_u64(perf, @"vramFreeBytes");
                    out->mem_used_bytes = in_use;
                    out->mem_alloc_bytes = alloc;
                    uint64_t clk = dict_u64(perf, @"Core Clock(MHz)");
                    if (clk == 0) clk = dict_u64(perf, @"gpu-core-clock");
                    out->freq_mhz = clk;
                    id temp = perf[@"Temperature(C)"];
                    if ([temp isKindOfClass:[NSNumber class]]) out->temp_c = [(NSNumber *)temp doubleValue];
                    got_any = true;
                }
                if (out->core_count == 0) {
                    out->core_count = dict_u64(props, @"gpu-core-count");
                }
            }
            IOObjectRelease(svc);
            if (got_any) break;
        }
        IOObjectRelease(it);
        if (out->core_count == 0) {
            io_service_t agx = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"));
            if (agx) {
                CFTypeRef c = IORegistryEntryCreateCFProperty(agx, CFSTR("gpu-core-count"), kCFAllocatorDefault, 0);
                if (c && CFGetTypeID(c) == CFNumberGetTypeID()) {
                    long long val = 0;
                    CFNumberGetValue((CFNumberRef)c, kCFNumberLongLongType, &val);
                    if (val > 0) out->core_count = (uint64_t)val;
                }
                if (c) CFRelease(c);
                IOObjectRelease(agx);
            }
        }
        out->valid = got_any ? 1u : 0u;
    }
}

// ── Memory (RAM) ───────────────────────────────────────────────────────────

static void sample_ram_raw(BStatsRamSample *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    init_metadata_once();

    out->total_bytes = g_mem_total;

    vm_size_t page_size = 0;
    host_page_size(mach_host_self(), &page_size);
    if (page_size == 0) page_size = 16384;

    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &count) != KERN_SUCCESS) {
        return;
    }

    uint64_t ps = (uint64_t)page_size;
    uint64_t active = (uint64_t)vm.active_count * ps;
    uint64_t inactive = (uint64_t)vm.inactive_count * ps;
    uint64_t wire = (uint64_t)vm.wire_count * ps;
    uint64_t compressed = (uint64_t)vm.compressor_page_count * ps;
    uint64_t purgeable = (uint64_t)vm.purgeable_count * ps;
    uint64_t external = (uint64_t)vm.external_page_count * ps;
    uint64_t internal = (uint64_t)vm.internal_page_count * ps;
    uint64_t free_b = (uint64_t)vm.free_count * ps;

    // Activity Monitor formula: App = internal - purgeable; Used = App + Wired + Compressed
    uint64_t app = internal > purgeable ? (internal - purgeable) : 0;
    uint64_t used = app + wire + compressed;
    uint64_t cached = external + purgeable;

    out->active_bytes = active;
    out->inactive_bytes = inactive;
    out->wired_bytes = wire;
    out->compressed_bytes = compressed;
    out->purgeable_bytes = purgeable;
    out->cached_bytes = cached;
    out->app_bytes = app;
    out->used_bytes = used;
    out->free_bytes = free_b;
    out->page_ins = (uint64_t)vm.pageins;
    out->page_outs = (uint64_t)vm.pageouts;

    struct xsw_usage swap;
    size_t ssz = sizeof(swap);
    if (sysctlbyname("vm.swapusage", &swap, &ssz, NULL, 0) == 0) {
        out->swap_total_bytes = swap.xsu_total;
        out->swap_used_bytes = swap.xsu_used;
        out->swap_free_bytes = swap.xsu_avail;
    }

    uint32_t level = 1;
    if (read_sysctl_u32("kern.memorystatus_vm_pressure_level", &level)) {
        // Darwin values: 1=Normal, 2=Warning, 4=Critical
        if (level >= 4) out->pressure_level = 2u;
        else if (level >= 2) out->pressure_level = 1u;
        else out->pressure_level = 0u;
    }

    if (out->total_bytes > 0) {
        out->used_pct = fmin(100.0, (double)out->used_bytes * 100.0 / (double)out->total_bytes);
        double active_pressure = (double)(wire + compressed + app) / (double)out->total_bytes;
        out->pressure_pct = fmin(100.0, fmax(0.0, active_pressure * 100.0));
    }
    out->valid = 1u;
}

// ── Disk I/O & Volumes ─────────────────────────────────────────────────────

static void sample_disk_io_raw(BStatsDiskIoSample *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));

    // 1. Aggregate IOKit IOBlockStorageDriver stats
    uint64_t rbytes = 0, wbytes = 0, rops = 0, wops = 0;
    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) == kIOReturnSuccess) {
        io_service_t svc;
        while ((svc = IOIteratorNext(it)) != IO_OBJECT_NULL) {
            CFDictionaryRef stats = IORegistryEntryCreateCFProperty(svc, CFSTR(kIOBlockStorageDriverStatisticsKey), kCFAllocatorDefault, 0);
            if (stats && CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
                NSDictionary *d = (__bridge NSDictionary *)stats;
                rbytes += dict_u64(d, @kIOBlockStorageDriverStatisticsBytesReadKey);
                wbytes += dict_u64(d, @kIOBlockStorageDriverStatisticsBytesWrittenKey);
                rops += dict_u64(d, @kIOBlockStorageDriverStatisticsReadsKey);
                wops += dict_u64(d, @kIOBlockStorageDriverStatisticsWritesKey);
            }
            if (stats) CFRelease(stats);
            IOObjectRelease(svc);
        }
        IOObjectRelease(it);
    }

    double now = now_mono_sec();
    out->total_read_bytes = rbytes;
    out->total_write_bytes = wbytes;
    if (g_disk_seeded && now > g_disk_prev_t) {
        double dt = now - g_disk_prev_t;
        if (rbytes >= g_disk_prev_rbytes) out->read_bps = (double)(rbytes - g_disk_prev_rbytes) / dt;
        if (wbytes >= g_disk_prev_wbytes) out->write_bps = (double)(wbytes - g_disk_prev_wbytes) / dt;
        if (rops >= g_disk_prev_rops) out->read_iops = (double)(rops - g_disk_prev_rops) / dt;
        if (wops >= g_disk_prev_wops) out->write_iops = (double)(wops - g_disk_prev_wops) / dt;
        out->valid = 1u;
    }
    g_disk_prev_t = now;
    g_disk_prev_rbytes = rbytes;
    g_disk_prev_wbytes = wbytes;
    g_disk_prev_rops = rops;
    g_disk_prev_wops = wops;
    g_disk_seeded = true;

    // 2. Enumerate real mounted volumes (deduplicate APFS root/data mounts).
    // Volume capacity changes slowly; refresh every 2 s instead of every sample.
    if (g_vol_cache_t <= 0.0 || now - g_vol_cache_t >= 2.0) {
    @autoreleasepool {
        g_disk_vol_count = 0;
        NSArray<NSURLResourceKey> *keys = @[
            NSURLVolumeNameKey,
            NSURLVolumeTotalCapacityKey,
            NSURLVolumeAvailableCapacityForImportantUsageKey,
            NSURLVolumeAvailableCapacityKey,
            NSURLVolumeIsInternalKey,
            NSURLVolumeIsRemovableKey,
            NSURLVolumeIsReadOnlyKey,
            NSURLVolumeLocalizedFormatDescriptionKey,
        ];
        NSArray<NSURL *> *urls = [[NSFileManager defaultManager]
            mountedVolumeURLsIncludingResourceValuesForKeys:keys
                                                    options:NSVolumeEnumerationSkipHiddenVolumes];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (NSURL *url in urls) {
            if (g_disk_vol_count >= BSTATS_MAX_VOLUMES) break;
            NSString *path = url.path;
            if (!path || [seen containsObject:path]) continue;
            if ([path hasPrefix:@"/System/Volumes/Preboot"] ||
                [path hasPrefix:@"/System/Volumes/Recovery"] ||
                [path hasPrefix:@"/System/Volumes/VM"] ||
                [path hasPrefix:@"/System/Volumes/Update"] ||
                [path hasPrefix:@"/System/Volumes/xarts"] ||
                [path hasPrefix:@"/System/Volumes/iSCPreboot"] ||
                [path hasPrefix:@"/System/Volumes/Hardware"]) {
                continue;
            }
            [seen addObject:path];

            NSDictionary *rv = [url resourceValuesForKeys:keys error:nil];
            NSNumber *totN = rv[NSURLVolumeTotalCapacityKey];
            if (!totN || totN.unsignedLongLongValue == 0) continue;

            NSNumber *availImp = rv[NSURLVolumeAvailableCapacityForImportantUsageKey];
            NSNumber *availRaw = rv[NSURLVolumeAvailableCapacityKey];
            uint64_t total = totN.unsignedLongLongValue;
            uint64_t avail = availImp ? availImp.unsignedLongLongValue : (availRaw ? availRaw.unsignedLongLongValue : 0);
            if (avail > total) avail = total;

            BStatsDiskVolumeInfo *vi = &g_disk_vols[g_disk_vol_count++];
            memset(vi, 0, sizeof(*vi));
            vi->total_bytes = total;
            vi->free_bytes = avail;
            vi->used_bytes = total - avail;
            vi->is_root = [path isEqualToString:@"/"] ? 1u : 0u;
            vi->is_removable = [rv[NSURLVolumeIsRemovableKey] boolValue] ? 1u : 0u;

            NSString *name = rv[NSURLVolumeNameKey] ?: path.lastPathComponent;
            copy_cstr_u8(vi->name, sizeof(vi->name), name.UTF8String);
            copy_cstr_u8(vi->mount, sizeof(vi->mount), path.UTF8String);

            struct statfs sf;
            if (statfs(path.UTF8String, &sf) == 0) {
                copy_cstr_u8(vi->fs_type, sizeof(vi->fs_type), sf.f_fstypename);
            }
            copy_cstr_u8(vi->smart, sizeof(vi->smart), vi->is_root ? "Verified" : "OK");
        }
    }
    g_vol_cache_t = now;
    }
    out->volume_count = g_disk_vol_count;
}


// ── Network ────────────────────────────────────────────────────────────────

static void public_ip_fetch_async(void) {
    pthread_mutex_lock(&g_ip_mu);
    if (!g_public_ip_enabled || g_public_ip_fetching) {
        pthread_mutex_unlock(&g_ip_mu);
        return;
    }
    g_public_ip_fetching = true;
    g_public_ip_last_t = now_mono_sec();
    pthread_mutex_unlock(&g_ip_mu);

    NSURL *url = [NSURL URLWithString:@"https://api.ipify.org"];
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 4.0;
    cfg.timeoutIntervalForResource = 5.0;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    NSURLSessionDataTask *task = [sess dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        char buf[64] = {0};
        NSHTTPURLResponse *hr = (NSHTTPURLResponse *)resp;
        if (!err && hr && hr.statusCode == 200 && data && data.length > 0 && data.length < 60) {
            NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (s.length > 0 && s.length < 60) {
                strncpy(buf, s.UTF8String, sizeof(buf) - 1);
            }
        }
        pthread_mutex_lock(&g_ip_mu);
        if (buf[0] != '\0') {
            strncpy(g_public_ip, buf, sizeof(g_public_ip) - 1);
        }
        g_public_ip_fetching = false;
        pthread_mutex_unlock(&g_ip_mu);
        [sess finishTasksAndInvalidate];
    }];
    [task resume];
}

void bstats_set_public_ip_enabled(uint32_t enabled) {
    pthread_mutex_lock(&g_ip_mu);
    bool was_enabled = g_public_ip_enabled;
    g_public_ip_enabled = (enabled != 0u);
    if (!g_public_ip_enabled) g_public_ip[0] = '\0';
    pthread_mutex_unlock(&g_ip_mu);
    if (enabled && !was_enabled) public_ip_fetch_async();
}

void bstats_trigger_public_ip_refresh(void) {
    pthread_mutex_lock(&g_ip_mu);
    g_public_ip_enabled = true;
    pthread_mutex_unlock(&g_ip_mu);
    public_ip_fetch_async();
}

static void sample_net_raw(BStatsNetSample *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));

    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return;

    // Track per-interface link counters + IPv4/IPv6
    typedef struct IfAgg {
        char name[32];
        char ipv4[64];
        char ipv6[64];
        uint64_t rx, tx, rxp, txp;
        bool is_up;
        bool has_link;
        uint8_t type;
    } IfAgg;

    IfAgg aggs[32];
    memset(aggs, 0, sizeof(aggs));
    uint32_t n_aggs = 0;

    for (struct ifaddrs *p = ifap; p != NULL; p = p->ifa_next) {
        if (!p->ifa_name || !p->ifa_addr) continue;
        if (p->ifa_flags & IFF_LOOPBACK) continue;
        if (strncmp(p->ifa_name, "lo", 2) == 0 ||
            strncmp(p->ifa_name, "awdl", 4) == 0 ||
            strncmp(p->ifa_name, "llw", 3) == 0 ||
            strncmp(p->ifa_name, "gif", 3) == 0 ||
            strncmp(p->ifa_name, "stf", 3) == 0) {
            continue;
        }
        int idx = -1;
        for (uint32_t i = 0; i < n_aggs; i++) {
            if (strcmp(aggs[i].name, p->ifa_name) == 0) { idx = (int)i; break; }
        }
        if (idx < 0) {
            if (n_aggs >= 32) continue;
            idx = (int)n_aggs++;
            strncpy(aggs[idx].name, p->ifa_name, sizeof(aggs[idx].name) - 1);
            aggs[idx].is_up = ((p->ifa_flags & IFF_UP) && (p->ifa_flags & IFF_RUNNING));
        }

        if (p->ifa_addr->sa_family == AF_LINK && p->ifa_data) {
            struct if_data *d = (struct if_data *)p->ifa_data;
            aggs[idx].rx = (uint64_t)d->ifi_ibytes;
            aggs[idx].tx = (uint64_t)d->ifi_obytes;
            aggs[idx].rxp = (uint64_t)d->ifi_ipackets;
            aggs[idx].txp = (uint64_t)d->ifi_opackets;
            aggs[idx].type = d->ifi_type;
            aggs[idx].has_link = true;
        } else if (p->ifa_addr->sa_family == AF_INET) {
            struct sockaddr_in *s4 = (struct sockaddr_in *)p->ifa_addr;
            inet_ntop(AF_INET, &s4->sin_addr, aggs[idx].ipv4, sizeof(aggs[idx].ipv4));
        } else if (p->ifa_addr->sa_family == AF_INET6 && aggs[idx].ipv6[0] == '\0') {
            struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)p->ifa_addr;
            if (!IN6_IS_ADDR_LINKLOCAL(&s6->sin6_addr)) {
                inet_ntop(AF_INET6, &s6->sin6_addr, aggs[idx].ipv6, sizeof(aggs[idx].ipv6));
            }
        }
    }
    freeifaddrs(ifap);

    double now = now_mono_sec();
    double dt = (g_net_seeded && now > g_net_prev_t) ? (now - g_net_prev_t) : 0.0;

    uint64_t sum_rx = 0, sum_tx = 0, sum_rxp = 0, sum_txp = 0;
    g_net_if_count = 0;
    int best_if = -1;
    double best_score = -1.0;

    @autoreleasepool {
        // Wi-Fi details come from CoreWiFi XPC calls, so refresh them every 4 s.
        if (g_wifi_cache_t <= 0.0 || now - g_wifi_cache_t >= 4.0) {
            g_wifi_cache_t = now;
            memset(&g_wifi_cache, 0, sizeof(g_wifi_cache));
            g_wifi_name[0] = '\0';
            CWInterface *wifi_if = [[CWWiFiClient sharedWiFiClient] interface];
            if (wifi_if.interfaceName) {
                copy_cstr_u8((uint8_t *)g_wifi_name, sizeof(g_wifi_name), wifi_if.interfaceName.UTF8String);
            }
            if (wifi_if && wifi_if.powerOn && wifi_if.rssiValue != 0) {
                g_wifi_cache.wifi_connected = 1u;
                g_wifi_cache.wifi_rssi = (int32_t)wifi_if.rssiValue;
                g_wifi_cache.wifi_noise = (int32_t)wifi_if.noiseMeasurement;
                g_wifi_cache.wifi_tx_rate_mbps = wifi_if.transmitRate;
                if (wifi_if.wlanChannel) {
                    g_wifi_cache.wifi_channel = (uint32_t)wifi_if.wlanChannel.channelNumber;
                    CWChannelBand b = wifi_if.wlanChannel.channelBand;
                    if (b == kCWChannelBand2GHz) copy_cstr_u8(g_wifi_cache.wifi_band, sizeof(g_wifi_cache.wifi_band), "2.4 GHz");
                    else if (b == kCWChannelBand5GHz) copy_cstr_u8(g_wifi_cache.wifi_band, sizeof(g_wifi_cache.wifi_band), "5 GHz");
                    else if (b == kCWChannelBand6GHz) copy_cstr_u8(g_wifi_cache.wifi_band, sizeof(g_wifi_cache.wifi_band), "6 GHz");
                }
                if (wifi_if.ssid && wifi_if.ssid.length > 0) {
                    copy_cstr_u8(g_wifi_cache.wifi_ssid, sizeof(g_wifi_cache.wifi_ssid), wifi_if.ssid.UTF8String);
                } else {
                    copy_cstr_u8(g_wifi_cache.wifi_ssid, sizeof(g_wifi_cache.wifi_ssid), "Connected");
                }
            }
        }
        out->wifi_connected = g_wifi_cache.wifi_connected;
        out->wifi_rssi = g_wifi_cache.wifi_rssi;
        out->wifi_noise = g_wifi_cache.wifi_noise;
        out->wifi_tx_rate_mbps = g_wifi_cache.wifi_tx_rate_mbps;
        out->wifi_channel = g_wifi_cache.wifi_channel;
        memcpy(out->wifi_ssid, g_wifi_cache.wifi_ssid, sizeof(out->wifi_ssid));
        memcpy(out->wifi_band, g_wifi_cache.wifi_band, sizeof(out->wifi_band));
        const char *wifi_name = g_wifi_name;

        for (uint32_t i = 0; i < n_aggs; i++) {
            if (!aggs[i].has_link) continue;
            bool is_vpn = (strncmp(aggs[i].name, "utun", 4) == 0 ||
                           strncmp(aggs[i].name, "ppp", 3) == 0 ||
                           strncmp(aggs[i].name, "ipsec", 5) == 0);
            bool is_wifi = (wifi_name[0] != '\0' && strcmp(aggs[i].name, wifi_name) == 0);

            // Avoid double-counting VPN virtual tunnels in total machine throughput when physical has bytes
            if (!is_vpn && aggs[i].is_up) {
                sum_rx += aggs[i].rx;
                sum_tx += aggs[i].tx;
                sum_rxp += aggs[i].rxp;
                sum_txp += aggs[i].txp;
            }

            if (aggs[i].ipv4[0] == '\0' && aggs[i].rx == 0 && aggs[i].tx == 0) continue;

            double irx = 0.0, itx = 0.0;
            if (dt > 0.0) {
                for (uint32_t j = 0; j < g_net_prev_if_count; j++) {
                    if (strcmp(g_net_prev_ifs[j].name, aggs[i].name) == 0) {
                        if (aggs[i].rx >= g_net_prev_ifs[j].rx) irx = (double)(aggs[i].rx - g_net_prev_ifs[j].rx) / dt;
                        if (aggs[i].tx >= g_net_prev_ifs[j].tx) itx = (double)(aggs[i].tx - g_net_prev_ifs[j].tx) / dt;
                        break;
                    }
                }
            }

            double score = (aggs[i].is_up ? 100.0 : 0.0) + (aggs[i].ipv4[0] ? 50.0 : 0.0) + (is_wifi ? 10.0 : 0.0) + (is_vpn ? -20.0 : 0.0) + irx + itx;
            if (score > best_score) { best_score = score; best_if = (int)i; }

            if (g_net_if_count < BSTATS_MAX_NET_IFS) {
                BStatsNetIfaceInfo *ni = &g_net_ifs[g_net_if_count++];
                memset(ni, 0, sizeof(*ni));
                ni->rx_bps = irx;
                ni->tx_bps = itx;
                ni->total_rx_bytes = aggs[i].rx;
                ni->total_tx_bytes = aggs[i].tx;
                ni->is_up = aggs[i].is_up ? 1u : 0u;
                ni->is_wifi = is_wifi ? 1u : 0u;
                copy_cstr_u8(ni->name, sizeof(ni->name), aggs[i].name);
                copy_cstr_u8(ni->ipv4, sizeof(ni->ipv4), aggs[i].ipv4);
                copy_cstr_u8(ni->kind, sizeof(ni->kind),
                             is_wifi ? "Wi-Fi" : (is_vpn ? "VPN" : (strncmp(aggs[i].name, "en", 2) == 0 ? "Ethernet" : "Interface")));
            }
        }
    }

    if (best_if >= 0) {
        copy_cstr_u8(out->active_iface, sizeof(out->active_iface), aggs[best_if].name);
        copy_cstr_u8(out->local_ipv4, sizeof(out->local_ipv4), aggs[best_if].ipv4);
        copy_cstr_u8(out->local_ipv6, sizeof(out->local_ipv6), aggs[best_if].ipv6);
    }
    out->iface_count = g_net_if_count;
    out->total_rx_bytes = sum_rx;
    out->total_tx_bytes = sum_tx;

    if (dt > 0.0) {
        if (sum_rx >= g_net_prev_rx) out->rx_bps = (double)(sum_rx - g_net_prev_rx) / dt;
        if (sum_tx >= g_net_prev_tx) out->tx_bps = (double)(sum_tx - g_net_prev_tx) / dt;
        if (sum_rxp >= g_net_prev_rxp) out->rx_pps = (double)(sum_rxp - g_net_prev_rxp) / dt;
        if (sum_txp >= g_net_prev_txp) out->tx_pps = (double)(sum_txp - g_net_prev_txp) / dt;
        out->valid = 1u;
    }

    g_net_prev_t = now;
    g_net_prev_rx = sum_rx;
    g_net_prev_tx = sum_tx;
    g_net_prev_rxp = sum_rxp;
    g_net_prev_txp = sum_txp;
    g_net_prev_if_count = n_aggs;
    for (uint32_t i = 0; i < n_aggs; i++) {
        strncpy(g_net_prev_ifs[i].name, aggs[i].name, sizeof(g_net_prev_ifs[i].name) - 1);
        g_net_prev_ifs[i].rx = aggs[i].rx;
        g_net_prev_ifs[i].tx = aggs[i].tx;
        g_net_prev_ifs[i].rx_p = aggs[i].rxp;
        g_net_prev_ifs[i].tx_p = aggs[i].txp;
    }
    g_net_seeded = true;

    pthread_mutex_lock(&g_ip_mu);
    if (g_public_ip[0] != '\0') {
        copy_cstr_u8(out->public_ipv4, sizeof(out->public_ipv4), g_public_ip);
    }
    bool need_refresh = g_public_ip_enabled && !g_public_ip_fetching && (now - g_public_ip_last_t > 300.0);
    pthread_mutex_unlock(&g_ip_mu);
    if (need_refresh) public_ip_fetch_async();
}


// ── Battery ────────────────────────────────────────────────────────────────

static void sample_battery_raw(BStatsBatterySample *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->time_remaining_min = -1;

    @autoreleasepool {
        CFTypeRef ps_info = IOPSCopyPowerSourcesInfo();
        if (ps_info) {
            CFArrayRef ps_list = IOPSCopyPowerSourcesList(ps_info);
            if (ps_list) {
                CFIndex n = CFArrayGetCount(ps_list);
                for (CFIndex i = 0; i < n; i++) {
                    CFDictionaryRef desc = IOPSGetPowerSourceDescription(ps_info, CFArrayGetValueAtIndex(ps_list, i));
                    if (!desc) continue;
                    NSDictionary *d = (__bridge NSDictionary *)desc;
                    NSString *type = d[@kIOPSTypeKey];
                    if (![type isEqualToString:@kIOPSInternalBatteryType]) continue;
                    out->present = 1u;
                    double cur = dict_num(d, @kIOPSCurrentCapacityKey);
                    double mx = dict_num(d, @kIOPSMaxCapacityKey);
                    if (mx > 0) out->pct = fmin(100.0, fmax(0.0, cur * 100.0 / mx));
                    out->is_charging = [d[@kIOPSIsChargingKey] boolValue] ? 1u : 0u;
                    out->fully_charged = [d[@kIOPSIsChargedKey] boolValue] ? 1u : 0u;
                    NSString *src = d[@kIOPSPowerSourceStateKey];
                    out->external_connected = [src isEqualToString:@kIOPSACPowerValue] ? 1u : 0u;
                    NSNumber *tr = out->is_charging ? d[@kIOPSTimeToFullChargeKey] : d[@kIOPSTimeToEmptyKey];
                    if ([tr isKindOfClass:[NSNumber class]] && tr.integerValue >= 0) {
                        out->time_remaining_min = (int64_t)tr.integerValue;
                    }
                    break;
                }
                CFRelease(ps_list);
            }
            CFRelease(ps_info);
        }

        io_service_t bat = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
        if (bat) {
            CFMutableDictionaryRef props_cf = NULL;
            if (IORegistryEntryCreateCFProperties(bat, &props_cf, kCFAllocatorDefault, 0) == kIOReturnSuccess && props_cf) {
                NSDictionary *p = (__bridge_transfer NSDictionary *)props_cf;
                NSDictionary *bdata = [p[@"BatteryData"] isKindOfClass:[NSDictionary class]] ? p[@"BatteryData"] : nil;
                out->present = 1u;
                out->cycle_count = dict_u64(p, @"CycleCount");
                out->design_capacity_mah = dict_u64(p, @"DesignCapacity");
                if (out->design_capacity_mah == 0 && bdata) out->design_capacity_mah = dict_u64(bdata, @"DesignCapacity");
                uint64_t raw_max = dict_u64(p, @"NominalChargeCapacity");
                if (raw_max == 0 && bdata) raw_max = dict_u64(bdata, @"NominalChargeCapacity");
                if (raw_max == 0 && bdata) raw_max = dict_u64(bdata, @"FullChargeCapacity");
                if (raw_max == 0) raw_max = dict_u64(p, @"AppleRawMaxCapacity");
                if (raw_max == 0) raw_max = dict_u64(p, @"MaxCapacity");
                uint64_t raw_cur = dict_u64(p, @"AppleRawCurrentCapacity");
                if (raw_cur == 0 && bdata) raw_cur = dict_u64(bdata, @"RemainingCapacity");
                if (raw_cur == 0) raw_cur = dict_u64(p, @"CurrentCapacity");
                out->max_capacity_mah = raw_max;
                out->current_capacity_mah = raw_cur;
                if (out->design_capacity_mah > 0 && out->max_capacity_mah > 0) {
                    out->health_pct = fmin(100.0, (double)out->max_capacity_mah * 100.0 / (double)out->design_capacity_mah);
                }
                double mv = dict_num(p, @"Voltage");
                int64_t ma = 0;
                NSNumber *amp = p[@"InstantAmperage"] ?: p[@"Amperage"];
                if ([amp isKindOfClass:[NSNumber class]]) ma = amp.longLongValue;
                out->voltage_v = mv / 1000.0;
                out->amperage_a = (double)ma / 1000.0;
                out->power_w = fabs(out->voltage_v * out->amperage_a);
                double temp_raw = dict_num(p, @"Temperature");
                if (temp_raw == 0.0) temp_raw = dict_num(p, @"VirtualTemperature");
                if (temp_raw > 0.0) {
                    double c = temp_raw / 100.0;
                    if (c >= 1.0 && c <= 100.0) out->temp_c = c;
                }
                if (out->external_connected == 0) out->external_connected = [p[@"ExternalConnected"] boolValue] ? 1u : 0u;
                if (out->is_charging == 0) out->is_charging = [p[@"IsCharging"] boolValue] ? 1u : 0u;
                NSDictionary *adapter = p[@"AdapterDetails"];
                if ([adapter isKindOfClass:[NSDictionary class]]) {
                    out->adapter_watts = dict_u64(adapter, @"Watts");
                }
            }
            IOObjectRelease(bat);
        }

        // AppleSmartBattery omits Temperature on some Apple Silicon Macs.
        // Fall back to the IOHID "gas gauge battery" thermal sensor.
        if (out->present && out->temp_c <= 0.0) {
            static double g_hid_bat_t = 0.0;
            static double g_hid_bat_c = -1.0;
            static double g_hid_bat_at = 0.0;
            double now_t = now_mono_sec();
            if (g_hid_bat_at <= 0.0 || now_t - g_hid_bat_at >= 5.0) {
                g_hid_bat_t = hid_battery_temp_c();
                g_hid_bat_c = (g_hid_bat_t > 0.0) ? g_hid_bat_t : -1.0;
                g_hid_bat_at = now_t;
            }
            if (g_hid_bat_c > 0.0) out->temp_c = g_hid_bat_c;
        }
        g_bat_last = *out;
        g_bat_last_t = now_mono_sec();

        if (!out->present) {
            copy_cstr_u8(out->state_text, sizeof(out->state_text), "AC Power");
        } else if (out->fully_charged) {
            copy_cstr_u8(out->state_text, sizeof(out->state_text), "Fully Charged");
        } else if (out->is_charging) {
            copy_cstr_u8(out->state_text, sizeof(out->state_text), "Charging");
        } else if (out->external_connected) {
            copy_cstr_u8(out->state_text, sizeof(out->state_text), "On AC (Holding)");
        } else {
            copy_cstr_u8(out->state_text, sizeof(out->state_text), "On Battery");
        }
        out->valid = 1u;
    }
}

// ── Sensors (IOHID Apple Silicon + SMC + Battery) ──────────────────────────

enum {
    SENSOR_CPU_CORE = 1u,
    SENSOR_GPU_CORE = 2u,
    SENSOR_CPU_DIE_FALLBACK = 3u,
    SENSOR_GPU_PROXIMITY_FALLBACK = 4u,
};

static uint32_t core_sensor_group(NSString *product) {
    NSString *name = product.lowercaseString;
    if ([name hasPrefix:@"pacc mtr temp"] || [name hasPrefix:@"eacc mtr temp"] ||
        [name hasPrefix:@"cpu core"] || [name hasPrefix:@"cpu p-core"] ||
        [name hasPrefix:@"cpu e-core"]) return SENSOR_CPU_CORE;
    if ([name hasPrefix:@"gpu mtr temp"] || [name hasPrefix:@"gpu core"] ||
        [name hasPrefix:@"gpu cluster"]) return SENSOR_GPU_CORE;
    return 0u;
}

typedef struct {
    const char *cpu[18];
    const char *gpu[8];
} CoreSmcKeys;

// SMC keys vary across chip generations. Sensor IDs checked against the open
// Stats hardware mapping: https://github.com/exelban/stats/blob/master/Modules/Sensors/values.swift
static CoreSmcKeys core_smc_keys(void) {
    const char *chip = g_cpu_brand;
    if (strcmp(chip, "Apple M1") == 0 || strncmp(chip, "Apple M1 ", 9) == 0) {
        return (CoreSmcKeys){
            .cpu = {"Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"},
            .gpu = {"Tg05", "Tg0D", "Tg0L", "Tg0T"},
        };
    }
    if (strcmp(chip, "Apple M2") == 0 || strncmp(chip, "Apple M2 ", 9) == 0) {
        return (CoreSmcKeys){
            .cpu = {"Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"},
            .gpu = {"Tg0f", "Tg0j"},
        };
    }
    if (strcmp(chip, "Apple M3") == 0 || strncmp(chip, "Apple M3 ", 9) == 0) {
        return (CoreSmcKeys){
            .cpu = {"Te05", "Te0L", "Te0P", "Te0S", "Tf04", "Tf09", "Tf0A", "Tf0B",
                    "Tf0D", "Tf0E", "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"},
            .gpu = {"Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"},
        };
    }
    if (strcmp(chip, "Apple M4") == 0 || strncmp(chip, "Apple M4 ", 9) == 0) {
        bool base = strcmp(chip, "Apple M4") == 0;
        // M4 Pro alternatives: https://github.com/exelban/stats/issues/3270
        bool pro = strcmp(chip, "Apple M4 Pro") == 0;
        return (CoreSmcKeys){
            .cpu = {"Te05", "Te0S", pro ? "Te06" : "Te09", pro ? "Te0T" : "Te0H",
                    "Tp01", "Tp05", "Tp09", "Tp0D", pro ? "Tp0H" : "Tp0V", "Tp0Y", "Tp0b", "Tp0e"},
            .gpu = {base ? "Tg0G" : "Tg1U", base ? "Tg0H" : "Tg1k", "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"},
        };
    }
    if (strcmp(chip, "Apple M5") == 0 || strncmp(chip, "Apple M5 ", 9) == 0) {
        return (CoreSmcKeys){
            .cpu = {"Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U",
                    "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"},
            .gpu = {"Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"},
        };
    }
    return (CoreSmcKeys){0};
}

static uint32_t append_core_smc_readings(BStatsSensorEntry *out, uint32_t count, uint32_t capacity,
                                         const char *const *keys, size_t key_count, uint32_t group) {
    for (uint32_t i = 0; i < count; i++) {
        if (out[i].group == group) return count;
    }
    for (size_t i = 0; i < key_count && keys[i] && count < capacity; i++) {
        double value;
        if (!smc_read_double(keys[i], &value) || !isfinite(value) || value <= 1.0 || value >= 130.0) continue;
        BStatsSensorEntry *entry = &out[count++];
        memset(entry, 0, sizeof(*entry));
        entry->value = value;
        entry->group = group;
        copy_cstr_u8(entry->name, sizeof(entry->name), keys[i]);
    }
    return count;
}

static uint32_t sample_sensors_raw(BStatsSensorEntry *out, uint32_t max_count) {
    if (!out || max_count == 0) return 0u;
    uint32_t count = 0;

    @autoreleasepool {
        // 1. Apple Silicon HID temperature sensors (read-only)
        hid_load_once();
        if (fn_hid_create && fn_hid_match && fn_hid_svcs && fn_hid_prop && fn_hid_ev && fn_hid_fval) {
            void *client = fn_hid_create(kCFAllocatorDefault);
            if (client) {
                NSDictionary *match = @{@"PrimaryUsagePage": @(0xff00), @"PrimaryUsage": @(5)};
                fn_hid_match(client, (__bridge CFDictionaryRef)match);
                CFArrayRef svcs = fn_hid_svcs(client);
                if (svcs) {
                    CFIndex n = CFArrayGetCount(svcs);
                    NSMutableSet<NSString *> *seen = [NSMutableSet set];
                    for (CFIndex i = 0; i < n && count < max_count; i++) {
                        void *svc = (void *)CFArrayGetValueAtIndex(svcs, i);
                        CFTypeRef prod = fn_hid_prop(svc, CFSTR("Product"));
                        if (!prod) continue;
                        if (CFGetTypeID(prod) != CFStringGetTypeID()) { CFRelease(prod); continue; }
                        NSString *name = (__bridge NSString *)prod;
                        void *ev = fn_hid_ev(svc, HID_EVENT_TEMP, 0, 0);
                        if (!ev) { CFRelease(prod); continue; }
                        double temp = fn_hid_fval(ev, HID_FIELD_TEMP);
                        CFRelease(ev);
                        if (isfinite(temp) && temp > 1.0 && temp < 130.0) {
                            // Deduplicate identical names by appending index if needed
                            NSString *disp = name;
                            int dup = 2;
                            while ([seen containsObject:disp]) {
                                disp = [NSString stringWithFormat:@"%@ %d", name, dup++];
                            }
                            [seen addObject:disp];
                            BStatsSensorEntry *e = &out[count++];
                            memset(e, 0, sizeof(*e));
                            e->kind = 0u;
                            e->value = temp;
                            e->group = core_sensor_group(name);
                            copy_cstr_u8(e->name, sizeof(e->name), disp.UTF8String);
                        }
                        CFRelease(prod);
                    }
                    CFRelease(svcs);
                }
                CFRelease(client);
            }
        }

        init_metadata_once();
        CoreSmcKeys keys = core_smc_keys();
        count = append_core_smc_readings(out, count, max_count, keys.cpu,
                                         sizeof(keys.cpu) / sizeof(keys.cpu[0]), SENSOR_CPU_CORE);
        count = append_core_smc_readings(out, count, max_count, keys.gpu,
                                         sizeof(keys.gpu) / sizeof(keys.gpu[0]), SENSOR_GPU_CORE);

        // 2. Supplemental read-only SMC keys for thermal alerts and fallback display.
        typedef struct SmcDesc { const char *key; const char *label; uint32_t kind; uint32_t group; } SmcDesc;
        static const SmcDesc kSmcKeys[] = {
            {"TC0P", "CPU Proximity", 0, 0u},
            {"TC0D", "CPU Die", 0, SENSOR_CPU_DIE_FALLBACK},
            {"TG0P", "GPU Proximity", 0, SENSOR_GPU_PROXIMITY_FALLBACK},
            {"TM0P", "Memory", 0, 0u},
            {"TB0T", "Battery", 0, 0u},
            {"TN0D", "NAND Flash", 0, 0u},
            {"PSTR", "System Power", 1, 0u},
            {"PC0C", "CPU Power", 1, 0u},
            {"PG0R", "GPU Power", 1, 0u},
            {"VP0R", "Bus Voltage", 2, 0u},
        };
        if (count < max_count) {
            for (size_t i = 0; i < sizeof(kSmcKeys) / sizeof(kSmcKeys[0]) && count < max_count; i++) {
                double val = 0.0;
                if (!smc_read_double(kSmcKeys[i].key, &val)) continue;
                if (kSmcKeys[i].kind == 0 && (val < 1.0 || val > 130.0)) continue;
                if (kSmcKeys[i].kind == 1 && (val < 0.0 || val > 400.0)) continue;
                if (kSmcKeys[i].kind == 2 && (val < 0.5 || val > 60.0)) continue;
                BStatsSensorEntry *e = &out[count++];
                memset(e, 0, sizeof(*e));
                e->kind = kSmcKeys[i].kind;
                e->group = kSmcKeys[i].group;
                e->value = val;
                copy_cstr_u8(e->name, sizeof(e->name), kSmcKeys[i].label);
            }
        }

        // 3. Always include real battery temperature, power & Apple Silicon system load if present
        BStatsBatterySample bat = {0};
        if (atomic_load(&g_polling_ms[BSTATS_MOD_BATTERY]) && g_bat_last_t > 0.0) {
            bat = g_bat_last;
        }
        if (bat.present) {
            io_service_t bat_svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
            if (bat_svc) {
                CFTypeRef ptd_cf = IORegistryEntryCreateCFProperty(bat_svc, CFSTR("PowerTelemetryData"), kCFAllocatorDefault, 0);
                if (ptd_cf && CFGetTypeID(ptd_cf) == CFDictionaryGetTypeID()) {
                    NSDictionary *ptd = (__bridge NSDictionary *)ptd_cf;
                    double sys_mw = dict_num(ptd, @"SystemLoad");
                    if (sys_mw > 0.0 && count < max_count) {
                        BStatsSensorEntry *e = &out[count++];
                        memset(e, 0, sizeof(*e));
                        e->kind = 1u;
                        e->value = sys_mw / 1000.0;
                        copy_cstr_u8(e->name, sizeof(e->name), "System Power");
                    }
                }
                if (ptd_cf) CFRelease(ptd_cf);
                IOObjectRelease(bat_svc);
            }
            if (bat.temp_c > 1.0 && bat.temp_c < 100.0 && count < max_count) {
                bool dup = false;
                for (uint32_t i = 0; i < count; i++) {
                    if (strcasecmp((const char *)out[i].name, "Battery") == 0) { dup = true; break; }
                }
                if (!dup) {
                    BStatsSensorEntry *e = &out[count++];
                    memset(e, 0, sizeof(*e));
                    e->kind = 0u;
                    e->value = bat.temp_c;
                    copy_cstr_u8(e->name, sizeof(e->name), "Battery Temp");
                }
            }
            if (bat.power_w > 0.01 && count < max_count) {
                BStatsSensorEntry *e = &out[count++];
                memset(e, 0, sizeof(*e));
                e->kind = 1u;
                e->value = bat.power_w;
                copy_cstr_u8(e->name, sizeof(e->name), "Battery Power");
            }
            if (bat.voltage_v > 0.5 && count < max_count) {
                BStatsSensorEntry *e = &out[count++];
                memset(e, 0, sizeof(*e));
                e->kind = 2u;
                e->value = bat.voltage_v;
                copy_cstr_u8(e->name, sizeof(e->name), "Battery Voltage");
            }
            if (fabs(bat.amperage_a) > 0.001 && count < max_count) {
                BStatsSensorEntry *e = &out[count++];
                memset(e, 0, sizeof(*e));
                e->kind = 3u;
                e->value = fabs(bat.amperage_a);
                copy_cstr_u8(e->name, sizeof(e->name), "Battery Current");
            }
        }
    }
    return count;
}

// ── Fans (SMC read-only; returns 0 cleanly on fanless Macs) ────────────────

static uint32_t sample_fans_raw(BStatsFanEntry *out, uint32_t max_count) {
    if (!out || max_count == 0) return 0u;
    double num_f = 0.0;
    if (!smc_read_double("FNum", &num_f)) return 0u;
    uint32_t n = (uint32_t)lround(num_f);
    if (n == 0) return 0u;
    if (n > BSTATS_MAX_FANS) n = BSTATS_MAX_FANS;
    if (n > max_count) n = max_count;

    uint32_t written = 0;
    for (uint32_t i = 0; i < n; i++) {
        char k_ac[8], k_mn[8], k_mx[8], k_tg[8], k_md[8];
        snprintf(k_ac, sizeof(k_ac), "F%uAc", i);
        snprintf(k_mn, sizeof(k_mn), "F%uMn", i);
        snprintf(k_mx, sizeof(k_mx), "F%uMx", i);
        snprintf(k_tg, sizeof(k_tg), "F%uTg", i);
        snprintf(k_md, sizeof(k_md), "F%uMd", i);
        double ac = 0, mn = 0, mx = 0, tg = 0, md = 0;
        if (!smc_read_double(k_ac, &ac)) continue;
        smc_read_double(k_mn, &mn);
        smc_read_double(k_mx, &mx);
        smc_read_double(k_tg, &tg);
        smc_read_double(k_md, &md);
        BStatsFanEntry *f = &out[written++];
        memset(f, 0, sizeof(*f));
        f->actual_rpm = ac;
        f->min_rpm = mn;
        f->max_rpm = mx > mn ? mx : 6000.0;
        f->target_rpm = tg;
        f->mode = (md >= 0.5) ? 1u : 0u;
        char label[32];
        snprintf(label, sizeof(label), "Fan #%u", i + 1);
        copy_cstr_u8(f->name, sizeof(f->name), label);
    }
    return written;
}

// ── Bluetooth (Async background refresh via system_profiler + IOBluetooth) ─

static int parse_pct_str(id obj) {
    if (!obj) return -1;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj intValue];
    if ([obj isKindOfClass:[NSString class]]) {
        int v = [(NSString *)obj intValue];
        if (v >= 0 && v <= 100 && [(NSString *)obj length] > 0) return v;
    }
    return -1;
}

static uint32_t classify_bt_minor(NSString *minor) {
    if (!minor) return 0u;
    NSString *m = minor.lowercaseString;
    if ([m containsString:@"headphone"] || [m containsString:@"headset"] || [m containsString:@"ear"]) return 1u;
    if ([m containsString:@"keyboard"]) return 2u;
    if ([m containsString:@"mouse"]) return 3u;
    if ([m containsString:@"trackpad"]) return 4u;
    if ([m containsString:@"speaker"] || [m containsString:@"audio"]) return 5u;
    return 0u;
}

static void refresh_bluetooth_worker(void) {
    @autoreleasepool {
        BStatsBtEntry tmp[BSTATS_MAX_BT];
        uint32_t count = 0;

        // Try `system_profiler SPBluetoothDataType -json` for accurate AirPods/Magic device batteries
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/system_profiler"];
        task.arguments = @[@"SPBluetoothDataType", @"-json"];
        NSPipe *pipe = [NSPipe pipe];
        task.standardOutput = pipe;
        task.standardError = [NSPipe pipe];
        NSError *launchErr = nil;
        if ([task launchAndReturnError:&launchErr]) {
            NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
            [task waitUntilExit];
            if (data.length > 0) {
                NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                NSArray *bt_arr = root[@"SPBluetoothDataType"];
                if ([bt_arr isKindOfClass:[NSArray class]] && bt_arr.count > 0) {
                    NSDictionary *info = bt_arr[0];
                    NSArray *conn = info[@"device_connected"];
                    if ([conn isKindOfClass:[NSArray class]]) {
                        for (NSDictionary *entry in conn) {
                            if (![entry isKindOfClass:[NSDictionary class]]) continue;
                            for (NSString *devName in entry) {
                                if (count >= BSTATS_MAX_BT) break;
                                NSDictionary *props = entry[devName];
                                if (![props isKindOfClass:[NSDictionary class]]) continue;
                                BStatsBtEntry *e = &tmp[count++];
                                memset(e, 0, sizeof(*e));
                                e->connected = 1u;
                                e->battery_pct = parse_pct_str(props[@"device_batteryLevelMain"]);
                                e->left_pct = parse_pct_str(props[@"device_batteryLevelLeft"]);
                                e->right_pct = parse_pct_str(props[@"device_batteryLevelRight"]);
                                e->case_pct = parse_pct_str(props[@"device_batteryLevelCase"]);
                                if (e->battery_pct < 0 && (e->left_pct >= 0 || e->right_pct >= 0)) {
                                    int s = 0, c = 0;
                                    if (e->left_pct >= 0) { s += e->left_pct; c++; }
                                    if (e->right_pct >= 0) { s += e->right_pct; c++; }
                                    if (c > 0) e->battery_pct = s / c;
                                }
                                e->minor_kind = classify_bt_minor(props[@"device_minorType"]);
                                copy_cstr_u8(e->name, sizeof(e->name), devName.UTF8String);
                            }
                        }
                    }
                    NSArray *not_conn = info[@"device_not_connected"];
                    if ([not_conn isKindOfClass:[NSArray class]]) {
                        for (NSDictionary *entry in not_conn) {
                            if (![entry isKindOfClass:[NSDictionary class]]) continue;
                            for (NSString *devName in entry) {
                                if (count >= BSTATS_MAX_BT) break;
                                NSDictionary *props = entry[devName];
                                if (![props isKindOfClass:[NSDictionary class]]) continue;
                                BStatsBtEntry *e = &tmp[count++];
                                memset(e, 0, sizeof(*e));
                                e->connected = 0u;
                                e->battery_pct = parse_pct_str(props[@"device_batteryLevelMain"]);
                                e->left_pct = parse_pct_str(props[@"device_batteryLevelLeft"]);
                                e->right_pct = parse_pct_str(props[@"device_batteryLevelRight"]);
                                e->case_pct = parse_pct_str(props[@"device_batteryLevelCase"]);
                                e->minor_kind = classify_bt_minor(props[@"device_minorType"]);
                                copy_cstr_u8(e->name, sizeof(e->name), devName.UTF8String);
                            }
                        }
                    }
                }
            }
        }

        pthread_mutex_lock(&g_bt_mu);
        memcpy(g_bt_entries, tmp, sizeof(BStatsBtEntry) * count);
        g_bt_count = count;
        g_bt_fetching = false;
        pthread_mutex_unlock(&g_bt_mu);
    }
}

void bstats_trigger_bluetooth_refresh(void) {
    pthread_mutex_lock(&g_bt_mu);
    if (g_bt_fetching) {
        pthread_mutex_unlock(&g_bt_mu);
        return;
    }
    g_bt_fetching = true;
    pthread_mutex_unlock(&g_bt_mu);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        refresh_bluetooth_worker();
        atomic_fetch_or(&g_changed_modules, 1u << BSTATS_MOD_BLUETOOTH);
    });
}

uint32_t bstats_sample_bluetooth(BStatsBtEntry *out, uint32_t max_count) {
    if (!out || max_count == 0) return 0u;
    pthread_mutex_lock(&g_bt_mu);
    uint32_t n = g_bt_count < max_count ? g_bt_count : max_count;
    if (n > 0) memcpy(out, g_bt_entries, sizeof(BStatsBtEntry) * n);
    pthread_mutex_unlock(&g_bt_mu);
    return n;
}

// ── Top Processes (CPU & RAM footprint) ────────────────────────────────────

typedef struct ProcRowWork {
    pid_t pid;
    double cpu_pct;
    uint64_t mem_bytes;
} ProcRowWork;

static int cmp_proc_cpu(const void *a, const void *b) {
    const ProcRowWork *x = (const ProcRowWork *)a;
    const ProcRowWork *y = (const ProcRowWork *)b;
    if (y->cpu_pct > x->cpu_pct) return 1;
    if (y->cpu_pct < x->cpu_pct) return -1;
    return 0;
}

static int cmp_proc_ram(const void *a, const void *b) {
    const ProcRowWork *x = (const ProcRowWork *)a;
    const ProcRowWork *y = (const ProcRowWork *)b;
    if (y->mem_bytes > x->mem_bytes) return 1;
    if (y->mem_bytes < x->mem_bytes) return -1;
    return 0;
}

static void fill_proc_labels(BStatsProcEntry *entry) {
    char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    char name[256] = {0};
    if (proc_pidpath(entry->pid, path, sizeof(path)) > 0) {
        const char *app_end = strstr(path, ".app/");
        if (app_end) {
            size_t length = (size_t)(app_end - path) + 4;
            if (length < sizeof(entry->app_path)) {
                memcpy(entry->app_path, path, length);
                NSString *bundlePath = [[NSString alloc] initWithBytes:path length:length encoding:NSUTF8StringEncoding];
                NSString *bundle = bundlePath.lastPathComponent.stringByDeletingPathExtension;
                copy_cstr_u8(entry->app_name, sizeof(entry->app_name), bundle.UTF8String);
            }
        }
    }
    if (proc_name(entry->pid, name, sizeof(name)) <= 0 || name[0] == '\0') {
        const char *slash = strrchr(path, '/');
        if (slash) copy_cstr_u8(entry->name, sizeof(entry->name), slash + 1);
        else {
            snprintf(name, sizeof(name), "PID %d", entry->pid);
            copy_cstr_u8(entry->name, sizeof(entry->name), name);
        }
    } else {
        copy_cstr_u8(entry->name, sizeof(entry->name), name);
    }
}

static uint64_t quittable_process_start(pid_t pid) {
    if (pid <= 1 || pid == getpid() || getuid() == 0) return 0;
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info)) return 0;
    if (info.pbi_uid != getuid() || info.pbi_ruid != getuid()) return 0;
    return info.pbi_start_tvsec * UINT64_C(1000000) + info.pbi_start_tvusec;
}

uint32_t bstats_quit_process(int32_t pid, uint64_t started_at) {
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        uint64_t current = quittable_process_start(pid);
        if (current == 0 || current != started_at) return 2u;

        if (app) return [app terminate] ? 1u : 3u;
        if (kill(pid, SIGTERM) == 0) return 1u;
        return errno == ESRCH ? 2u : 3u;
    }
}

static void sample_procs_raw(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) mach_timebase_info(&tb);

    int cap = proc_listallpids(NULL, 0);
    if (cap <= 0) return;
    cap += 64;
    pid_t *pids = calloc((size_t)cap, sizeof(pid_t));
    if (!pids) return;
    int got = proc_listallpids(pids, cap * (int)sizeof(pid_t));
    if (got <= 0) { free(pids); return; }
    size_t npids = (size_t)got;

    ProcPrev *next_prev = calloc(npids, sizeof(ProcPrev));
    ProcRowWork *rows = calloc(npids, sizeof(ProcRowWork));
    if (!next_prev || !rows) { free(pids); free(next_prev); free(rows); return; }

    double now = now_mono_sec();
    double dt_ns = (g_proc_seeded && now > g_proc_prev_t) ? (now - g_proc_prev_t) * 1e9 : 0.0;

    size_t n_next = 0, n_rows = 0;
    for (size_t i = 0; i < npids; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        struct proc_taskinfo ti;
        if (proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, sizeof(ti)) != (int)sizeof(ti)) continue;

        uint64_t cpu_raw = ti.pti_total_user + ti.pti_total_system;
        uint64_t cpu_ns = (uint64_t)((__uint128_t)cpu_raw * tb.numer / tb.denom);
        double pct = 0.0;
        if (dt_ns > 0.0 && g_proc_prev) {
            for (size_t j = 0; j < g_proc_prev_count; j++) {
                if (g_proc_prev[j].pid == pid) {
                    if (cpu_ns >= g_proc_prev[j].cpu_ns) {
                        pct = (double)(cpu_ns - g_proc_prev[j].cpu_ns) * 100.0 / dt_ns;
                    }
                    break;
                }
            }
        }
        next_prev[n_next].pid = pid;
        next_prev[n_next].cpu_ns = cpu_ns;
        n_next++;

        uint64_t mem = (uint64_t)ti.pti_resident_size;
        struct rusage_info_v4 ru;
        if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ru) == 0 && ru.ri_phys_footprint > 0) {
            mem = ru.ri_phys_footprint;
        }
        rows[n_rows].pid = pid;
        rows[n_rows].cpu_pct = pct;
        rows[n_rows].mem_bytes = mem;
        n_rows++;
    }

    qsort(rows, n_rows, sizeof(ProcRowWork), cmp_proc_cpu);
    g_top_cpu_count = (uint32_t)(n_rows < BSTATS_MAX_PROCS ? n_rows : BSTATS_MAX_PROCS);
    for (uint32_t i = 0; i < g_top_cpu_count; i++) {
        g_top_cpu[i] = (BStatsProcEntry) {
            .pid = rows[i].pid,
            .cpu_pct = rows[i].cpu_pct,
            .mem_bytes = rows[i].mem_bytes,
            .started_at = quittable_process_start(rows[i].pid),
        };
        fill_proc_labels(&g_top_cpu[i]);
    }

    qsort(rows, n_rows, sizeof(ProcRowWork), cmp_proc_ram);
    g_top_ram_count = (uint32_t)(n_rows < BSTATS_MAX_PROCS ? n_rows : BSTATS_MAX_PROCS);
    for (uint32_t i = 0; i < g_top_ram_count; i++) {
        g_top_ram[i] = (BStatsProcEntry) {
            .pid = rows[i].pid,
            .cpu_pct = rows[i].cpu_pct,
            .mem_bytes = rows[i].mem_bytes,
            .started_at = quittable_process_start(rows[i].pid),
        };
        fill_proc_labels(&g_top_ram[i]);
    }

    free(g_proc_prev);
    g_proc_prev = next_prev;
    g_proc_prev_count = n_next;
    g_proc_prev_t = now;
    g_proc_seeded = true;
    free(pids);
    free(rows);
}

// ── Clock formatting (arithmetic only; no per-call ICU formatters) ─────────

void bstats_clock_in_tz(const uint8_t *tz_bytes, size_t tz_len, uint32_t use_24h, uint32_t show_seconds, BStatsClockInfo *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    @autoreleasepool {
        NSTimeZone *tz = nil;
        if (tz_bytes && tz_len > 0) {
            NSString *name = [[NSString alloc] initWithBytes:tz_bytes length:tz_len encoding:NSUTF8StringEncoding];
            if (name && name.length > 0 && ![name isEqualToString:@"local"]) {
                tz = [NSTimeZone timeZoneWithName:name];
            }
        }
        if (!tz) tz = [NSTimeZone localTimeZone];

        time_t now = time(NULL);
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)now];
        NSInteger offset_sec = [tz secondsFromGMTForDate:date];
        out->utc_offset_min = (int32_t)(offset_sec / 60);

        time_t local = now + offset_sec;
        struct tm tmv;
        gmtime_r(&local, &tmv);
        out->hour = tmv.tm_hour;
        out->minute = tmv.tm_min;
        out->second = tmv.tm_sec;
        out->is_day = (tmv.tm_hour >= 6 && tmv.tm_hour < 18) ? 1 : 0;

        char time_buf[32];
        if (use_24h) {
            if (show_seconds) snprintf(time_buf, sizeof(time_buf), "%02d:%02d:%02d", tmv.tm_hour, tmv.tm_min, tmv.tm_sec);
            else snprintf(time_buf, sizeof(time_buf), "%02d:%02d", tmv.tm_hour, tmv.tm_min);
        } else {
            int h12 = tmv.tm_hour % 12;
            if (h12 == 0) h12 = 12;
            const char *ampm = tmv.tm_hour < 12 ? "AM" : "PM";
            if (show_seconds) snprintf(time_buf, sizeof(time_buf), "%d:%02d:%02d %s", h12, tmv.tm_min, tmv.tm_sec, ampm);
            else snprintf(time_buf, sizeof(time_buf), "%d:%02d %s", h12, tmv.tm_min, ampm);
        }
        copy_cstr_u8(out->time_str, sizeof(out->time_str), time_buf);

        static const char *const kDays[7] = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"};
        static const char *const kMonths[12] = {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"};
        char date_buf[64];
        snprintf(date_buf, sizeof(date_buf), "%s, %s %d", kDays[tmv.tm_wday % 7], kMonths[tmv.tm_mon % 12], tmv.tm_mday);
        copy_cstr_u8(out->date_str, sizeof(out->date_str), date_buf);

        NSString *abbr = [tz abbreviationForDate:date] ?: @"UTC";
        copy_cstr_u8(out->tz_abbr, sizeof(out->tz_abbr), abbr.UTF8String);
    }
}

// ── Background snapshot sampler ────────────────────────────────────────────

static int64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000L);
}

// Each sampler owns its cadence. Publish only the modules that acquired fresh data.
#define MODULE_BIT(id) (1u << (id))
#define PROCESS_SAMPLE (1u << BSTATS_MOD_COUNT)
static atomic_bool g_refresh_modules;
static atomic_bool g_polling_paused = true;

void bstats_set_module_polling(uint32_t module, uint32_t ms) {
    if (module < BSTATS_MOD_COUNT && atomic_exchange(&g_polling_ms[module], ms) != ms && g_sampler_wake) {
        dispatch_semaphore_signal(g_sampler_wake);
    }
}

void bstats_set_polling_paused(uint32_t paused) {
    if (atomic_exchange(&g_polling_paused, paused != 0u) != (paused != 0u) && g_sampler_wake) {
        dispatch_semaphore_signal(g_sampler_wake);
    }
}

void bstats_request_refresh(void) {
    atomic_store(&g_refresh_modules, true);
    if (g_sampler_wake) dispatch_semaphore_signal(g_sampler_wake);
}

uint32_t bstats_take_changed_modules(void) {
    return atomic_exchange(&g_changed_modules, 0u);
}

static uint32_t sample_due_modules(TelemetrySnapshot *s, uint32_t due) {
    if (due & MODULE_BIT(BSTATS_MOD_CPU)) sample_cpu_raw(&s->cpu);
    if (due & MODULE_BIT(BSTATS_MOD_GPU)) sample_gpu_raw(&s->gpu);
    if (due & MODULE_BIT(BSTATS_MOD_RAM)) sample_ram_raw(&s->ram);
    if (due & MODULE_BIT(BSTATS_MOD_DISK)) {
        sample_disk_io_raw(&s->disk);
        s->vol_count = g_disk_vol_count;
        memcpy(s->vols, g_disk_vols, sizeof(s->vols));
    }
    if (due & MODULE_BIT(BSTATS_MOD_NETWORK)) {
        sample_net_raw(&s->net);
        s->if_count = g_net_if_count;
        memcpy(s->ifs, g_net_ifs, sizeof(s->ifs));
    }
    if (due & MODULE_BIT(BSTATS_MOD_BATTERY)) sample_battery_raw(&s->bat);
    if (due & MODULE_BIT(BSTATS_MOD_SENSORS)) {
        s->sensor_count = sample_sensors_raw(s->sensors, BSTATS_MAX_SENSORS);
    }
    if (due & MODULE_BIT(BSTATS_MOD_FANS)) {
        s->fan_count = sample_fans_raw(s->fans, BSTATS_MAX_FANS);
    }
    if (due & MODULE_BIT(BSTATS_MOD_BLUETOOTH)) bstats_trigger_bluetooth_refresh();

    const uint32_t process_modules = MODULE_BIT(BSTATS_MOD_CPU) | MODULE_BIT(BSTATS_MOD_RAM);
    double now = now_mono_sec();
    bool visible = atomic_load(&g_proc_lists_visible);
    bool refresh = atomic_exchange(&g_proc_refresh, false);
    if (visible && (refresh || ((due & process_modules) &&
                   (g_procs_cache_t <= 0.0 || now - g_procs_cache_t >= 0.5)))) {
        sample_procs_raw();
        g_procs_cache_t = now;
        s->top_cpu_count = g_top_cpu_count;
        memcpy(s->top_cpu, g_top_cpu, sizeof(s->top_cpu));
        s->top_ram_count = g_top_ram_count;
        memcpy(s->top_ram, g_top_ram, sizeof(s->top_ram));
    }
    return (due & ~MODULE_BIT(BSTATS_MOD_BLUETOOTH)) | (refresh ? PROCESS_SAMPLE : 0u);
}

static void *telemetry_worker_main(void *arg) {
    (void)arg;
    TelemetrySnapshot work = g_snap;
    int64_t last[BSTATS_MOD_COUNT] = {0};
    while (!atomic_load(&g_tel_stop)) {
        bool refresh = atomic_exchange(&g_refresh_modules, false);
        bool paused = atomic_load(&g_polling_paused);
        int64_t now = mono_ms();
        int64_t wait_ms = INT64_MAX;
        uint32_t due = 0u;
        bool process_monitoring = false;
        for (uint32_t i = 0; i < BSTATS_MOD_COUNT; i++) {
            uint32_t interval = atomic_load(&g_polling_ms[i]);
            if (!interval) {
                last[i] = 0;
                continue;
            }
            if (i == BSTATS_MOD_CPU || i == BSTATS_MOD_RAM) process_monitoring = true;
            if (paused && !refresh) continue;
            int64_t remaining = last[i] + interval - now;
            if (refresh || remaining <= 0 || last[i] == 0) {
                due |= MODULE_BIT(i);
                last[i] = now;
            } else if (remaining < wait_ms) {
                wait_ms = remaining;
            }
        }
        bool process_refresh = !paused && process_monitoring && atomic_load(&g_proc_refresh);
        if (due == 0u && !process_refresh) {
            dispatch_time_t deadline = wait_ms == INT64_MAX ? DISPATCH_TIME_FOREVER :
                dispatch_time(DISPATCH_TIME_NOW, wait_ms * NSEC_PER_MSEC);
            dispatch_semaphore_wait(g_sampler_wake, deadline);
            continue;
        }
        uint32_t changed;
        @autoreleasepool {
            changed = sample_due_modules(&work, due);
        }
        pthread_mutex_lock(&g_snap_mu);
        g_snap = work;
        atomic_fetch_or(&g_changed_modules, changed);
        pthread_mutex_unlock(&g_snap_mu);
    }
    return NULL;
}

static void telemetry_begin(void) {
    g_sampler_wake = dispatch_semaphore_create(0);
    if (pthread_create(&g_tel_thread, NULL, telemetry_worker_main, NULL) == 0) {
        g_tel_thread_on = true;
    }
}

void bstats_telemetry_init(void) {
    pthread_once(&g_tel_once, telemetry_begin);
}

static void telemetry_worker_shutdown(void) {
    atomic_store(&g_tel_stop, true);
    if (g_tel_thread_on) {
        dispatch_semaphore_signal(g_sampler_wake);
        pthread_join(g_tel_thread, NULL);
        g_tel_thread_on = false;
    }
}

void bstats_sample_cpu(BStatsCpuSample *out) {
    if (!out) return;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    *out = g_snap.cpu;
    pthread_mutex_unlock(&g_snap_mu);
}

void bstats_sample_gpu(BStatsGpuSample *out) {
    if (!out) return;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    *out = g_snap.gpu;
    pthread_mutex_unlock(&g_snap_mu);
}

void bstats_sample_ram(BStatsRamSample *out) {
    if (!out) return;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    *out = g_snap.ram;
    pthread_mutex_unlock(&g_snap_mu);
}

void bstats_sample_disk_io(BStatsDiskIoSample *out) {
    if (!out) return;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    *out = g_snap.disk;
    out->volume_count = g_snap.vol_count;
    pthread_mutex_unlock(&g_snap_mu);
}

uint32_t bstats_sample_disk_volume(uint32_t index, BStatsDiskVolumeInfo *out) {
    if (!out) return 0u;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    uint32_t ok = 0u;
    if (index < g_snap.vol_count && index < BSTATS_MAX_VOLUMES) {
        *out = g_snap.vols[index];
        ok = 1u;
    }
    pthread_mutex_unlock(&g_snap_mu);
    return ok;
}

void bstats_sample_net(BStatsNetSample *out) {
    if (!out) return;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    *out = g_snap.net;
    out->iface_count = g_snap.if_count;
    pthread_mutex_unlock(&g_snap_mu);
}

uint32_t bstats_sample_net_iface(uint32_t index, BStatsNetIfaceInfo *out) {
    if (!out) return 0u;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    uint32_t ok = 0u;
    if (index < g_snap.if_count && index < BSTATS_MAX_NET_IFS) {
        *out = g_snap.ifs[index];
        ok = 1u;
    }
    pthread_mutex_unlock(&g_snap_mu);
    return ok;
}

void bstats_sample_battery(BStatsBatterySample *out) {
    if (!out) return;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    *out = g_snap.bat;
    pthread_mutex_unlock(&g_snap_mu);
}

uint32_t bstats_sample_sensors(BStatsSensorEntry *out, uint32_t max_count) {
    if (!out || max_count == 0u) return 0u;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    uint32_t n = g_snap.sensor_count;
    if (n > max_count) n = max_count;
    if (n > BSTATS_MAX_SENSORS) n = BSTATS_MAX_SENSORS;
    if (n > 0u) memcpy(out, g_snap.sensors, sizeof(BStatsSensorEntry) * n);
    pthread_mutex_unlock(&g_snap_mu);
    return n;
}

uint32_t bstats_sample_fans(BStatsFanEntry *out, uint32_t max_count) {
    if (!out || max_count == 0u) return 0u;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    uint32_t n = g_snap.fan_count;
    if (n > max_count) n = max_count;
    if (n > BSTATS_MAX_FANS) n = BSTATS_MAX_FANS;
    if (n > 0u) memcpy(out, g_snap.fans, sizeof(BStatsFanEntry) * n);
    pthread_mutex_unlock(&g_snap_mu);
    return n;
}

void bstats_set_process_lists_visible(uint32_t visible) {
    bool was_visible = atomic_exchange(&g_proc_lists_visible, visible != 0u);
    if (visible && !was_visible) {
        atomic_store(&g_proc_refresh, true);
        if (g_sampler_wake) dispatch_semaphore_signal(g_sampler_wake);
    }
}

uint32_t bstats_get_top_cpu_proc(uint32_t index, BStatsProcEntry *out) {
    if (!out) return 0u;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    uint32_t ok = 0u;
    if (index < g_snap.top_cpu_count && index < BSTATS_MAX_PROCS) {
        *out = g_snap.top_cpu[index];
        ok = 1u;
    }
    pthread_mutex_unlock(&g_snap_mu);
    return ok;
}

uint32_t bstats_get_top_ram_proc(uint32_t index, BStatsProcEntry *out) {
    if (!out) return 0u;
    bstats_telemetry_init();
    pthread_mutex_lock(&g_snap_mu);
    uint32_t ok = 0u;
    if (index < g_snap.top_ram_count && index < BSTATS_MAX_PROCS) {
        *out = g_snap.top_ram[index];
        ok = 1u;
    }
    pthread_mutex_unlock(&g_snap_mu);
    return ok;
}
