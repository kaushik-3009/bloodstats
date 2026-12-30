#import "stats_mac.h"

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ServiceManagement/ServiceManagement.h>
#import <UserNotifications/UserNotifications.h>

#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <string.h>
#include <unistd.h>

extern void bstats_telemetry_shutdown(void);
// Blood UI host ABI (pkg/ui/mac/shell_mac.m): used once at startup to initialize AppKit/menus
// without leaving a hidden window alive.
extern uint64_t blood_ui_open(uint64_t w, uint64_t h, const uint8_t *title, uint64_t title_len, uint64_t kind);
extern uint64_t blood_ui_close(uint64_t host);

// ── Event queue + POSIX wake pipe ──────────────────────────────────────────

#define EVENT_CAP 64u

static int g_wake_r = -1;
static int g_wake_w = -1;
static pthread_mutex_t g_ev_mu = PTHREAD_MUTEX_INITIALIZER;
static BStatsEvent g_ev_q[EVENT_CAP];
static uint32_t g_ev_head = 0;
static uint32_t g_ev_tail = 0;

static void push_event(BStatsEvent ev) {
    pthread_mutex_lock(&g_ev_mu);
    uint32_t next = (g_ev_head + 1u) % EVENT_CAP;
    if (next != g_ev_tail) {
        g_ev_q[g_ev_head] = ev;
        g_ev_head = next;
    }
    pthread_mutex_unlock(&g_ev_mu);

    if (g_wake_w >= 0) {
        uint8_t b = 1u;
        ssize_t ignored = write(g_wake_w, &b, 1);
        (void)ignored;
    }
}

int32_t bstats_wake_fd(void) {
    return (int32_t)g_wake_r;
}

uint32_t bstats_poll_event(BStatsEvent *out) {
    if (!out) return 0u;
    // Drain wake pipe bytes
    if (g_wake_r >= 0) {
        uint8_t buf[64];
        while (read(g_wake_r, buf, sizeof(buf)) > 0) {}
    }
    pthread_mutex_lock(&g_ev_mu);
    if (g_ev_tail == g_ev_head) {
        pthread_mutex_unlock(&g_ev_mu);
        return 0u;
    }
    *out = g_ev_q[g_ev_tail];
    g_ev_tail = (g_ev_tail + 1u) % EVENT_CAP;
    pthread_mutex_unlock(&g_ev_mu);
    return 1u;
}

// ── Color & string helpers ─────────────────────────────────────────────────

static NSColor *rgba_to_nscolor(uint32_t rgba) {
    CGFloat r = (CGFloat)((rgba >> 24) & 0xFFu) / 255.0;
    CGFloat g = (CGFloat)((rgba >> 16) & 0xFFu) / 255.0;
    CGFloat b = (CGFloat)((rgba >> 8) & 0xFFu) / 255.0;
    CGFloat a = (CGFloat)(rgba & 0xFFu) / 255.0;
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:a];
}

static NSString *u8_to_nsstr(const uint8_t *buf, size_t max_len) {
    if (!buf || max_len == 0) return @"";
    size_t n = strnlen((const char *)buf, max_len);
    if (n == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static bool is_menubar_dark(void) {
    NSAppearance *ap = [NSApp effectiveAppearance] ?: [NSAppearance currentDrawingAppearance];
    NSAppearanceName best = [ap bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    if (best) return [best isEqualToString:NSAppearanceNameDarkAqua];
    return bstats_is_dark_mode() != 0u;
}

static NSColor *fg_primary(bool dark) {
    return dark ? [NSColor colorWithWhite:1.0 alpha:0.94] : NSColor.whiteColor;
}

static NSColor *fg_secondary(bool dark) {
    return dark ? [NSColor colorWithWhite:1.0 alpha:0.60] : NSColor.whiteColor;
}

static NSColor *track_color(bool dark) {
    return dark ? [NSColor colorWithWhite:1.0 alpha:0.18] : [NSColor colorWithWhite:0.0 alpha:0.14];
}

static NSFont *mono_font(CGFloat size, NSFontWeight weight) {
    return [NSFont monospacedDigitSystemFontOfSize:size weight:weight];
}

// ── State ──────────────────────────────────────────────────────────────────

static bool g_inited = false;
static uint32_t g_combined_mode = 0u;
static uint32_t g_paused = 0u;
static uint32_t g_popup_active = 0u;
static uint32_t g_popup_module = 0u;
static uint32_t g_appearance_mode = 0u; // 0 system, 1 dark, 2 light

static NSStatusItem *g_items[BSTATS_MOD_COUNT];
static NSStatusItem *g_combined_item = nil;
static BStatsWidgetRender g_widgets[BSTATS_MOD_COUNT];
static bool g_has_widget[BSTATS_MOD_COUNT];
static NSSize g_widget_sizes[BSTATS_MOD_COUNT];
static bool g_widget_dirty[BSTATS_MOD_COUNT];

static id g_global_click_mon = nil;
static id g_local_click_mon = nil;
static id g_local_key_mon = nil;
static id g_theme_obs = nil;

static NSString *const kModuleAutosave[BSTATS_MOD_COUNT] = {
    @"BloodStats.CPU",
    @"BloodStats.GPU",
    @"BloodStats.RAM",
    @"BloodStats.Disk",
    @"BloodStats.Network",
    @"BloodStats.Battery",
    @"BloodStats.Sensors",
    @"BloodStats.Fans",
    @"BloodStats.Bluetooth",
    @"BloodStats.Clock",
};

static NSString *const kModuleTitles[BSTATS_MOD_COUNT] = {
    @"CPU", @"GPU", @"RAM", @"Disk", @"Network", @"Battery", @"Sensors", @"Fans", @"Bluetooth", @"Clock",
};

// ── Retina Menu Bar Widget Renderer ────────────────────────────────────────

static NSSize measure_text(NSString *s, NSFont *font) {
    if (!s || s.length == 0) return NSZeroSize;
    NSDictionary *attrs = @{NSFontAttributeName: font};
    NSSize sz = [s sizeWithAttributes:attrs];
    return NSMakeSize(ceil(sz.width), ceil(sz.height));
}

static void draw_text_at(NSString *s, NSFont *font, NSColor *color, CGFloat x, CGFloat y) {
    if (!s || s.length == 0) return;
    NSMutableDictionary *attrs = [@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: color,
    } mutableCopy];
    if ([color isEqual:NSColor.whiteColor]) {
        static NSShadow *whiteTextShadow;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            whiteTextShadow = [NSShadow new];
            whiteTextShadow.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.85];
            whiteTextShadow.shadowBlurRadius = 1.5;
        });
        attrs[NSShadowAttributeName] = whiteTextShadow;
    }
    [s drawAtPoint:NSMakePoint(x, y) withAttributes:attrs];
}

static CGFloat aligned_text_x(uint32_t alignment, CGFloat width, CGFloat left, CGFloat right, CGFloat automatic) {
    CGFloat spare = fmax(0.0, right - left - width);
    switch (alignment) {
        case 1u: return left;
        case 2u: return left + spare * 0.5;
        case 3u: return left + spare;
        default: return automatic;
    }
}

static CGFloat text_status_inset(const BStatsWidgetRender *w) {
    if (!w->colorize) return 0.0;
    switch (w->widget_kind) {
        case BSTATS_W_MINI:
        case BSTATS_W_LABEL:
        case BSTATS_W_SWAP:
        case BSTATS_W_STACK:
        case BSTATS_W_RAM_SWAP_MINI:
        case BSTATS_W_MEMORY_SWAP:
            return 9.0;
        default:
            return 0.0;
    }
}

