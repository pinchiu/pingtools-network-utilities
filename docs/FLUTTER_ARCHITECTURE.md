# Flutter (Cupertino) architecture

The v2 app in [`mobile/`](../mobile) is a pure Cupertino Flutter application. It is a full rewrite of the v1 Jetpack Compose app, with the same package id (`com.pinchiu.pingtools`) and signing key so it upgrades in place.

The 2.1 generation is built from **deep modules**: every subsystem exposes a small public surface and keeps scheduling, cancellation, platform access and error recovery inside. Each platform-facing module sits behind an adapter seam, so production wires the real implementation and tests substitute an in-memory fake. That is why the whole suite runs offline.

## Layers

```
mobile/lib/
├── main.dart                  bootstrap (settings + runApp)
├── app.dart                   CupertinoApp, locale, light/dark theme
├── core/
│   ├── models.dart            immutable domain models and sealed events
│   ├── app_settings.dart      SharedPreferences: locale, theme, history, WoL
│   ├── native_bridge.dart     typed MethodChannel wrapper
│   ├── net/
│   │   ├── concurrent_pool.dart    bounded completion-order worker pool
│   │   ├── subnet_scanner.dart     SubnetScanner + SubnetProbeAdapter
│   │   ├── network_monitor.dart    dashboard engine + telemetry adapter
│   │   └── *engine.dart            ping, trace, DNS, WHOIS, HTTP, geo, WoL, update
│   └── util/format.dart       parsers and formatters
└── ui/
    ├── theme.dart             palette + CupertinoThemeData
    ├── localization.dart      context.tr(en, zh) and palette extension
    ├── widgets.dart           frosted page, springy tap, cards, fields, stats
    ├── widgets/dashboard_charts.dart  signal, subnet matrix, traffic painters
    ├── tool_registry.dart     tool metadata + ToolLaunchArgs hand-off payload
    └── screens/               one screen + ChangeNotifier view model per tool
```

The Android host is Kotlin:

```
mobile/android/app/src/main/kotlin/com/pinchiu/pingtools/
├── MainActivity.kt            MethodChannel handler + intents
└── ConnectionInfoHelper.kt    VPN-safe LAN details + live telemetry
```

Following Flutter's recommended MVVM split, screens own a small `ChangeNotifier` view model for streaming state and commands; networking lives in stateless services under `core/net`; the views stay declarative. Screens never block the UI isolate: sockets, processes and file I/O are asynchronous.

## Deep module seams

| Module | Public surface | Details kept inside |
| --- | --- | --- |
| `ConcurrentPool` | `run<T, R>(items, concurrency, worker, isCanceled, onResult)` | Worker scheduling, completion-order delivery, cooperative cancellation, first-error drain |
| `SubnetScanner` / `SubnetProbeAdapter` | `detectLocalSubnet()`, `scan(config)`, plus `connectionInfo`, `probeHost`, `reverseDns`, `neighbors`, `probePorts`, `cancelActive` | Hybrid ICMP/TCP probing, per-probe timeouts, ICMP degradation, ARP/rDNS enrichment, scan phases |
| `NetworkMonitor` / `NetworkTelemetryAdapter` | `start()`, `stop()`, `refresh()`, `dispose()`, `snapshot` | Timers, refresh coalescing, session guards, rolling histories, subnet decay |
| `NativeBridge` / `ConnectionInfoHelper` | `connectionInfo()`, `networkTelemetry()`, `appVersion()`, `openUrl()`, `installApk()` | Android VPN/LAN selection, permission guards, traffic counters |
| `UpdateService` | `check()`, `download(info, onProgress)` | GitHub parsing, streamed download, SHA-256 verification, APK cleanup |
| `ToolLaunchArgs` | `host`, `mac`, `name`, `url`, `cidr` | Which fields each destination screen understands |

### ConcurrentPool

`ConcurrentPool.run` is a bounded pull-based worker pool. Each worker takes the next item the moment it finishes; there is no fixed batch barrier, so a fast probe is reported while a slow sibling is still running. `onResult` fires immediately in completion order and carries a running success count. `isCanceled` is polled before every pull; cancellation lets in-flight work settle and returns normally. The first worker or callback error stops new pulls, drains what is in flight, then rethrows with the original stack trace.

The pool is shared by subnet host probes, the TCP fallback, the subnet port phase, reverse DNS and the standalone `PortScanner`. It is what makes loopback scans and live dashboard refreshes feel incremental instead of bursty.

