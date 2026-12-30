<div align="center">

<img src="docs/icon.png" alt="BloodStats icon" width="132" />

# BloodStats

**A tiny, native macOS menu bar system monitor.**
Built in **Blood `v0.0.26`** with a Metal dashboard and an Objective-C bridge for real Apple Silicon telemetry.

[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?style=flat-square&logo=apple&logoColor=white)](#requirements)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-c2182f?style=flat-square)](https://github.com/kaushik-3009/bloodstats)
[![Made with Blood](https://img.shields.io/badge/made%20with-Blood%20v0.0.26-9b1b30?style=flat-square)](https://github.com/anomalyco/blood)
[![License: MIT](https://img.shields.io/badge/license-MIT-4a90d9?style=flat-square)](LICENSE)
[![Release](https://img.shields.io/github/v/release/kaushik-3009/bloodstats?style=flat-square&color=1f883d&label=release)](https://github.com/kaushik-3009/bloodstats/releases/latest)
[![App size](https://img.shields.io/badge/app%20size-3.0%20MiB-555?style=flat-square)](#benchmarks)

[**Download for macOS**](https://github.com/kaushik-3009/bloodstats/releases/latest/download/BloodStats.dmg) · [**Website**](website/) · [**Benchmarks**](#benchmarks) · [**Build from source**](#build-from-source)

</div>

---

<div align="center">

<img src="website/assets/screens/dashboard_dark_overview.png" alt="BloodStats dashboard in dark mode" width="880" />

</div>

## Highlights

- **10 live modules** — CPU, GPU, Memory, Disk, Network, Battery, Sensors, Fans, Bluetooth and Clock.
- **Menu bar widgets** — pick from mini, line, bar, pie, tachometer, label, stack, state and speed styles per module. Native `⌘`-drag reorder works.
- **Metal dashboard** — a full sidebar dashboard with Overview and one detail page per module. Right-click a menu bar widget and choose **Open Dashboard**. BloodStats starts in the menu bar and stays there when you close the dashboard.
- **Combined Modules mode** — collapse all enabled modules into one menu bar item with an interactive overview popup.
- **Top processes** — CPU and Memory show up to 12 processes by default, with app icons, search, sorting by app or usage, and a Quit control in both the dashboard and menu bar popups. Set each limit in Settings.
- **Themes** — choose Blood, Ocean, Forest, Graphite, or System independently for light and dark appearance in General settings.
- **Per-module polling** — set each module’s update interval and turn its monitoring on or off independently of menu bar visibility.
- **Sensors** — see CPU, GPU, and battery temperature summaries alongside all reported readings, grouped by type. Choose **CPU / GPU averages** in Sensors settings to see both averages stacked in the menu bar.
- **Scrollable popups** — every menu bar popup has a fixed header and a scrollable body, so long lists stay reachable on small screens.
- **Private by default** — no accounts, no analytics, no tracking. Optional public IP lookup is off until you enable it.
- **Native settings and alerts** — Launch at Login, configurable widgets, and optional notifications for high CPU, high memory, high temperature and low battery.

## Benchmarks

Measured for 45 seconds on an 8 GiB Apple Silicon MacBook Air (Mac14,2) on 30 Dec 2026. BloodStats 0.1.0 and Stats 3.1.6 ran side by side in menu bar mode with their existing settings. Runtime figures cover main app processes. The installed apps had different active modules and polling intervals.

| Metric | BloodStats | Stats |
| :--- | ---: | ---: |
| Installed app bundle | 3.0 MiB | 21.8 MiB |
| Average CPU (one logical core = 100%) | 0.136% | 0.016% |
| Average physical memory footprint | 91.3 MiB | 36.1 MiB |
| Average resident memory | 51.9 MiB | 21.8 MiB |
| Average threads | 6.4 | 7.5 |

CPU comes from the change in cumulative user and system CPU time divided by elapsed time. Memory and thread counts are averages of 46 samples from macOS process accounting. Bundle sizes are allocated disk usage from `du -sk`.

## Modules

| Module | Data source | Menu bar widgets |
| :--- | :--- | :--- |
| **CPU** | Mach `host_processor_info`, `sysctl`, `getloadavg`, `proc_pidinfo` | Mini, Line, Bar (P/E cores), Pie, Tachometer, Label, Stack, State |
| **GPU** | IOKit `IOAccelerator` / `AGXAccelerator` | Mini, Line, Bar, Pie, Tachometer, Label, State |
| **Memory** | Mach `host_statistics64`, `vm.swapusage`, memory pressure, `proc_pid_rusage` | Mini, Line, Bar, Pie, Tachometer, Label, Stack, State |
| **Disk** | IOKit `IOBlockStorageDriver`, mounted volume APIs | Mini, Bar, Pie, Speed (R/W), Line, Label, State |
| **Network** | `getifaddrs`, CoreWLAN, opt-in public IP | Speed (↓/↑), Line, Label, State |
| **Battery** | `IOPowerSources`, IOKit `AppleSmartBattery` | Battery icon (+ bolt), Mini, Pie, Bar, Label, State |
| **Sensors** | Apple Silicon `IOHIDEventSystemClient`, read-only `AppleSMC`, thermal state | Mini, Label, Stack, Line, State |
| **Fans** | Read-only `AppleSMC` (passive cooling shown honestly on fanless Macs) | Mini, Tachometer, Label, Stack, State |
| **Bluetooth** | Async `system_profiler SPBluetoothDataType -json` | State, Label, Mini |
| **Clock** | `NSTimeZone`, `gmtime_r`, configurable world clocks | Clock, Label |

## Install

### Requirements

- Apple Silicon Mac (arm64)
- macOS 15 or newer

### Download

1. Get the latest **`BloodStats.dmg`** from [Releases](https://github.com/kaushik-3009/bloodstats/releases/latest).
2. Open the DMG and drag **BloodStats** into **Applications**.
3. The build is ad-hoc signed. On first launch, right-click **BloodStats** in Applications and choose **Open**.

> The repository is currently private. Make it public if other people should download the release and reach the website links.

## Build from source

Requires Xcode Command Line Tools and Blood `v0.0.26` at `~/.blood/bin/blood`.

```sh
# Typecheck and run the pure-Blood unit tests
~/.blood/bin/blood check
~/.blood/bin/blood test

# Build a release binary and signed BloodStats.app
./scripts/build_app.sh

# Build the DMG (and install to /Applications when INSTALL=1)
./scripts/make_dmg.sh
INSTALL=1 ./scripts/make_dmg.sh

# Run it
open build/BloodStats.app
open /Applications/BloodStats.app
```

## Screenshots

| Overview (dark) | Overview (light) |
| :---: | :---: |
| <img src="website/assets/screens/dashboard_dark_overview.png" width="420" alt="Dark overview" /> | <img src="website/assets/screens/dashboard_light_overview.png" width="420" alt="Light overview" /> |

| CPU (wide) | Settings |
| :---: | :---: |
| <img src="website/assets/screens/dashboard_wide_cpu.png" width="420" alt="CPU page" /> | <img src="website/assets/screens/settings_light_general.png" width="420" alt="Settings" /> |

## Website

The marketing site lives in [`website/`](website/) and is a static site with no build step. The root [`vercel.json`](vercel.json) points Vercel at `website/` as the output directory, so importing this repository into Vercel deploys it as-is. You can also preview it locally:

```sh
python3 -m http.server 8080 --directory website
```

## Project layout

- [`package.blood`](package.blood) — Blood package manifest.
- [`src/`](src/) — Pure Blood app: state, formatting, ABI bindings, telemetry coordinator, Metal canvas charts, dashboard (`mainwin.blood`), popups (`popups.blood`), settings, tests.
- [`macos/`](macos/) — Objective-C ARC bridge: `stats_telemetry.m` (sampling and caching), `stats_statusbar.m` (menu bar items and panels).
- [`scripts/`](scripts/) — Icon generator (`make_icon.swift`), app bundle builder (`build_app.sh`), DMG builder (`make_dmg.sh`).
- [`website/`](website/) — Static product site deployed with Vercel.
- [`docs/`](docs/) — README assets.

## Credits

Inspired by [`exelban/stats`](https://github.com/exelban/stats). Built with [Blood](https://github.com/anomalyco/blood). Licensed under the [MIT License](LICENSE).