static CGFloat bar_heading_width(const BStatsWidgetRender *w, CGFloat measured) {
    return w->text_alignment == 0u ? measured : fmax(measured, 22.0);
}

static NSSize compute_widget_size(const BStatsWidgetRender *w, bool dark) {
    CGFloat h = 22.0;
    NSString *lbl = u8_to_nsstr(w->label, sizeof(w->label));
    NSString *l1 = u8_to_nsstr(w->line1, sizeof(w->line1));
    NSString *l2 = u8_to_nsstr(w->line2, sizeof(w->line2));

    NSString *reserve = @"100%";
    CGFloat inset = text_status_inset(w);
    switch (w->widget_kind) {
        case BSTATS_W_MINI: {
            CGFloat w1 = measure_text(lbl, mono_font(7.5, NSFontWeightSemibold)).width;
            CGFloat w2 = measure_text(l1, mono_font(10.5, NSFontWeightSemibold)).width;
            CGFloat inner = fmax(w1, fmax(w2, measure_text(reserve, mono_font(10.5, NSFontWeightSemibold)).width));
            return NSMakeSize(fmax(28.0, inner + 6.0) + inset, h);
        }
        case BSTATS_W_LINE_CHART: {
            CGFloat cw = 36.0;
            if (w->show_label) {
                CGFloat lw = measure_text(l1, mono_font(9.5, NSFontWeightMedium)).width;
                cw += lw + 4.0;
            }
            return NSMakeSize(cw + 4.0, h);
        }
        case BSTATS_W_BAR_CHART: {
            CGFloat bw = 20.0;
            if (w->module_id == BSTATS_MOD_CPU && w->history_len > 2) {
                uint32_t bars = w->history_len > 16u ? 16u : w->history_len;
                bw = (CGFloat)bars * 2.5 + 4.0;
            } else if (w->module_id == BSTATS_MOD_RAM || w->module_id == BSTATS_MOD_DISK) {
                bw = 14.0;
            }
            if (w->show_label) {
                CGFloat lw = measure_text(lbl, mono_font(7.5, NSFontWeightSemibold)).width;
                bw += bar_heading_width(w, lw) + 3.0;
            }
            return NSMakeSize(bw + 4.0, h);
        }
        case BSTATS_W_PIE_CHART:
        case BSTATS_W_TACHOMETER: {
            CGFloat cw = (w->widget_kind == BSTATS_W_TACHOMETER) ? 22.0 : 18.0;
            if (w->show_label) {
                CGFloat lw = measure_text(l1, mono_font(9.5, NSFontWeightMedium)).width;
                cw += lw + 4.0;
            }
            return NSMakeSize(cw + 4.0, h);
        }
        case BSTATS_W_SWAP:
        case BSTATS_W_LABEL: {
            NSString *full = (w->show_label && lbl.length > 0)
                ? [NSString stringWithFormat:@"%@ %@", lbl, l1]
                : l1;
            CGFloat tw = measure_text(full, mono_font(11.5, NSFontWeightMedium)).width;
            return NSMakeSize(fmax(24.0, tw + 6.0) + inset, h);
        }
        case BSTATS_W_SPEED: {
            CGFloat w1 = measure_text(l1, mono_font(8.5, NSFontWeightMedium)).width;
            CGFloat w2 = measure_text(l2, mono_font(8.5, NSFontWeightMedium)).width;
            return NSMakeSize(fmax(measure_text(@"999.9 MiB/s", mono_font(8.5, NSFontWeightMedium)).width, fmax(w1, w2)) + 12.0, h);
        }
        case BSTATS_W_BATTERY: {
            CGFloat bw = 26.0;
            if (w->show_label && l1.length > 0) {
                bw += measure_text(l1, mono_font(10.5, NSFontWeightMedium)).width + 4.0;
            }
            return NSMakeSize(bw + 4.0, h);
        }
        case BSTATS_W_RAM_SWAP_MINI:
        case BSTATS_W_MEMORY_SWAP:
        case BSTATS_W_STACK: {
            CGFloat w1 = measure_text(l1, mono_font(8.5, NSFontWeightMedium)).width;
            CGFloat w2 = measure_text(l2, mono_font(8.5, NSFontWeightMedium)).width;
            NSString *stack_reserve = reserve;
            if (w->module_id == BSTATS_MOD_RAM) stack_reserve = @"999.9 GiB";
            if (w->widget_kind == BSTATS_W_MEMORY_SWAP) stack_reserve = @"";
            if (w->widget_kind == BSTATS_W_RAM_SWAP_MINI) stack_reserve = @"100%";
            if (w->module_id == BSTATS_MOD_SENSORS) stack_reserve = @"CPU 999°F";
            if (w->module_id == BSTATS_MOD_CPU) stack_reserve = @"U100 S100";
            CGFloat minWidth = measure_text(stack_reserve, mono_font(8.5, NSFontWeightMedium)).width;
            return NSMakeSize(fmax(w->widget_kind == BSTATS_W_RAM_SWAP_MINI ? 28.0 : 36.0,
                                   fmax(minWidth, fmax(w1, w2)) + 6.0) + inset, h);
        }
        case BSTATS_W_STATE: {
            CGFloat sw = 12.0;
            if (w->show_label && l1.length > 0) {
                sw += measure_text(l1, mono_font(10.5, NSFontWeightMedium)).width + 4.0;
            }
            return NSMakeSize(sw + 4.0, h);
        }
        case BSTATS_W_CLOCK: {
            if (l2.length > 0) {
                CGFloat w1 = measure_text(l1, mono_font(9.5, NSFontWeightSemibold)).width;
                CGFloat w2 = measure_text(l2, mono_font(7.5, NSFontWeightRegular)).width;
                return NSMakeSize(fmax(38.0, fmax(w1, w2) + 6.0), h);
            }
            CGFloat tw = measure_text(l1, mono_font(11.5, NSFontWeightMedium)).width;
            return NSMakeSize(fmax(36.0, tw + 6.0), h);
        }
        default:
            return NSMakeSize(34.0, h);
    }
    (void)dark;
}