### SubnetScanner / SubnetProbeAdapter

`PlatformSubnetProbeAdapter` is the production adapter; tests use a small fake that records calls and can block, throw or return deterministic outcomes.

- **ICMP** — tries `/system/bin/ping`, then `ping`, with one echo request, a clamped wait and an 800 ms grace window. RTT comes from the `time=… ms` line (with `time<1ms` mapped to 1.0 ms). Active processes are tracked and killed on cancellation. `Permission denied` / `Operation not permitted` on stderr marks ICMP blocked; a missing binary marks `launchFailed`.
- **TCP fallback** — probes `80, 443, 445, 22, 135, 53, 8080, 62078` with four connects in flight. A successful connect **or** `ECONNREFUSED` (a TCP RST, errno 111/61/10061) proves the host is alive. This is the path that finds hosts that drop ICMP.
- **Degradation** — the first ICMP permission error, or three launch failures, disables ICMP for the rest of the scan and lets TCP finish the job. ARP/neighbour discoveries can still rescue a scan whose probes all failed.
- **Enrichment** — `/proc/net/arp` and `ip neigh show` supply MACs (bad states and zero MACs skipped); reverse DNS runs 16-way with a 500 ms per-host budget. Both are best-effort and never fail the scan.
- **Discovery** — `detectLocalSubnet` reads the native connection snapshot, rejects missing/loopback addresses, normalises invalid prefixes to `/24`, and narrows any prefix below `/20` (for example a campus `/16`) to a `/24` around the local address so it is immediately scannable. The gateway is accepted only when it is inside the range and is not the local address.
- **Scan phases** — the local address is short-circuited as reachable (`method: 'local'`, 0.1 ms), the gateway is tagged, progress streams as hosts are found, and an optional port phase emits `phase: 'ports'` with per-host counts before `SubnetScanFinished`. Cancelling increments an adapter generation and aborts tracked processes/sockets, leaving the adapter reusable for the next scan.

### NetworkMonitor / NetworkTelemetryAdapter

`NetworkMonitor` is a `ChangeNotifier` that owns four rolling views and publishes one immutable `DashboardSnapshot` per change:

- **Topology** — device → gateway RTT (TCP port 80) and gateway → internet RTT (`1.1.1.1:443`), measured each refresh.
- **Eight service watchers** — Cloudflare, Google, GitHub, Docker Hub, npm, Microsoft, AWS and ChatGPT on port 443. `online` at ≤150 ms, `slow` above 150 ms, `offline` for null/non-finite RTTs.
- **Signal history** — 40 `SignalSample`s of Wi-Fi and cellular percentages from `networkTelemetry`, falling back to `connectionInfo` fields when a sample omits them.
- **Traffic history** — 40 `TrafficSample`s derived from cumulative `TrafficStats` Rx/Tx counters. The first valid sample is a zero-rate baseline; negative or unsupported counters are ignored/degraded, and non-positive elapsed time falls back to one second.
- **Subnet activity** — 256 cells indexed by last octet. Each sweep decays every cell by `0.55`, then sets discovered octets plus the local and gateway addresses to `1.0`. Sweeps run at most every 30 s with 48-way TCP probes on 443/80 and a 150 ms budget.
- **Scheduling** — a 4 s refresh timer, public-IP lookup at most every 10 minutes, concurrent `refresh()` calls coalesced into the in-flight pass, and a session counter that discards results arriving after `stop()`/`dispose()`. `start()` is idempotent; the home screen stops the loop when the app is backgrounded. Timer creation is injectable so tests can prove nothing remains pending.

`PlatformNetworkTelemetryAdapter` maps the seam onto the native bridge, `GeoEngine`, TCP-connect latency (with ICMP fallback) and a cheap `/24` sweep that treats a refused connection as proof of life.

## Live dashboard

The home screen is a live PingTools dashboard driven by `NetworkMonitor`:

