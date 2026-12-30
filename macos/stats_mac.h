#ifndef BLOODSTATS_MAC_H
#define BLOODSTATS_MAC_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Module IDs (kept in exact sync with src/types.blood)
#define BSTATS_MOD_CPU       0u
#define BSTATS_MOD_GPU       1u
#define BSTATS_MOD_RAM       2u
#define BSTATS_MOD_DISK      3u
#define BSTATS_MOD_NETWORK   4u
#define BSTATS_MOD_BATTERY   5u
#define BSTATS_MOD_SENSORS   6u
#define BSTATS_MOD_FANS      7u
#define BSTATS_MOD_BLUETOOTH 8u
#define BSTATS_MOD_CLOCK     9u
#define BSTATS_MOD_COMBINED  10u
#define BSTATS_MOD_COUNT     10u

// Widget kinds (kept in exact sync with src/types.blood)
#define BSTATS_W_MINI       0u
#define BSTATS_W_LINE_CHART 1u
#define BSTATS_W_BAR_CHART  2u
#define BSTATS_W_PIE_CHART  3u
#define BSTATS_W_TACHOMETER 4u
#define BSTATS_W_LABEL      5u
#define BSTATS_W_SPEED      6u
#define BSTATS_W_BATTERY    7u
#define BSTATS_W_STACK      8u
#define BSTATS_W_STATE      9u
#define BSTATS_W_CLOCK      10u
#define BSTATS_W_SWAP       11u
#define BSTATS_W_MEMORY_SWAP 12u
#define BSTATS_W_RAM_SWAP_MINI 13u

// Host event kinds delivered over wake fd
#define BSTATS_EV_NONE            0u
#define BSTATS_EV_TOGGLE_POPUP    1u
#define BSTATS_EV_OPEN_SETTINGS   2u
#define BSTATS_EV_DISMISS_POPUP   3u
#define BSTATS_EV_TOGGLE_PAUSE    4u
#define BSTATS_EV_TOGGLE_COMBINED 5u
#define BSTATS_EV_REFRESH         6u
#define BSTATS_EV_THEME_CHANGED   7u
#define BSTATS_EV_QUIT            8u
#define BSTATS_EV_OPEN_MAIN       9u

// Max array sizes for flat C ABI structs
#define BSTATS_MAX_CORES     64u
#define BSTATS_MAX_VOLUMES   8u
#define BSTATS_MAX_NET_IFS   8u
#define BSTATS_MAX_SENSORS   128u
#define BSTATS_MAX_FANS      8u
#define BSTATS_MAX_BT        16u
#define BSTATS_MAX_PROCS     25u
#define BSTATS_MAX_HISTORY   60u

typedef struct BStatsEvent {
    uint32_t kind;
    uint32_t module_id;
    float anchor_x;
    float anchor_y;
    float anchor_w;
    float anchor_h;
} BStatsEvent;

typedef struct BStatsCpuSample {
    uint64_t core_count;
    uint64_t physical_cores;
    uint64_t p_cores;
    uint64_t e_cores;
    uint64_t uptime_sec;
    uint64_t freq_mhz;
    double total_pct;
    double user_pct;
    double sys_pct;
    double idle_pct;
    double nice_pct;
    double load1;
    double load5;
    double load15;
    double core_pct[BSTATS_MAX_CORES];
    double core_user[BSTATS_MAX_CORES];
    double core_sys[BSTATS_MAX_CORES];
    uint8_t core_kind[BSTATS_MAX_CORES]; // 0 = E/other, 1 = P
    uint32_t valid;
    uint32_t _pad;
} BStatsCpuSample;

typedef struct BStatsGpuSample {
    double util_pct;
    double renderer_pct;
    double tiler_pct;
    double temp_c; // < 0 if unavailable
    uint64_t mem_used_bytes;
    uint64_t mem_alloc_bytes;
    uint64_t core_count;
    uint64_t freq_mhz;
    uint32_t valid;
    uint32_t _pad;
} BStatsGpuSample;

typedef struct BStatsRamSample {
    uint64_t total_bytes;
    uint64_t used_bytes;
    uint64_t app_bytes;
    uint64_t wired_bytes;
    uint64_t active_bytes;
    uint64_t inactive_bytes;
    uint64_t compressed_bytes;
    uint64_t purgeable_bytes;
    uint64_t cached_bytes;
    uint64_t free_bytes;
    uint64_t swap_total_bytes;
    uint64_t swap_used_bytes;
    uint64_t swap_free_bytes;
    uint64_t page_ins;
    uint64_t page_outs;
    double used_pct;
    double pressure_pct;
    uint32_t pressure_level; // 0 Normal, 1 Warning, 2 Critical
    uint32_t valid;
} BStatsRamSample;