static void draw_widget_in_rect(const BStatsWidgetRender *w, NSRect r, bool dark) {
    NSColor *fg = fg_primary(dark);
    NSColor *fg2 = fg_secondary(dark);
    NSColor *trk = track_color(dark);
    NSColor *accent = (w->accent_rgba != 0u) ? rgba_to_nscolor(w->accent_rgba) : [NSColor systemBlueColor];
    NSColor *accent2 = (w->secondary_rgba != 0u) ? rgba_to_nscolor(w->secondary_rgba) : [NSColor systemGreenColor];
    NSColor *valColor = (dark && w->colorize != 0u) ? accent : fg;

    NSString *lbl = u8_to_nsstr(w->label, sizeof(w->label));
    NSString *l1 = u8_to_nsstr(w->line1, sizeof(w->line1));
    NSString *l2 = u8_to_nsstr(w->line2, sizeof(w->line2));

    CGFloat ox = r.origin.x;
    CGFloat oy = r.origin.y;
    CGFloat rw = r.size.width;
    CGFloat rh = r.size.height;

    CGFloat inset = text_status_inset(w);
    if (inset > 0.0) {
        NSRect dot = NSMakeRect(ox + 3.0, oy + (rh - 5.0) * 0.5, 5.0, 5.0);
        NSBezierPath *marker = [NSBezierPath bezierPathWithOvalInRect:dot];
        [accent setFill];
        [marker fill];
        if (!dark) {
            [[NSColor colorWithWhite:0.0 alpha:0.65] setStroke];
            marker.lineWidth = 0.7;
            [marker stroke];
        }
        ox += inset;
        rw -= inset;
    }

    switch (w->widget_kind) {
        case BSTATS_W_MINI: {
            NSFont *fTop = mono_font(7.0, NSFontWeightSemibold);
            NSFont *fBot = mono_font(10.0, NSFontWeightSemibold);
            NSSize s1 = measure_text(lbl, fTop);
            NSSize s2 = measure_text(l1, fBot);
            CGFloat x1 = ox + (rw - s1.width) * 0.5;
            CGFloat x2 = ox + (rw - s2.width) * 0.5;
            draw_text_at(lbl, fTop, fg2, aligned_text_x(w->text_alignment, s1.width, ox + 3.0, ox + rw - 3.0, x1), oy + 12.0);
            draw_text_at(l1, fBot, valColor, aligned_text_x(w->text_alignment, s2.width, ox + 3.0, ox + rw - 3.0, x2), oy + 1.0);
            break;
        }
        case BSTATS_W_LINE_CHART: {
            CGFloat chartX = ox + 2.0;
            CGFloat chartW = 32.0;
            CGFloat chartY = oy + 3.0;
            CGFloat chartH = rh - 6.0;
            NSRect box = NSMakeRect(chartX, chartY, chartW, chartH);

            if (w->secondary_flag != 0u) {
                NSBezierPath *frame = [NSBezierPath bezierPathWithRoundedRect:box xRadius:2.0 yRadius:2.0];
                [trk setStroke];
                frame.lineWidth = 0.8;
                [frame stroke];
            } else {
                [[trk colorWithAlphaComponent:0.10] setFill];
                [[NSBezierPath bezierPathWithRoundedRect:box xRadius:2.0 yRadius:2.0] fill];
            }

            uint32_t n = w->history_len;
            if (n > BSTATS_MAX_HISTORY) n = BSTATS_MAX_HISTORY;
            if (n >= 2u) {
                // Primary series filled area + stroke
                NSBezierPath *fill = [NSBezierPath bezierPath];
                NSBezierPath *line = [NSBezierPath bezierPath];
                for (uint32_t i = 0; i < n; i++) {
                    CGFloat t = (CGFloat)i / (CGFloat)(n - 1u);
                    CGFloat v = fmin(1.0, fmax(0.0, (CGFloat)w->history[i]));
                    CGFloat px = chartX + 1.0 + t * (chartW - 2.0);
                    CGFloat py = chartY + 1.0 + v * (chartH - 2.0);
                    if (i == 0) {
                        [fill moveToPoint:NSMakePoint(px, chartY + 1.0)];
                        [fill lineToPoint:NSMakePoint(px, py)];
                        [line moveToPoint:NSMakePoint(px, py)];
                    } else {
                        [fill lineToPoint:NSMakePoint(px, py)];
                        [line lineToPoint:NSMakePoint(px, py)];
                    }
                    if (i == n - 1u) {
                        [fill lineToPoint:NSMakePoint(px, chartY + 1.0)];
                        [fill closePath];
                    }
                }
                [[accent colorWithAlphaComponent:0.28] setFill];
                [fill fill];
                [accent setStroke];
                line.lineWidth = 1.25;
                line.lineJoinStyle = NSLineJoinStyleRound;
                [line stroke];

                // Optional secondary series (e.g. Upload / Write)
                if (w->module_id == BSTATS_MOD_NETWORK || w->module_id == BSTATS_MOD_DISK) {
                    NSBezierPath *line2 = [NSBezierPath bezierPath];
                    for (uint32_t i = 0; i < n; i++) {
                        CGFloat t = (CGFloat)i / (CGFloat)(n - 1u);
                        CGFloat v = fmin(1.0, fmax(0.0, (CGFloat)w->history2[i]));
                        CGFloat px = chartX + 1.0 + t * (chartW - 2.0);
                        CGFloat py = chartY + 1.0 + v * (chartH - 2.0);
                        if (i == 0) [line2 moveToPoint:NSMakePoint(px, py)];
                        else [line2 lineToPoint:NSMakePoint(px, py)];
                    }
                    [accent2 setStroke];
                    line2.lineWidth = 1.1;
                    line2.lineJoinStyle = NSLineJoinStyleRound;
                    [line2 stroke];
                }
            }

            if (w->show_label && l1.length > 0) {
                NSFont *f = mono_font(9.5, NSFontWeightMedium);
                NSSize sz = measure_text(l1, f);
                draw_text_at(l1, f, valColor, aligned_text_x(w->text_alignment, sz.width, chartX + chartW + 4.0, ox + rw - 2.0, chartX + chartW + 4.0), oy + (rh - sz.height) * 0.5);
            }
            break;
        }
        case BSTATS_W_BAR_CHART: {
            CGFloat bx = ox + 2.0;
            if (w->show_label && lbl.length > 0) {
                NSFont *f = mono_font(7.0, NSFontWeightSemibold);
                NSSize sz = measure_text(lbl, f);
                CGFloat headingWidth = bar_heading_width(w, sz.width);
                draw_text_at(lbl, f, fg2, aligned_text_x(w->text_alignment, sz.width, bx, bx + headingWidth, bx), oy + (rh - sz.height) * 0.5);
                bx += headingWidth + 3.0;
            }
            CGFloat barY = oy + 3.5;
            CGFloat barH = rh - 7.0;

            if (w->module_id == BSTATS_MOD_CPU && w->history_len > 2u) {
                uint32_t bars = w->history_len > 16u ? 16u : w->history_len;
                for (uint32_t i = 0; i < bars; i++) {
                    CGFloat v = fmin(1.0, fmax(0.08, (CGFloat)w->history[i]));
                    CGFloat x = bx + (CGFloat)i * 2.5;
                    [trk setFill];
                    [[NSBezierPath bezierPathWithRect:NSMakeRect(x, barY, 1.8, barH)] fill];
                    NSColor *bc = (w->history2[i] > 0.5f) ? accent : accent2;
                    [bc setFill];
                    [[NSBezierPath bezierPathWithRect:NSMakeRect(x, barY, 1.8, barH * v)] fill];
                }
            } else {
                CGFloat bw = 8.0;
                NSRect track = NSMakeRect(bx, barY, bw, barH);
                [trk setFill];
                [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2.0 yRadius:2.0] fill];
                CGFloat p = fmin(1.0, fmax(0.0, (CGFloat)w->primary_pct / 100.0));
                if (p > 0.01) {
                    NSRect fill = NSMakeRect(bx, barY, bw, barH * p);
                    [accent setFill];
                    [[NSBezierPath bezierPathWithRoundedRect:fill xRadius:1.5 yRadius:1.5] fill];
                }
            }
            break;
        }
        case BSTATS_W_PIE_CHART: {
            CGFloat sz = 14.0;
            CGFloat cx = ox + 2.0 + sz * 0.5;
            CGFloat cy = oy + rh * 0.5;
            CGFloat radius = sz * 0.5 - 1.5;

            NSBezierPath *bg = [NSBezierPath bezierPath];
            [bg appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy) radius:radius startAngle:0 endAngle:360];
            [trk setStroke];
            bg.lineWidth = 2.6;
            [bg stroke];

            CGFloat p = fmin(1.0, fmax(0.0, (CGFloat)w->primary_pct / 100.0));
            if (p > 0.005) {
                NSBezierPath *arc = [NSBezierPath bezierPath];
                [arc appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy)
                                                radius:radius
                                            startAngle:90.0
                                              endAngle:90.0 - p * 360.0
                                             clockwise:YES];
                [accent setStroke];
                arc.lineWidth = 2.6;
                arc.lineCapStyle = NSLineCapStyleRound;
                [arc stroke];
            }

            if (w->show_label && l1.length > 0) {
                NSFont *f = mono_font(9.5, NSFontWeightMedium);
                NSSize tsz = measure_text(l1, f);
                draw_text_at(l1, f, valColor, aligned_text_x(w->text_alignment, tsz.width, ox + sz + 6.0, ox + rw - 2.0, ox + sz + 6.0), oy + (rh - tsz.height) * 0.5);
            }
            break;
        }
        case BSTATS_W_TACHOMETER: {
            CGFloat cx = ox + 11.0;
            CGFloat cy = oy + 6.5;
            CGFloat radius = 7.5;

            NSBezierPath *bg = [NSBezierPath bezierPath];
            [bg appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy) radius:radius startAngle:180.0 endAngle:0.0 clockwise:YES];
            [trk setStroke];
            bg.lineWidth = 2.4;
            bg.lineCapStyle = NSLineCapStyleRound;
            [bg stroke];

            CGFloat p = fmin(1.0, fmax(0.0, (CGFloat)w->primary_pct / 100.0));
            CGFloat angDeg = 180.0 - p * 180.0;
            if (p > 0.01) {
                NSBezierPath *arc = [NSBezierPath bezierPath];
                [arc appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy) radius:radius startAngle:180.0 endAngle:angDeg clockwise:YES];
                [accent setStroke];
                arc.lineWidth = 2.4;
                arc.lineCapStyle = NSLineCapStyleRound;
                [arc stroke];
            }

            CGFloat rad = angDeg * (CGFloat)M_PI / 180.0;
            NSBezierPath *needle = [NSBezierPath bezierPath];
            [needle moveToPoint:NSMakePoint(cx, cy)];
            [needle lineToPoint:NSMakePoint(cx + cos(rad) * (radius - 1.5), cy + sin(rad) * (radius - 1.5))];
            [fg setStroke];
            needle.lineWidth = 1.2;
            needle.lineCapStyle = NSLineCapStyleRound;
            [needle stroke];

            if (w->show_label && l1.length > 0) {
                NSFont *f = mono_font(9.5, NSFontWeightMedium);
                NSSize tsz = measure_text(l1, f);
                draw_text_at(l1, f, valColor, aligned_text_x(w->text_alignment, tsz.width, ox + 22.0, ox + rw - 2.0, ox + 22.0), oy + (rh - tsz.height) * 0.5);
            }
            break;
        }
        case BSTATS_W_SWAP:
        case BSTATS_W_LABEL: {
            NSString *full = (w->show_label && lbl.length > 0)
                ? [NSString stringWithFormat:@"%@ %@", lbl, l1]
                : l1;
            NSFont *f = mono_font(11.5, NSFontWeightMedium);
            NSSize sz = measure_text(full, f);
            draw_text_at(full, f, valColor, aligned_text_x(w->text_alignment, sz.width, ox + 3.0, ox + rw - 3.0, ox + 3.0), oy + (rh - sz.height) * 0.5);
            break;
        }
        case BSTATS_W_SPEED: {
            NSFont *f = mono_font(8.5, NSFontWeightMedium);
            // Upload / Write top row with tiny upward triangle dot
            NSColor *upColor = accent2;
            NSColor *dnColor = accent;
            NSBezierPath *up = [NSBezierPath bezierPath];
            [up moveToPoint:NSMakePoint(ox + 5.0, oy + 17.5)];
            [up lineToPoint:NSMakePoint(ox + 2.5, oy + 13.0)];
            [up lineToPoint:NSMakePoint(ox + 7.5, oy + 13.0)];
            [up closePath];
            [upColor setFill];
            [up fill];
            draw_text_at(l1, f, fg, aligned_text_x(w->text_alignment, measure_text(l1, f).width, ox + 10.0, ox + rw - 2.0, ox + 10.0), oy + 10.5);

            // Download / Read bottom row with tiny downward triangle
            NSBezierPath *dn = [NSBezierPath bezierPath];
            [dn moveToPoint:NSMakePoint(ox + 5.0, oy + 4.0)];
            [dn lineToPoint:NSMakePoint(ox + 2.5, oy + 8.5)];
            [dn lineToPoint:NSMakePoint(ox + 7.5, oy + 8.5)];
            [dn closePath];
            [dnColor setFill];
            [dn fill];
            draw_text_at(l2, f, fg, aligned_text_x(w->text_alignment, measure_text(l2, f).width, ox + 10.0, ox + rw - 2.0, ox + 10.0), oy + 0.5);
            break;
        }
        case BSTATS_W_BATTERY: {
            CGFloat bx = ox + 2.0;
            CGFloat bw = 20.0;
            CGFloat bh = 11.0;
            CGFloat by = oy + (rh - bh) * 0.5;
            NSRect body = NSMakeRect(bx, by, bw, bh);
            NSBezierPath *outline = [NSBezierPath bezierPathWithRoundedRect:body xRadius:2.5 yRadius:2.5];
            [fg2 setStroke];
            outline.lineWidth = 1.1;
            [outline stroke];

            // Battery nub
            NSRect nub = NSMakeRect(bx + bw + 0.8, by + 3.2, 2.0, 4.6);
            [fg2 setFill];
            [[NSBezierPath bezierPathWithRoundedRect:nub xRadius:1.0 yRadius:1.0] fill];

            CGFloat p = fmin(1.0, fmax(0.0, (CGFloat)w->primary_pct / 100.0));
            NSColor *fillColor = accent;
            if (w->secondary_flag != 0u) fillColor = [NSColor systemGreenColor];
            else if (p <= 0.15) fillColor = [NSColor systemRedColor];
            else if (p <= 0.30) fillColor = [NSColor systemOrangeColor];
            else if (w->colorize == 0u) fillColor = fg;

            CGFloat innerW = (bw - 4.0) * p;
            if (innerW > 1.0) {
                NSRect inner = NSMakeRect(bx + 2.0, by + 2.0, innerW, bh - 4.0);
                [fillColor setFill];
                [[NSBezierPath bezierPathWithRoundedRect:inner xRadius:1.2 yRadius:1.2] fill];
            }

            if (w->secondary_flag != 0u) {
                // Charging lightning bolt
                CGFloat mx = bx + bw * 0.5;
                CGFloat my = by + bh * 0.5;
                NSBezierPath *bolt = [NSBezierPath bezierPath];
                [bolt moveToPoint:NSMakePoint(mx + 1.0, my + 4.2)];
                [bolt lineToPoint:NSMakePoint(mx - 2.3, my - 0.3)];
                [bolt lineToPoint:NSMakePoint(mx + 0.2, my - 0.3)];
                [bolt lineToPoint:NSMakePoint(mx - 1.0, my - 4.2)];
                [bolt lineToPoint:NSMakePoint(mx + 2.3, my + 0.3)];
                [bolt lineToPoint:NSMakePoint(mx - 0.2, my + 0.3)];
                [bolt closePath];
                [(dark ? [NSColor blackColor] : [NSColor whiteColor]) setFill];
                [bolt fill];
            }

            if (w->show_label && l1.length > 0) {
                NSFont *f = mono_font(10.5, NSFontWeightMedium);
                NSSize sz = measure_text(l1, f);
                draw_text_at(l1, f, valColor, aligned_text_x(w->text_alignment, sz.width, bx + bw + 6.0, ox + rw - 2.0, bx + bw + 6.0), oy + (rh - sz.height) * 0.5);
            }
            break;
        }
        case BSTATS_W_RAM_SWAP_MINI:
        case BSTATS_W_MEMORY_SWAP:
        case BSTATS_W_STACK: {
            NSFont *f = mono_font(8.5, NSFontWeightMedium);
            CGFloat w1 = measure_text(l1, f).width;
            CGFloat w2 = measure_text(l2, f).width;
            bool compact = w->widget_kind == BSTATS_W_RAM_SWAP_MINI;
            CGFloat x1 = compact ? ox + (rw - w1) * 0.5 : ox + 3.0;
            CGFloat x2 = compact ? ox + (rw - w2) * 0.5 : ox + 3.0;
            draw_text_at(l1, f, valColor, aligned_text_x(w->text_alignment, w1, ox + 3.0, ox + rw - 3.0, x1), oy + 10.5);
            draw_text_at(l2, f, fg2, aligned_text_x(w->text_alignment, w2, ox + 3.0, ox + rw - 3.0, x2), oy + 0.5);
            break;
        }
        case BSTATS_W_STATE: {
            CGFloat d = 8.0;
            NSRect dot = NSMakeRect(ox + 2.0, oy + (rh - d) * 0.5, d, d);
            [accent setFill];
            [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
            if (w->show_label && l1.length > 0) {
                NSFont *f = mono_font(10.5, NSFontWeightMedium);
                NSSize sz = measure_text(l1, f);
                draw_text_at(l1, f, fg, aligned_text_x(w->text_alignment, sz.width, ox + d + 6.0, ox + rw - 2.0, ox + d + 6.0), oy + (rh - sz.height) * 0.5);
            }
            break;
        }
        case BSTATS_W_CLOCK: {
            if (l2.length > 0) {
                NSFont *f1 = mono_font(9.5, NSFontWeightSemibold);
                NSFont *f2 = mono_font(7.0, NSFontWeightRegular);
                NSSize s1 = measure_text(l1, f1);
                NSSize s2 = measure_text(l2, f2);
                draw_text_at(l1, f1, fg, aligned_text_x(w->text_alignment, s1.width, ox + 3.0, ox + rw - 3.0, ox + (rw - s1.width) * 0.5), oy + 10.0);
                draw_text_at(l2, f2, fg2, aligned_text_x(w->text_alignment, s2.width, ox + 3.0, ox + rw - 3.0, ox + (rw - s2.width) * 0.5), oy + 1.5);
            } else {
                NSFont *f = mono_font(11.5, NSFontWeightMedium);
                NSSize sz = measure_text(l1, f);
                draw_text_at(l1, f, fg, aligned_text_x(w->text_alignment, sz.width, ox + 3.0, ox + rw - 3.0, ox + 3.0), oy + (rh - sz.height) * 0.5);
            }
            break;
        }
        default:
            break;
    }
}