- **Three-node topology card** — phone → router → internet, with device name, LAN IP, Wi-Fi SSID, gateway, public ISP/IP and both connector RTTs. Tapping it opens Connection Info.
- **Service watcher strip** — the eight codes above with state dots and RTTs; tapping a watcher opens Ping pre-filled with its host.
- **Signal chart** — a smoothed dual Wi-Fi/cellular area chart with dashed guides, a 40-sample rolling window and a monospace legend such as `Home Wi-Fi 5G 72%`.
- **Subnet activity matrix** — a 32×8 grid of 256 rounded cells that fades from the card tone to teal across sweeps; tapping the card opens Subnet Scanner.
- **Traffic graph** — smoothed download/upload areas scaled to the visible window, with a live `D 75 KB/s` / `U 9.8 KB/s` overlay.
- **Hamburger tools drawer** — a left-slide frosted `showGeneralDialog` with all ten tools, Settings and the version footer. The tool grid remains available in the page itself, adaptively 2/3/4 columns within the 860 dp content cap.
- **Update banner** — appears only when a newer GitHub release exists and routes to Settings.

All panels support light/dark and English/繁體中文. The screen observes app lifecycle, stopping the monitor on pause and restarting it on resume.

## Streaming engines

Long-running tools are cold Dart streams:

```dart
PingEngine.ping(PingConfig)          -> Stream<PingEvent>
TracerouteEngine.trace(TraceConfig)  -> Stream<TraceEvent>
PortScanner.scan(PortScanConfig)     -> Stream<PortScanEvent>
SubnetScanner.scan(SubnetConfig)     -> Stream<SubnetScanEvent>
```

One-shot engines return futures (`DnsEngine`, `WhoisEngine`, `HttpEngine`, `GeoEngine`, `WolEngine`, `UpdateService`). All failures become typed error events/results, so the UI never receives an unhandled network exception. Cancel a stream subscription to stop a scan; engines close sockets, kill ping processes and stop loops. `PortScanner` now pulls ports from `ConcurrentPool` and emits each result as it lands.

## Native bridge

A single `MethodChannel` (`com.pinchiu.pingtools/native`) connects Dart to Kotlin:

| Method | Purpose |
| --- | --- |
| `connectionInfo` | local IPv4/IPv6, prefix, gateway, DNS, Wi-Fi details, carrier, VPN |
| `networkTelemetry` | timestamped device/Wi-Fi/cellular signal sample plus `TrafficStats` Rx/Tx counters |
| `appVersion` | installed `versionName` for the updater |
| `requestWifiPermissions` | runtime fine-location + nearby-Wi-Fi request |
| `openUrl` | Maps / GitHub links |
| `canInstallPackages` / `installApk` | APK install via FileProvider |

Calls are bounded in Dart (5 s normally, 10 s for the installer, one minute for a permission dialog) and degrade to typed defaults when the host is missing or raises.

`ConnectionInfoHelper` is **VPN-safe**. When the active network is a VPN, it scans `ConnectivityManager.allNetworks` for the underlying Wi-Fi/Ethernet link and reads LAN IPv4, prefix and gateway from that network, so the tunnel's `10.x` address never shadows the real LAN. If only a VPN exists, it skips tunnel addresses and falls back to enumerating physical interfaces, excluding VPN interface names. DNS intentionally follows the active routing network (possibly the VPN) so name resolution matches how traffic actually flows. Every framework call is guarded; denied permissions yield nulls instead of crashes. Wi-Fi details merge `NetworkCapabilities.transportInfo` with a `WifiManager` fallback, cellular signal maps the platform 0–4 level to a percentage, and `networkTelemetry` returns `-1` counters when `TrafficStats` is unavailable.

## Cross-tool hand-off

`ToolLaunchArgs` in `ui/tool_registry.dart` is the shared optional payload for launching one tool from another: `host`, `mac`, `name`, `url` and `cidr`. Each destination screen consumes only the fields it understands through its existing constructor (`PingScreen.initialHost`, `PortScannerScreen.initialHost`, `HttpScreen.initialUrl`, `WolScreen.initialMac`/`initialName`), keeping the hand-off backward-compatible with plain constructors.

Live examples: the Subnet Scanner host action sheet opens Ping, Port Scan, HTTP Inspect or Wake-on-LAN with that host/MAC/name filled in, and tapping a dashboard watcher opens Ping with the watcher host.

## Security fixes

