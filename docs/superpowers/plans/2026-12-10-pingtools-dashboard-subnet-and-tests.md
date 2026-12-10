# PingTools v2.1 — Live Dashboard, Subnet Scanner Fix, Architecture Deepening & All-Feature Test Plan

> **For agentic workers:** Executed via `chief-of-code` waves using OpenCode workers (`opencode-go/deepseek-v4.1-flash#max`), enforcing TDD (fail -> pass -> refactor) and strict 1–5 file ownership per slice.

**Goal:** Fix all Subnet Scanner reliability and UX defects, deepen the codebase architecture around testable seams (`SubnetProbeAdapter`, `ConcurrentPool`, `NetworkMonitor`, `ToolLaunchArgs`), launch into a live PingTools network telemetry dashboard matching the user's reference screenshot (`1000298260.jpg`), and verify **every single feature** (all 10 tools, live dashboard, settings, native bridge, in-app updater) with automated tests and a clean Android APK build.

**Architecture:** Introduce deep, testable modules with small interfaces behind clear seams: `ConcurrentPool` eliminates batch straggler stalls in `SubnetScanner` and `PortScanner`; `SubnetScanner` uses hybrid ICMP + TCP-RST/connect discovery + rDNS + ARP/`ip neigh` behind `SubnetProbeAdapter`; `NetworkMonitor` encapsulates live topology RTTs, 8 service watchers, rolling Wi-Fi/cellular signal % series, 256-cell subnet activity matrix, and `TrafficStats` Rx/Tx throughput deltas behind `NetworkTelemetryAdapter`; Android `ConnectionInfoHelper.kt` fixes VPN LAN shadowing and exposes `networkTelemetry`.

**Tech Stack:** Flutter 3.50+ (pure Cupertino, `cupertino_ui`, zero new pub dependencies), Kotlin (Android host `MethodChannel`), `flutter_test` with real loopback `HttpServer` / `ServerSocket` / `RawDatagramSocket` and adapter fakes.

## Global Constraints

- Pure Cupertino Flutter UI (`uses-material-design: false`, no `package:flutter/material.dart` imports).
- Zero new packages in `mobile/pubspec.yaml`.
- Full bilingual support (`context.tr(en, zh)`) and Light + Dark theme support across every new and updated screen.
- Preserve package id `com.pinchiu.pingtools` and backward-compatible `MethodChannel('com.pinchiu.pingtools/native')`.
- Every feature must have automated unit/integration/widget tests passing via `flutter analyze && flutter test`.

## Review Focus

1. **Android ICMP blocked / Windows & iOS hosts dropping ping**: `SubnetScanner` must still discover live hosts via TCP connect OR immediate `ECONNREFUSED` (TCP RST) fallback, and must never stall on fixed batch barriers.
2. **Active VPN shadowing Wi-Fi LAN IP/gateway**: `ConnectionInfoHelper.kt` must prefer underlying Wi-Fi/Ethernet `LinkProperties` for LAN IPv4/prefix/gateway, and `SubnetScreen` tapping Detect icon must force-update `cidrController` even when text is already present.
3. **TrafficStats counter reset / negative delta / missing permissions**: `NetworkMonitor` must clamp negative deltas to `0`, degrade gracefully when cellular/Wi-Fi permissions are absent, and cancel all timers cleanly on `dispose()`.
4. **IP range vs CIDR gateway & host boundary handling**: `parseSubnetRange` must handle CIDR (`/8`–`/32`), full ranges (`a-b`), shorthand ranges (`192.168.1.1-50`), single IPs, and reject `>4096` hosts cleanly.
5. **Cross-tool navigation & full-feature regression coverage**: Every single one of the 10 tools + Live Dashboard + Drawer + Settings + Updater must be exercised by automated tests that fail if broken.

---

## Feature-by-Feature Test Matrix (All 13 Features)