static NSImage *render_widget_image(const BStatsWidgetRender *w, bool dark) {
    NSSize sz = g_widget_sizes[w->module_id];
    BStatsWidgetRender snapshot = *w;
    NSImage *img = [NSImage imageWithSize:sz flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
        draw_widget_in_rect(&snapshot, dstRect, dark);
        return YES;
    }];
    img.template = NO;
    return img;
}

static NSImage *render_combined_image(bool dark) {
    struct {
        NSSize sizes[BSTATS_MOD_COUNT];
        bool show[BSTATS_MOD_COUNT];
    } layout;
    CGFloat totalW = 2.0;
    CGFloat h = 22.0;
    uint32_t shown = 0;

    for (uint32_t i = 0; i < BSTATS_MOD_COUNT; i++) {
        if (g_has_widget[i] && g_widgets[i].enabled != 0u) {
            layout.sizes[i] = g_widget_sizes[i];
            layout.show[i] = true;
            totalW += layout.sizes[i].width + (shown > 0 ? 4.0 : 0.0);
            shown++;
        } else {
            layout.show[i] = false;
            layout.sizes[i] = NSZeroSize;
        }
    }
    totalW += 2.0;

    if (shown == 0) {
        totalW = 52.0;
    }

    NSImage *img = [NSImage imageWithSize:NSMakeSize(totalW, h) flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
        if (shown == 0) {
            NSFont *f = mono_font(10.5, NSFontWeightSemibold);
            draw_text_at(@"Stats", f, fg_primary(dark), 8.0, 4.0);
            return YES;
        }
        CGFloat x = 2.0;
        NSColor *sep = dark ? [NSColor colorWithWhite:1.0 alpha:0.15] : [NSColor colorWithWhite:0.0 alpha:0.15];
        uint32_t idx = 0;
        for (uint32_t i = 0; i < BSTATS_MOD_COUNT; i++) {
            if (!layout.show[i]) continue;
            if (idx > 0) {
                [sep setFill];
                [[NSBezierPath bezierPathWithRect:NSMakeRect(x - 2.0, 4.0, 1.0, h - 8.0)] fill];
            }
            draw_widget_in_rect(&g_widgets[i], NSMakeRect(x, 0.0, layout.sizes[i].width, h), dark);
            x += layout.sizes[i].width + 4.0;
            idx++;
        }
        return YES;
    }];
    img.template = NO;
    return img;
}