typedef struct BStatsDiskIoSample {
    double read_bps;
    double write_bps;
    double read_iops;
    double write_iops;
    uint64_t total_read_bytes;
    uint64_t total_write_bytes;
    uint32_t volume_count;
    uint32_t valid;
} BStatsDiskIoSample;

typedef struct BStatsDiskVolumeInfo {
    uint64_t total_bytes;
    uint64_t free_bytes;
    uint64_t used_bytes;
    uint32_t is_root;
    uint32_t is_removable;
    uint8_t name[64];
    uint8_t mount[128];
    uint8_t fs_type[32];
    uint8_t smart[32];
} BStatsDiskVolumeInfo;

typedef struct BStatsNetSample {
    double rx_bps;
    double tx_bps;
    double rx_pps;
    double tx_pps;
    uint64_t total_rx_bytes;
    uint64_t total_tx_bytes;
    int32_t wifi_rssi;
    int32_t wifi_noise;
    double wifi_tx_rate_mbps;
    uint32_t wifi_channel;
    uint32_t wifi_connected;
    uint32_t iface_count;
    uint32_t valid;
    uint8_t active_iface[32];
    uint8_t local_ipv4[64];
    uint8_t local_ipv6[64];
    uint8_t wifi_ssid[64];
    uint8_t wifi_band[16];
    uint8_t public_ipv4[64];
} BStatsNetSample;

typedef struct BStatsNetIfaceInfo {
    double rx_bps;
    double tx_bps;
    uint64_t total_rx_bytes;
    uint64_t total_tx_bytes;
    uint32_t is_up;
    uint32_t is_wifi;
    uint8_t name[32];
    uint8_t ipv4[64];
    uint8_t kind[24];
} BStatsNetIfaceInfo;

typedef struct BStatsBatterySample {
    uint32_t present;
    uint32_t is_charging;
    uint32_t external_connected;
    uint32_t fully_charged;
    double pct;
    double health_pct;
    double voltage_v;
    double amperage_a;
    double power_w;
    double temp_c;
    int64_t time_remaining_min; // -1 if unknown/calculating
    uint64_t cycle_count;
    uint64_t design_capacity_mah;
    uint64_t max_capacity_mah;
    uint64_t current_capacity_mah;
    uint64_t adapter_watts;
    uint32_t valid;
    uint32_t _pad;
    uint8_t state_text[32];
} BStatsBatterySample;

typedef struct BStatsSensorEntry {
    double value;
    uint32_t kind; // 0 = temp (C), 1 = power (W), 2 = voltage (V), 3 = current (A)
    uint32_t group; // 0 other, 1 CPU core, 2 GPU core/cluster, 3 CPU die fallback, 4 GPU proximity fallback
    uint8_t name[64];
} BStatsSensorEntry;

typedef struct BStatsFanEntry {
    double actual_rpm;
    double min_rpm;
    double max_rpm;
    double target_rpm;
    uint32_t mode; // 0 auto, 1 manual/forced
    uint32_t _pad;
    uint8_t name[32];
} BStatsFanEntry;

typedef struct BStatsBtEntry {
    int32_t battery_pct; // -1 if unavailable
    int32_t left_pct;    // -1 if unavailable
    int32_t right_pct;   // -1 if unavailable
    int32_t case_pct;    // -1 if unavailable
    uint32_t connected;
    uint32_t minor_kind; // 0 other, 1 headphones, 2 keyboard, 3 mouse, 4 trackpad, 5 speaker
    uint8_t name[64];
} BStatsBtEntry;

typedef struct BStatsProcEntry {
    int32_t pid;
    uint32_t _pad;
    double cpu_pct;
    uint64_t mem_bytes;
    uint64_t started_at; // Nonzero for processes this user can quit.
    uint8_t name[64];
    uint8_t app_name[96];
    uint8_t app_path[1024];
} BStatsProcEntry;

typedef struct BStatsClockInfo {
    int32_t hour;
    int32_t minute;
    int32_t second;
    int32_t is_day;
    int32_t utc_offset_min;
    int32_t _pad;
    uint8_t time_str[32];
    uint8_t date_str[64];
    uint8_t tz_abbr[16];
} BStatsClockInfo;

