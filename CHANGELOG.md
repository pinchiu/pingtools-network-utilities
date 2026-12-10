# Changelog

All notable changes to PingTools are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this project
adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

_Targeting the 2.1.0 release._

### Added

- **Live PingTools dashboard.** The home screen is now a live network telemetry
  view: a three-node topology (device → router → internet) with measured RTTs,
  eight always-on service watchers (Cloudflare, Google, GitHub, Docker Hub,
  npm, Microsoft, AWS and ChatGPT), a dual Wi-Fi/cellular signal chart with a
  40-sample history, a 256-cell subnet activity matrix, and a live Rx/Tx traffic
  graph. A frosted hamburger drawer holds all ten tools and Settings.
- **Subnet Scanner overhaul.** Hybrid ICMP + TCP discovery now falls back to a
  TCP connect or an immediate RST (a refused connection still proves the host is
  alive), adds reverse DNS and ARP / `ip neigh` enrichment, tags the gateway and
  local host, supports a second-phase port probe, and narrows prefixes below
  `/20` (for example a campus `/16`) to a scannable `/24`. Probes stream through
  `ConcurrentPool` in completion order, so fast hosts appear immediately, and
  cancellation kills in-flight processes and sockets.
- **VPN-safe native bridge.** `ConnectionInfoHelper` resolves the underlying
  Wi-Fi/Ethernet link while a VPN is active, skips VPN interfaces when
  enumerating addresses, and keeps DNS on the routing network. A new
  `networkTelemetry` MethodChannel method supplies live Wi-Fi/cellular signal
  and `TrafficStats` counters to the dashboard.
- **Cross-tool hand-off.** `ToolLaunchArgs` describes a shared host / MAC /
  name / URL / CIDR payload, so a subnet host can open Ping, Port Scanner, HTTP
  Inspector or Wake-on-LAN pre-filled, and a dashboard watcher can open Ping
  pre-filled.

### Changed

- **Architecture deepening.** `ConcurrentPool`, `SubnetScanner` behind
  `SubnetProbeAdapter`, and `NetworkMonitor` behind `NetworkTelemetryAdapter`
  keep scheduling, cancellation, platform access and rolling telemetry behind
  small public surfaces. Production adapters talk to Android and sockets;
  in-memory fakes drive the tests.
- `PortScanner` now pulls ports from `ConcurrentPool`, so a slow banner read no
  longer holds back results from faster ports.

### Fixed

- **VPN no longer shadows the LAN.** While a VPN is active, Connection Info and
  Subnet Scanner use the physical Wi-Fi/Ethernet address, prefix and gateway
  instead of the tunnel's `10.x` interface.
- **Subnet detection is immediately scannable.** Oversized prefixes are narrowed
  to `/24` around the local address, invalid or point-to-point prefixes default
  to `/24`, and gateways outside the scanned range are ignored.
- **Hosts that block ICMP are still discovered** through TCP connect/RST, ARP
  and neighbour-table enrichment.

### Security

- DNS replies are accepted only when the datagram's source address matches the
  selected resolver, rejecting off-path spoofed responses before their
  transaction ID is considered.
- The updater hashes the downloaded APK as a stream (`sha256.bind`) instead of
  loading it into memory, and removes stale or partial APK artifacts before and
  after a failed download or checksum check.

### Tests

- **249 offline/loopback tests across 14 files** cover every tool, the live
  dashboard, Settings, the native bridge and the updater: adapter fakes,
  recording timers, mock MethodChannels, real loopback UDP/TCP/HTTP fixtures,
  and widget tests in English/繁體中文 and light/dark themes.

## [2.0.1] — 2026-11-26

### Fixed

- **Your last input is remembered per tool.** Ping, Geo Ping, Traceroute, Port
  Scanner (host and port list), DNS (query, record type and resolver), WHOIS,
  Subnet Scanner (CIDR and port-probe toggle), HTTP Inspector (URL and redirect
  setting) and the Wake-on-LAN form now restore what you typed after navigating
  away or restarting the app.
- Pending input writes are flushed when the app moves to the background, and
  saved immediately when a run starts or a screen is closed.

## [2.0.0] — 2026-11-26

### Changed

- **Rewritten in Flutter with a pure Cupertino architecture** (`mobile/`).
  The v1 Jetpack Compose implementation remains in the repository root.
- Same package id (`com.pinchiu.pingtools`) and signing key, so 2.0.0 installs
  as an in-place upgrade over 1.0.0.
- New responsive layout capped at 860 dp, adaptive 2/3/4-column tool grid.

### Added

- **iOS physics** — `SpringSimulation` (mass 1, stiffness 520, damping 30)
  drives press/release scaling on buttons and tool cards; native
  `CupertinoPageRoute` transitions throughout.
- **Frosted-glass navigation** — real `BackdropFilter` blur with a translucent
  bar, hairline border and content scrolling underneath.
- **English / 繁體中文 switch** — instant, persisted, applied to tool screens
  and Cupertino system controls.
- **In-app updates** — checks GitHub Releases, compares versions, downloads the
  APK with progress, verifies the attached SHA-256, launches the Android
  installer through a FileProvider, and guides the user through the
  “install unknown apps” permission when needed.
- Light / dark / system appearance with a custom network palette.
- Native bridge for connection details, Wi-Fi permissions, Maps/GitHub links,
  app version and APK installation.
- Unit tests for formatting, subnet math, version comparison, DNS wire parsing
  and Wake-on-LAN packets; Flutter CI workflow.

### Kept

- Ping, Geo Ping, Traceroute, Port Scanner, DNS Lookup, WHOIS, Subnet Scanner,
  Wake-on-LAN, Connection Info and HTTP Inspector, with recent-input history and
  saved Wake-on-LAN devices stored on-device.

## [1.0.0] — 2026-11-26

### Added

- Native Android (Kotlin + Jetpack Compose) release of the toolkit with ten
  network tools, Material 3 light/dark themes, streaming results, local history,
  saved Wake-on-LAN devices and CI.