// ── Objective-C Target for NSStatusItem clicks & context menu ──────────────

@interface BStatsMenuTarget : NSObject
- (void)onStatusClick:(id)sender;
- (void)onOpenDashboard:(id)sender;
- (void)handleReopenEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)replyEvent;
- (void)onOpenSettings:(id)sender;
- (void)onTogglePause:(id)sender;
- (void)onToggleCombined:(id)sender;
- (void)onRefresh:(id)sender;
- (void)onActivityMonitor:(id)sender;
- (void)onQuit:(id)sender;
@end

static BStatsMenuTarget *g_target = nil;

static NSRect status_item_screen_rect(NSStatusItem *item) {
    if (!item || !item.button || !item.button.window) return NSZeroRect;
    NSRect winRect = [item.button convertRect:item.button.bounds toView:nil];
    return [item.button.window convertRectToScreen:winRect];
}

static NSMenu *build_context_menu(uint32_t module_id) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"BloodStats"];
    NSString *title = (module_id < BSTATS_MOD_COUNT)
        ? [NSString stringWithFormat:@"BloodStats — %@", kModuleTitles[module_id]]
        : @"BloodStats";
    NSMenuItem *hdr = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    hdr.enabled = NO;
    [menu addItem:hdr];
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *dashboard = [[NSMenuItem alloc] initWithTitle:@"Open Dashboard" action:@selector(onOpenDashboard:) keyEquivalent:@"d"];
    dashboard.target = g_target;
    [menu addItem:dashboard];

    NSMenuItem *settings = [[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(onOpenSettings:) keyEquivalent:@","];
    settings.target = g_target;
    settings.tag = (NSInteger)module_id;
    [menu addItem:settings];

    NSMenuItem *comb = [[NSMenuItem alloc] initWithTitle:@"Combined Modules" action:@selector(onToggleCombined:) keyEquivalent:@""];
    comb.target = g_target;
    comb.state = g_combined_mode ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:comb];

    NSMenuItem *pause = [[NSMenuItem alloc] initWithTitle:(g_paused ? @"Resume Updates" : @"Pause Updates") action:@selector(onTogglePause:) keyEquivalent:@""];
    pause.target = g_target;
    [menu addItem:pause];

    NSMenuItem *refresh = [[NSMenuItem alloc] initWithTitle:@"Refresh Now" action:@selector(onRefresh:) keyEquivalent:@"r"];
    refresh.target = g_target;
    [menu addItem:refresh];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *actmon = [[NSMenuItem alloc] initWithTitle:@"Open Activity Monitor" action:@selector(onActivityMonitor:) keyEquivalent:@""];
    actmon.target = g_target;
    [menu addItem:actmon];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit BloodStats" action:@selector(onQuit:) keyEquivalent:@"q"];
    quit.target = g_target;
    [menu addItem:quit];

    return menu;
}