| # | Feature | Engine / Core Test File | UI / Widget Test File | Key Scenarios Verified |
|---|---|---|---|---|
| 1 | **Live Dashboard Home** | `test/net/network_monitor_test.dart` | `test/ui/home_dashboard_test.dart` | 3-node topology + RTTs, 8 watchers (`CF..CG`), dual signal chart, 256-cell subnet matrix, Rx/Tx traffic graph, hamburger drawer, light/dark, EN/ZH |
| 2 | **Subnet Scanner** | `test/net/subnet_scanner_test.dart` | `test/ui/subnet_screen_test.dart` | CIDR, ranges, short ranges, ICMP+TCP-RST fallback, local+gateway tagging, rDNS, ARP/`ip neigh`, port probe phase, cancellation, Detect force-apply, host filter/sort, cross-tool action sheet |
| 3 | **Ping** | `test/net/ping_parser_test.dart`, `test/net/all_engines_test.dart` | `test/ui/all_screens_smoke_test.dart` | ICMP reply parser, TTL-exceeded rejection, summary stats, loopback TCP fallback, initialHost prefill, validation |
| 4 | **Geo Ping** | `test/net/all_engines_test.dart` | `test/ui/all_screens_smoke_test.dart` | Loopback `HttpServer` ipwho.is + ipapi.co fallback, private IP rejection, screen render & input validation |
| 5 | **Traceroute** | `test/net/all_engines_test.dart` | `test/ui/all_screens_smoke_test.dart` | `TracerouteParser` TTL-exceeded, reached target, empty host error, screen render & controls |
| 6 | **Port Scanner** | `test/net/port_scanner_test.dart` | `test/ui/all_screens_smoke_test.dart` | Loopback `ServerSocket` open + closed + banner grabbing + `sanitizeBanner` + `ConcurrentPool` cancellation + initialHost |
| 7 | **DNS Lookup** | `test/net/dns_wire_test.dart`, `test/net/all_engines_test.dart` | `test/ui/all_screens_smoke_test.dart` | Wire encode/decode + real loopback UDP `RawDatagramSocket` A/MX/TXT/PTR/NXDOMAIN/timeout + screen record/resolver switch |
| 8 | **WHOIS** | `test/net/all_engines_test.dart` | `test/ui/all_screens_smoke_test.dart` | Loopback TCP port-43 IANA referral -> registry parsing + loop guard + screen render |
| 9 | **Wake-on-LAN** | `test/net/wol_test.dart`, `test/net/all_engines_test.dart` | `test/ui/all_screens_smoke_test.dart` | Magic packet + SecureOn + real loopback UDP packet reception + saved devices + initialMac prefill |
| 10 | **Connection Info** | `test/native_bridge_test.dart` | `test/ui/all_screens_smoke_test.dart` | MethodChannel `connectionInfo` & `networkTelemetry`, VPN/Wi-Fi/Cellular fields, screen render |
| 11 | **HTTP Inspector** | `test/net/all_engines_test.dart` | `test/ui/all_screens_smoke_test.dart` | Loopback `HttpServer` HEAD 200, HEAD 405 -> GET fallback, 302 redirect, security headers, invalid URL, screen render |
| 12 | **Settings & Updater** | `test/app_settings_test.dart`, `test/net/all_engines_test.dart` | `test/ui/all_screens_smoke_test.dart` | Theme/locale/input/recent persistence, loopback GitHub release JSON, APK download + SHA-256 verification & mismatch rejection |
| 13 | **Native Bridge & Format** | `test/native_bridge_test.dart`, `test/format_test.dart` | `test/widget_test.dart` | All MethodChannel methods, IPv4/CIDR/range/MAC/speed formatters, FrostedPage leading slot |

---

## Wave Execution Plan (Zero File Overlap Per Wave)

- **Wave 1 (Foundations & Native Bridge):**
  - `T1`: Domain models (`mobile/lib/core/models.dart`)
  - `T2`: Android Kotlin VPN-safe LAN & live telemetry + Dart `NativeBridge` (`ConnectionInfoHelper.kt`, `MainActivity.kt`, `native_bridge.dart`, `native_bridge_test.dart`)
  - `T3`: Deep `ConcurrentPool` + enhanced subnet range & speed formatters (`concurrent_pool.dart`, `format.dart`, `format_test.dart`)
- **Wave 2 (Deep Engines & Navigation Seam):**
  - `T4`: Deep `SubnetScanner` (`SubnetProbeAdapter`, ICMP+TCP-RST, rDNS, ARP/`ip neigh`, local+gateway) + `PortScanner` pool upgrade + full tests (`subnet_scanner.dart`, `port_scanner.dart`, `subnet_scanner_test.dart`, `port_scanner_test.dart`)
  - `T5`: Deep `NetworkMonitor` live telemetry engine + full tests (`network_monitor.dart`, `network_monitor_test.dart`)
  - `T6`: `FrostedPage` leading slot + `ToolLaunchArgs` navigation seam + optional initial targets on `PingScreen`, `PortScannerScreen`, `WolScreen`
- **Wave 3 (Live Dashboard UI, Enhanced Subnet UI & Full-Feature Test Suite):**
  - `T7`: Live PingTools Dashboard `HomeScreen` + `dashboard_charts.dart` (matching `1000298260.jpg` + Tools Drawer)
  - `T8`: Enhanced `SubnetScreen` (Detect force-apply fix, filter/sort, host action sheet, local/gateway/method badges, probe adapter seam)
  - `T9`: Loopback endpoint seams & comprehensive tests for `GeoEngine`, `WhoisEngine`, `DnsEngine`, `UpdateService`, `PingEngine`, `TracerouteEngine`, `WolEngine`, `HttpEngine`
  - `T10`: Full widget test suite for Home Live Dashboard, SubnetScreen, and all remaining 10 tool/settings screens