- **DNS source-address pinning.** `DnsEngine._exchange` accepts a datagram only when its source address equals the resolver the query was sent to. Off-path replies from any other address are dropped before the transaction ID is even considered; short packets, mismatched IDs and compression loops are rejected too.
- **Streamed update verification.** `UpdateService.download` writes the APK to disk, hashes it with `sha256.bind(file.openRead()).first` (constant memory even for a large APK) and compares the 64-hex digest prefix before installation. A mismatch deletes the file.
- **Stale APK cleanup.** Before a download the updater removes older `.apk` artifacts from its private `updates/` directory (best effort, never blocking the update); interrupted downloads and failed checksum checks delete the partial file, so no unverified APK can be installed later.

## In-app update flow

1. `UpdateService.check()` calls the GitHub `releases/latest` API with a `PingTools/2.0` user agent, picks the `.apk` asset and compares semantic versions.
2. The APK is streamed to `<app support dir>/updates/PingTools-<version>.apk` with progress callbacks; older artifacts are cleaned first.
3. When the release includes a `.sha256` asset, the downloaded file is verified with a streaming SHA-256 before installation.
4. `NativeBridge.installApk` uses a `FileProvider` URI and `Intent.ACTION_VIEW` (`application/vnd.android.package-archive`). On Android 8+ the app first opens the “install unknown apps” settings if the user has not allowed it, then the user retries.

The update is user-initiated and never silent. No server or account is involved.

## Cupertino details

- **Frosted navigation** — `FrostedPage` stacks a `BackdropFilter` (`ImageFilter.blur(sigmaX: 26)`) with a translucent palette colour over the scrolling content, plus a 0.5 pt hairline. The bar extends behind the status bar using `MediaQuery.paddingOf(context).top`, and supports a leading slot for the tools hamburger.
- **Spring physics** — `SpringyTap` drives an unbounded `AnimationController` with `SpringSimulation(mass: 1, stiffness: 520, damping: 30)` for press-down and release; buttons and tool cards use it. Page transitions are native `CupertinoPageRoute` transitions.
- **Responsive layout** — content is capped at 860 dp and centered; the home tool grid switches between 2/3/4 columns with `LayoutBuilder`.
- **Bilingual UI** — every visible string goes through `context.tr('English', '繁體中文')`. The locale lives in `AppSettings` and is applied through `CupertinoApp.locale`, with Flutter's `GlobalCupertinoLocalizations`/`GlobalWidgetsLocalizations` delegates so system controls, pickers and text-selection menus follow the chosen language.
- **Metal-like dark palette** — custom cyan accent, near-black navy background, monospaced data values and restrained borders, with a matching light theme.
- **Custom painters** — the signal, subnet matrix and traffic charts are `CustomPaint` widgets inside `RepaintBoundary`, so dashboard repaints do not ripple through the whole tree.

## Testing

The suite contains **249 tests across 14 files** and requires no external network. Everything is unit-level, in-memory or loopback:

- **Formatters and models** — host/IPv4/CIDR/range/MAC/speed/duration parsing, version comparison, immutable models, and all five `ConcurrentPool` behaviours.
- **Subnet** — 45 scanner cases using deterministic `SubnetProbeAdapter` fakes: `/16 → /24` narrowing, gateway validation, hybrid ICMP/TCP discovery, RST-as-alive, ICMP permission/launch degradation, ARP rescue, streaming progress, port phase, cancellation and `ip neigh`/`/proc/net/arp` parsing.
- **Dashboard** — 23 `NetworkMonitor` cases with a fake adapter and recording timer: watcher order/states, signal and traffic histories (including negative deltas and counter resets), 256-cell decay, coalesced refresh, throttling, stop/dispose cleanup.
- **Native bridge** — 38 cases installing mock `MethodChannel` handlers for every method, including `networkTelemetry`, malformed maps, `PlatformException` and missing-handler fallbacks.
- **Engines over loopback** — UDP DNS server, TCP WHOIS referral, HTTP `HttpServer` (HEAD, GET fallback, redirect), `ServerSocket` port scans, WoL UDP reception, plus the GitHub release JSON and APK SHA-256 fixture.
- **Widgets** — dashboard topology/watchers/drawer and no-overflow checks in both locales and brightnesses; all ten tool screens plus Settings render and validate; Subnet Screen detect/filter/sort/action-sheet/stop flows.

## Build and test

```bash
cd mobile
flutter pub get
flutter analyze
dart format --output=none --set-exit-if-changed .
flutter test
flutter build apk --debug
flutter build apk --release      # signed with android/key.properties
```

`key.properties` is git-ignored. The release keystore is the same one used by v1 so Android accepts the v2 APK as an in-place upgrade.