@implementation BStatsMenuTarget

- (void)onStatusClick:(id)sender {
    NSStatusBarButton *btn = (NSStatusBarButton *)sender;
    uint32_t mod = (uint32_t)btn.tag;
    NSEvent *ev = [NSApp currentEvent];
    bool isRight = ev && (ev.type == NSEventTypeRightMouseUp ||
                          ev.type == NSEventTypeRightMouseDown ||
                          ((ev.modifierFlags & NSEventModifierFlagControl) != 0));
    if (isRight) {
        NSStatusItem *item = (mod == BSTATS_MOD_COMBINED) ? g_combined_item : (mod < BSTATS_MOD_COUNT ? g_items[mod] : nil);
        if (item) {
            NSMenu *menu = build_context_menu(mod);
            [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, btn.bounds.size.height + 4.0) inView:btn];
        }
        return;
    }

    NSStatusItem *item = (mod == BSTATS_MOD_COMBINED) ? g_combined_item : (mod < BSTATS_MOD_COUNT ? g_items[mod] : nil);
    NSRect sr = status_item_screen_rect(item);
    BStatsEvent e;
    memset(&e, 0, sizeof(e));
    e.kind = BSTATS_EV_TOGGLE_POPUP;
    e.module_id = mod;
    e.anchor_x = (float)sr.origin.x;
    e.anchor_y = (float)sr.origin.y;
    e.anchor_w = (float)sr.size.width;
    e.anchor_h = (float)sr.size.height;
    push_event(e);
}

// Raise the dashboard when it is explicitly requested.
static void bstats_raise_main_window(void) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        for (NSWindow *w in [NSApp windows]) {
            if ((w.visible || w.miniaturized) && ![w isKindOfClass:[NSPanel class]] && [w.title isEqualToString:@"BloodStats"]) {
                if (w.miniaturized) [w deminiaturize:nil];
                [w makeKeyAndOrderFront:nil];
                break;
            }
        }
    }
}

uint32_t bstats_focus_settings(void) {
    @autoreleasepool {
        for (NSWindow *window in NSApp.windows) {
            if (![window.title isEqualToString:@"BloodStats Settings"]) continue;
            if (window.miniaturized) [window deminiaturize:nil];
            if (!window.visible) return 0u;
            [NSApp activateIgnoringOtherApps:YES];
            [window makeKeyAndOrderFront:nil];
            return window.keyWindow ? 1u : 0u;
        }
        return 0u;
    }
}

- (void)onOpenDashboard:(id)sender {
    (void)sender;
    bstats_raise_main_window();
    BStatsEvent e = { BSTATS_EV_OPEN_MAIN, 0, 0, 0, 0, 0 };
    push_event(e);
}

- (void)handleReopenEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)replyEvent {
    (void)event;
    (void)replyEvent;
    // Opening an existing instance from Finder requests the dashboard.
    bstats_raise_main_window();
    BStatsEvent e = { BSTATS_EV_OPEN_MAIN, 0, 0, 0, 0, 0 };
    push_event(e);
}

- (void)onOpenSettings:(id)sender {
    NSMenuItem *mi = (NSMenuItem *)sender;
    BStatsEvent e = { BSTATS_EV_OPEN_SETTINGS, (uint32_t)mi.tag, 0, 0, 0, 0 };
    push_event(e);
}

- (void)onTogglePause:(id)sender {
    (void)sender;
    BStatsEvent e = { BSTATS_EV_TOGGLE_PAUSE, 0, 0, 0, 0, 0 };
    push_event(e);
}

- (void)onToggleCombined:(id)sender {
    (void)sender;
    BStatsEvent e = { BSTATS_EV_TOGGLE_COMBINED, 0, 0, 0, 0, 0 };
    push_event(e);
}

- (void)onRefresh:(id)sender {
    (void)sender;
    BStatsEvent e = { BSTATS_EV_REFRESH, 0, 0, 0, 0, 0 };
    push_event(e);
}

- (void)onActivityMonitor:(id)sender {
    (void)sender;
    bstats_open_activity_monitor();
}

- (void)onQuit:(id)sender {
    (void)sender;
    BStatsEvent e = { BSTATS_EV_QUIT, 0, 0, 0, 0, 0 };
    push_event(e);
}

@end

// ── Status item management ─────────────────────────────────────────────────

static NSStatusItem *ensure_item(NSStatusItem * __strong *slot, uint32_t tag, NSString *autosave) {
    if (*slot) return *slot;
    NSStatusItem *item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    item.autosaveName = autosave;
    item.behavior = NSStatusItemBehaviorRemovalAllowed;
    item.button.tag = (NSInteger)tag;
    item.button.target = g_target;
    item.button.action = @selector(onStatusClick:);
    item.button.imagePosition = NSImageOnly;
    [item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    *slot = item;
    return item;
}

static bool point_in_any_status_item(NSPoint screenPt) {
    if (g_combined_item && g_combined_item.visible && NSPointInRect(screenPt, status_item_screen_rect(g_combined_item))) {
        return true;
    }
    for (uint32_t i = 0; i < BSTATS_MOD_COUNT; i++) {
        NSStatusItem *it = g_items[i];
        if (it && it.visible && NSPointInRect(screenPt, status_item_screen_rect(it))) {
            return true;
        }
    }
    return false;
}

static bool point_in_popup(NSPoint point) {
    for (NSWindow *window in NSApp.windows) {
        if (window.visible && [window isKindOfClass:NSPanel.class] &&
            [window.title isEqualToString:@"BloodStats"] && NSPointInRect(point, window.frame)) {
            return true;
        }
    }
    return false;
}

static void install_dismiss_monitors(void) {
    if (!g_global_click_mon) {
        g_global_click_mon = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)
                                                                  handler:^(NSEvent *ev) {
            (void)ev;
            if (!g_popup_active) return;
            NSPoint pt = [NSEvent mouseLocation];
            if (point_in_any_status_item(pt) || point_in_popup(pt)) return;
            BStatsEvent e = { BSTATS_EV_DISMISS_POPUP, g_popup_module, 0, 0, 0, 0 };
            push_event(e);
        }];
    }
    if (!g_local_click_mon) {
        g_local_click_mon = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)
                                                                 handler:^NSEvent *(NSEvent *ev) {
            if (g_popup_active && ev.window) {
                NSPoint pt = [ev.window convertPointToScreen:ev.locationInWindow];
                if (!point_in_any_status_item(pt) && !point_in_popup(pt)) {
                    BStatsEvent e = { BSTATS_EV_DISMISS_POPUP, g_popup_module, 0, 0, 0, 0 };
                    push_event(e);
                }
            }
            return ev;
        }];
    }
    if (!g_local_key_mon) {
        g_local_key_mon = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                               handler:^NSEvent *(NSEvent *ev) {
            if (g_popup_active && ev.keyCode == 53 /* Escape */) {
                BStatsEvent e = { BSTATS_EV_DISMISS_POPUP, g_popup_module, 0, 0, 0, 0 };
                push_event(e);
                return nil;
            }
            return ev;
        }];
    }
}