// Status item render payload passed from Blood to Objective-C Retina renderer
typedef struct BStatsWidgetRender {
    uint32_t module_id;
    uint32_t enabled;
    uint32_t widget_kind;
    uint32_t show_label;
    uint32_t colorize;
    uint32_t active;
    uint32_t secondary_flag; // e.g., charging for Battery, has_frame for charts
    uint32_t accent_rgba;    // 0xRRGGBBAA
    uint32_t secondary_rgba; // 0xRRGGBBAA (upload / sys / P-core / etc.)
    uint32_t history_len;
    double primary_pct;      // 0..100
    double secondary_pct;    // 0..100, or memory pressure tier (-1 if unavailable)
    uint32_t text_alignment;   // 0 automatic, 1 left, 2 center, 3 right
    uint32_t alignment_padding;
    float history[BSTATS_MAX_HISTORY];
    float history2[BSTATS_MAX_HISTORY];
    uint8_t label[16];
    uint8_t line1[32];
    uint8_t line2[32];
} BStatsWidgetRender;

// Initialization / lifecycle / events
void bstats_init(void);
void bstats_shutdown(void);
int32_t bstats_wake_fd(void);
void bstats_set_module_polling(uint32_t module, uint32_t ms);
void bstats_set_polling_paused(uint32_t paused);
void bstats_request_refresh(void);
uint32_t bstats_take_changed_modules(void);
uint32_t bstats_focus_settings(void);
uint32_t bstats_poll_event(BStatsEvent *out);
uint32_t bstats_is_dark_mode(void);
void bstats_set_app_appearance(uint32_t mode); // 0=system, 1=dark, 2=light
uint32_t bstats_get_launch_at_login(void);
uint32_t bstats_set_launch_at_login(uint32_t enabled);
void bstats_open_activity_monitor(void);
void bstats_open_system_settings_network(void);
void bstats_trigger_public_ip_refresh(void);
void bstats_set_public_ip_enabled(uint32_t enabled);
void bstats_trigger_bluetooth_refresh(void);
uint64_t bstats_host_name(uint8_t *out, size_t cap);
uint64_t bstats_os_version(uint8_t *out, size_t cap);
uint64_t bstats_cpu_brand(uint8_t *out, size_t cap);
uint64_t bstats_gpu_name(uint8_t *out, size_t cap);
uint32_t bstats_thermal_state(void); // 0 Nominal, 1 Fair, 2 Serious, 3 Critical
uint64_t bstats_config_dir(uint8_t *out, size_t cap);
void bstats_notify(const uint8_t *title, size_t title_len, const uint8_t *body, size_t body_len);
void bstats_finish_launching(void);
void bstats_telemetry_init(void);

// Telemetry sampling
void bstats_sample_cpu(BStatsCpuSample *out);
void bstats_sample_gpu(BStatsGpuSample *out);
void bstats_sample_ram(BStatsRamSample *out);
void bstats_sample_disk_io(BStatsDiskIoSample *out);
uint32_t bstats_sample_disk_volume(uint32_t index, BStatsDiskVolumeInfo *out);
void bstats_sample_net(BStatsNetSample *out);
uint32_t bstats_sample_net_iface(uint32_t index, BStatsNetIfaceInfo *out);
void bstats_sample_battery(BStatsBatterySample *out);
uint32_t bstats_sample_sensors(BStatsSensorEntry *out, uint32_t max_count);
uint32_t bstats_sample_fans(BStatsFanEntry *out, uint32_t max_count);
uint32_t bstats_sample_bluetooth(BStatsBtEntry *out, uint32_t max_count);
void bstats_set_process_lists_visible(uint32_t visible);
uint32_t bstats_get_top_cpu_proc(uint32_t index, BStatsProcEntry *out);
uint32_t bstats_get_top_ram_proc(uint32_t index, BStatsProcEntry *out);
uint32_t bstats_quit_process(int32_t pid, uint64_t started_at);
void bstats_clock_in_tz(const uint8_t *tz_bytes, size_t tz_len, uint32_t use_24h, uint32_t show_seconds, BStatsClockInfo *out);

// Status bar rendering & anchoring
void bstats_set_combined_mode(uint32_t combined, uint32_t paused);
void bstats_update_widget(const BStatsWidgetRender *payload);
void bstats_commit_widgets(void);
uint32_t bstats_anchor_panel_origin(uint32_t module_id, float panel_w, float panel_h, float *out_x, float *out_y, float *out_height);
void bstats_set_popup_active(uint32_t active, uint32_t module_id);

#ifdef __cplusplus
}
#endif

#endif // BLOODSTATS_MAC_H
