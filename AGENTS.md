# AGENTS.md

PingTools is a network-utilities app. The active codebase is the Flutter/Cupertino
app in `mobile/`; the repository root also keeps the legacy v1 Android/Compose
app. Package id: `com.pinchiu.pingtools`.

## Start here

- `mobile/` — Flutter app (`lib/` app code, `test/` suite, `android/` Kotlin host).
- `docs/FLUTTER_ARCHITECTURE.md` — v2 layers, deep-module seams, dashboard,
  native bridge, security and test map.
- `docs/ARCHITECTURE.md` — legacy v1 Android/Compose architecture.
- `mobile/README.md` — run/release notes.
- `CHANGELOG.md` — release history.

## Key deep module seams

| Area | File | Seam |
| --- | --- | --- |
| Concurrency | `mobile/lib/core/net/concurrent_pool.dart` | `ConcurrentPool.run` — completion-order workers, cooperative cancel |
| Subnet discovery | `mobile/lib/core/net/subnet_scanner.dart` | `SubnetScanner` + `SubnetProbeAdapter` (production: `PlatformSubnetProbeAdapter`) |
| Live dashboard | `mobile/lib/core/net/network_monitor.dart` | `NetworkMonitor` + `NetworkTelemetryAdapter` |
| Native bridge | `mobile/lib/core/native_bridge.dart` | `MethodChannel('com.pinchiu.pingtools/native')` |
| Android host | `mobile/android/app/src/main/kotlin/com/pinchiu/pingtools/ConnectionInfoHelper.kt` | VPN-safe LAN details + `networkTelemetry` |
| Update flow | `mobile/lib/core/net/update_service.dart` | GitHub release check, streamed APK + SHA-256 |
| Cross-tool hand-off | `mobile/lib/ui/tool_registry.dart` | `ToolLaunchArgs` (`host`, `mac`, `name`, `url`, `cidr`) |
| Dashboard charts | `mobile/lib/ui/widgets/dashboard_charts.dart` | signal, 256-cell subnet matrix, traffic painters |

Keep new capabilities behind a small public surface and an adapter seam, and
test them with an in-memory fake or a loopback socket. `flutter test` must never
require a real network.

## Verify

Flutter may not be on `PATH`; use `export PATH="$HOME/flutter/bin:$PATH"` if
needed. From `mobile/`:

```bash
flutter pub get
flutter analyze
dart format --output=none --set-exit-if-changed .
flutter test
flutter build apk --debug
```

Expected: analyzer clean, no formatting changes, 249 tests pass, debug APK
builds. For a signed release use `flutter build apk --release` with
`android/key.properties` (git-ignored); `scripts/flutter-release.sh` copies the
APK and SHA-256 to `dist/`.

## Conventions

- Pure Cupertino: no Material imports and `uses-material-design: false`.
- Bilingual UI via `context.tr('English', '繁體中文')`; support light + dark.
- Long-running engines are cold streams; cancel subscriptions to stop work.
- Keep `com.pinchiu.pingtools` and the existing signing key for in-place updates.