// ── Public C ABI ───────────────────────────────────────────────────────────

// The UI event loop is written in Blood. Use the same Objective-C runtime
// entry points as @autoreleasepool to drain AppKit objects after each turn.
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *pool);

uint64_t bstats_push_autorelease_pool(void) {
    return (uint64_t)(uintptr_t)objc_autoreleasePoolPush();
}

void bstats_pop_autorelease_pool(uint64_t pool) {
    objc_autoreleasePoolPop((void *)(uintptr_t)pool);
}

void bstats_init(void) {
    if (g_inited) return;
    g_inited = true;

    int fds[2] = {-1, -1};
    if (pipe(fds) == 0) {
        g_wake_r = fds[0];
        g_wake_w = fds[1];
        fcntl(g_wake_r, F_SETFL, fcntl(g_wake_r, F_GETFL, 0) | O_NONBLOCK);
        fcntl(g_wake_w, F_SETFL, fcntl(g_wake_w, F_GETFL, 0) | O_NONBLOCK);
    }

    @autoreleasepool {
        [NSApplication sharedApplication];
        // Finish AppKit launch (menus, delegate, reopen/quit handlers) via a temporary hidden
        // UI host. BloodStats keeps no native windows alive while hidden, so this must happen
        // before bstats_finish_launching registers the reopen handler and before the first
        // user-opened window would otherwise trigger finishLaunching late.
        uint64_t boot_host = blood_ui_open(1u, 1u, (const uint8_t *)"BloodStats", 10u, 0x80u);
        if (boot_host != 0u) blood_ui_close(boot_host);
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        g_target = [[BStatsMenuTarget alloc] init];
        bstats_telemetry_init();

        g_theme_obs = [[NSDistributedNotificationCenter defaultCenter]
            addObserverForName:@"AppleInterfaceThemeChangedNotification"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        bstats_commit_widgets();
                        BStatsEvent e = { BSTATS_EV_THEME_CHANGED, 0, 0, 0, 0, 0 };
                        push_event(e);
                    }];

        install_dismiss_monitors();
    }
}

void bstats_shutdown(void) {
    if (!g_inited) return;
    g_inited = false;
    @autoreleasepool {
        [[NSAppleEventManager sharedAppleEventManager] removeEventHandlerForEventClass:kCoreEventClass
                                                                                andEventID:kAEReopenApplication];
        if (g_global_click_mon) { [NSEvent removeMonitor:g_global_click_mon]; g_global_click_mon = nil; }
        if (g_local_click_mon) { [NSEvent removeMonitor:g_local_click_mon]; g_local_click_mon = nil; }
        if (g_local_key_mon) { [NSEvent removeMonitor:g_local_key_mon]; g_local_key_mon = nil; }
        if (g_theme_obs) { [[NSDistributedNotificationCenter defaultCenter] removeObserver:g_theme_obs]; g_theme_obs = nil; }
        if (g_combined_item) {
            [[NSStatusBar systemStatusBar] removeStatusItem:g_combined_item];
            g_combined_item = nil;
        }
        for (uint32_t i = 0; i < BSTATS_MOD_COUNT; i++) {
            if (g_items[i]) {
                [[NSStatusBar systemStatusBar] removeStatusItem:g_items[i]];
                g_items[i] = nil;
            }
        }
        g_target = nil;
    }
    bstats_telemetry_shutdown();
    if (g_wake_r >= 0) { close(g_wake_r); g_wake_r = -1; }
    if (g_wake_w >= 0) { close(g_wake_w); g_wake_w = -1; }
}

uint32_t bstats_is_dark_mode(void) {
    @autoreleasepool {
        NSString *style = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleInterfaceStyle"];
        if (style && [style caseInsensitiveCompare:@"Dark"] == NSOrderedSame) return 1u;
        return 0u;
    }
}

void bstats_set_app_appearance(uint32_t mode) {
    g_appearance_mode = mode;
    @autoreleasepool {
        if (mode == 1u) {
            NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        } else if (mode == 2u) {
            NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        } else {
            NSApp.appearance = nil;
        }
    }
}

uint32_t bstats_get_launch_at_login(void) {
    if (@available(macOS 13.0, *)) {
        @autoreleasepool {
            return [SMAppService mainAppService].status == SMAppServiceStatusEnabled ? 1u : 0u;
        }
    }
    return 0u;
}

uint32_t bstats_set_launch_at_login(uint32_t enabled) {
    if (@available(macOS 13.0, *)) {
        @autoreleasepool {
            NSError *err = nil;
            BOOL ok = NO;
            if (enabled) ok = [[SMAppService mainAppService] registerAndReturnError:&err];
            else ok = [[SMAppService mainAppService] unregisterAndReturnError:&err];
            return ok ? 1u : 0u;
        }
    }
    return 0u;
}

void bstats_open_activity_monitor(void) {
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithPath:@"/System/Applications/Utilities/Activity Monitor.app"];
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

void bstats_open_system_settings_network(void) {
    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.Network-Settings.extension"];
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

// Call after the UI shell has finished launching: its finishLaunching installs
// AppKit's default reopen handler, so ours must be registered afterwards.
void bstats_finish_launching(void) {
    @autoreleasepool {
        // The UI host switches to Regular when it creates its first window.
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [[NSAppleEventManager sharedAppleEventManager] setEventHandler:g_target
                                                            andSelector:@selector(handleReopenEvent:withReplyEvent:)
                                                          forEventClass:kCoreEventClass
                                                             andEventID:kAEReopenApplication];
    }
}

// ── User notifications (threshold alerts) ──────────────────────────────────

@interface BStatsNotifyDelegate : NSObject <UNUserNotificationCenterDelegate>
@end

@implementation BStatsNotifyDelegate
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    (void)center;
    (void)notification;
    if (@available(macOS 11.0, *)) {
        completionHandler(UNNotificationPresentationOptionBanner |
                          UNNotificationPresentationOptionList |
                          UNNotificationPresentationOptionSound);
    } else {
        completionHandler(UNNotificationPresentationOptionAlert | UNNotificationPresentationOptionSound);
    }
}
@end

static BStatsNotifyDelegate *g_notify_delegate = nil;

static void post_alert_notification(NSString *title, NSString *body) {
    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = title;
    content.body = body;
    content.sound = [UNNotificationSound defaultSound];
    NSString *ident = [[NSUUID UUID] UUIDString];
    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:ident content:content trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:req withCompletionHandler:^(NSError *error) {
        (void)error;
    }];
}

void bstats_notify(const uint8_t *title, size_t title_len, const uint8_t *body, size_t body_len) {
    @autoreleasepool {
        // Notifications require a bundled app with a bundle identifier.
        if ([NSBundle mainBundle].bundleIdentifier.length == 0) return;
        NSString *t = u8_to_nsstr(title, title_len);
        if (t.length == 0) t = @"BloodStats";
        NSString *b = u8_to_nsstr(body, body_len);

        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        if (!g_notify_delegate) {
            g_notify_delegate = [[BStatsNotifyDelegate alloc] init];
            center.delegate = g_notify_delegate;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
                UNAuthorizationStatus st = settings.authorizationStatus;
                if (st == UNAuthorizationStatusNotDetermined) {
                    [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                                          completionHandler:^(BOOL granted, NSError *err) {
                        (void)err;
                        if (granted) post_alert_notification(t, b);
                    }];
                } else if (st == UNAuthorizationStatusAuthorized || st == UNAuthorizationStatusProvisional) {
                    post_alert_notification(t, b);
                }
            }];
        });
    }
}

void bstats_set_combined_mode(uint32_t combined, uint32_t paused) {
    g_combined_mode = combined ? 1u : 0u;
    g_paused = paused ? 1u : 0u;
}

void bstats_update_widget(const BStatsWidgetRender *payload) {
    if (!payload || payload->module_id >= BSTATS_MOD_COUNT) return;
    uint32_t id = payload->module_id;
    BStatsWidgetRender previous = g_widgets[id];
    if (g_has_widget[id] && memcmp(&previous, payload, sizeof(previous)) == 0) return;
    g_widget_dirty[id] = previous.enabled || payload->enabled;
    NSSize size = compute_widget_size(payload, false);
    if (payload->text_alignment != 0u && payload->widget_kind != BSTATS_W_RAM_SWAP_MINI &&
        payload->widget_kind != BSTATS_W_BAR_CHART) size.width += 8.0;
    if (g_has_widget[id] && previous.widget_kind == payload->widget_kind &&
        payload->widget_kind != BSTATS_W_MEMORY_SWAP && previous.show_label == payload->show_label &&
        previous.text_alignment == payload->text_alignment &&
        previous.enabled && payload->enabled) {
        size.width = fmax(size.width, g_widget_sizes[id].width);
    }
    g_widget_sizes[id] = size;
    g_widgets[id] = *payload;
    g_has_widget[id] = true;
}

void bstats_commit_widgets(void) {
    if (!g_inited) return;
    @autoreleasepool {
        bool dark = (g_appearance_mode == 1u) ? true : (g_appearance_mode == 2u ? false : is_menubar_dark());

        static int last_mode = -1;
        static int last_dark = -1;
        static int last_paused = -1;
        bool repaint_all = last_mode != (int)g_combined_mode || last_dark != (int)dark ||
                           last_paused != (int)g_paused;
        last_mode = (int)g_combined_mode;
        last_dark = (int)dark;
        last_paused = (int)g_paused;
        bool dirty = repaint_all;
        for (uint32_t i = 0; i < BSTATS_MOD_COUNT; i++) dirty |= g_widget_dirty[i];
        if (!dirty) return;

        if (g_combined_mode != 0u) {
            for (uint32_t i = 0; i < BSTATS_MOD_COUNT; i++) {
                if (g_items[i]) g_items[i].visible = NO;
            }
            NSStatusItem *comb = ensure_item(&g_combined_item, BSTATS_MOD_COMBINED, @"BloodStats.Combined");
            comb.visible = YES;
            NSImage *img = render_combined_image(dark);
            comb.button.image = img;
            comb.button.alphaValue = g_paused ? 0.55 : 1.0;
            comb.button.toolTip = g_paused ? @"BloodStats (Paused)" : @"BloodStats — Click for overview";
        } else {
            if (g_combined_item) g_combined_item.visible = NO;
            bool any_visible = false;
            for (uint32_t i = 0; i < BSTATS_MOD_COUNT; i++) {
                if (g_has_widget[i] && g_widgets[i].enabled != 0u) {
                    NSStatusItem *item = ensure_item(&g_items[i], i, kModuleAutosave[i]);
                    item.visible = YES;
                    if (repaint_all || g_widget_dirty[i]) {
                        item.button.image = render_widget_image(&g_widgets[i], dark);
                    }
                    item.button.alphaValue = g_paused ? 0.55 : 1.0;
                    if (i == BSTATS_MOD_RAM) {
                        double level = g_widgets[i].secondary_pct;
                        NSString *pressure = level < 0.0 ? @"Unavailable" :
                            level >= 2.0 ? @"Critical" : level >= 1.0 ? @"Warning" : @"Normal";
                        item.button.toolTip = [NSString stringWithFormat:@"BloodStats — Memory pressure: %@", pressure];
                    } else {
                        item.button.toolTip = [NSString stringWithFormat:@"BloodStats — %@", kModuleTitles[i]];
                    }
                    any_visible = true;
                } else if (g_items[i]) {
                    g_items[i].visible = NO;
                }
            }
            // Never leave the menu bar completely invisible with zero way to reopen Settings!
            if (!any_visible) {
                NSStatusItem *comb = ensure_item(&g_combined_item, BSTATS_MOD_COMBINED, @"BloodStats.Combined");
                comb.visible = YES;
                NSImage *img = render_combined_image(dark);
                comb.button.image = img;
                comb.button.toolTip = @"BloodStats — Click to configure";
            }
        }
    }
    memset(g_widget_dirty, 0, sizeof(g_widget_dirty));
}

uint32_t bstats_anchor_panel_origin(uint32_t module_id, float panel_w, float panel_h, float *out_x, float *out_y, float *out_height) {
    if (!out_x || !out_y || !out_height) return 0u;
    @autoreleasepool {
        NSStatusItem *item = (module_id == BSTATS_MOD_COMBINED)
            ? g_combined_item
            : (module_id < BSTATS_MOD_COUNT ? g_items[module_id] : nil);
        if (!item || !item.visible) item = g_combined_item;

        NSRect sr = status_item_screen_rect(item);
        NSScreen *screen = nil;
        if (sr.size.width > 0 && sr.size.height > 0) {
            NSPoint center = NSMakePoint(NSMidX(sr), NSMidY(sr));
            for (NSScreen *sc in [NSScreen screens]) {
                if (NSPointInRect(center, sc.frame)) { screen = sc; break; }
            }
        }
        if (!screen) screen = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
        if (!screen) return 0u;

        NSRect vf = screen.visibleFrame;
        panel_h = fminf(panel_h, fmaxf(1.0f, (float)NSHeight(vf) - 16.0f));
        *out_height = panel_h;
        CGFloat x = 0.0;
        CGFloat y = 0.0;
        if (sr.size.width > 0 && sr.size.height > 0) {
            x = NSMidX(sr) - (CGFloat)panel_w * 0.5;
            y = NSMinY(sr) - (CGFloat)panel_h - 6.0;
        } else {
            x = NSMaxX(vf) - (CGFloat)panel_w - 12.0;
            y = NSMaxY(vf) - (CGFloat)panel_h - 8.0;
        }

        // Clamp safely inside visible screen bounds
        if (x + panel_w > NSMaxX(vf) - 8.0) x = NSMaxX(vf) - panel_w - 8.0;
        if (x < NSMinX(vf) + 8.0) x = NSMinX(vf) + 8.0;
        if (y < NSMinY(vf) + 8.0) y = NSMinY(vf) + 8.0;
        if (y + panel_h > NSMaxY(vf)) y = NSMaxY(vf) - panel_h;

        *out_x = (float)x;
        *out_y = (float)y;
        return 1u;
    }
}

void bstats_set_popup_active(uint32_t active, uint32_t module_id) {
    g_popup_active = active ? 1u : 0u;
    g_popup_module = module_id;
    @autoreleasepool {
        if (g_combined_item && g_combined_item.button) {
            g_combined_item.button.highlighted = (active && module_id == BSTATS_MOD_COMBINED) ? YES : NO;
        }
        for (uint32_t i = 0; i < BSTATS_MOD_COUNT; i++) {
            if (g_items[i] && g_items[i].button) {
                g_items[i].button.highlighted = (active && module_id == i && !g_combined_mode) ? YES : NO;
            }
        }
    }
}
