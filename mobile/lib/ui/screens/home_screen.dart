import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:cupertino_ui/cupertino_ui.dart';

import '../../core/models.dart';
import '../../core/native_bridge.dart';
import '../../core/net/network_monitor.dart';
import '../../core/net/update_service.dart';
import '../localization.dart';
import '../theme.dart';
import '../tool_registry.dart';
import '../widgets.dart';
import '../widgets/dashboard_charts.dart';
import 'connection_screen.dart';
import 'dns_screen.dart';
import 'geo_ping_screen.dart';
import 'http_screen.dart';
import 'ping_screen.dart';
import 'port_scanner_screen.dart';
import 'settings_screen.dart';
import 'subnet_screen.dart';
import 'traceroute_screen.dart';
import 'whois_screen.dart';
import 'wol_screen.dart';

/// Classic PingTools overview: live topology, service watchers, signal,
/// subnet and traffic panels, plus the complete tool drawer.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.monitor, this.checkUpdatesOnStart = true});

  /// Optional caller-owned telemetry engine.
  ///
  /// When provided (for example by tests) the dashboard renders its snapshot
  /// directly and never starts or disposes it. When null the screen owns a
  /// production [NetworkMonitor] and manages its lifecycle.
  final NetworkMonitor? monitor;

  /// Whether to perform the silent GitHub release check on start.
  final bool checkUpdatesOnStart;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  NetworkMonitor? _ownedMonitor;
  late final NetworkMonitor _monitor;

  UpdateInfo? _update;
  String _version = '';
  bool _drawerOpen = false;

  @override
  void initState() {
    super.initState();
    final injected = widget.monitor;
    _monitor = injected ?? NetworkMonitor();
    if (injected == null) {
      _ownedMonitor = _monitor;
      WidgetsBinding.instance.addObserver(this);
      _monitor.start();
    }
    unawaited(_loadVersionIfEnabled());
    if (widget.checkUpdatesOnStart) {
      unawaited(_checkUpdate());
    }
  }

  /// Native version lookup piggybacks on the update-check toggle: turning the
  /// silent update check off keeps the whole dashboard start-up offline and
  /// deterministic (which widget tests rely on).
  Future<void> _loadVersionIfEnabled() async {
    if (!widget.checkUpdatesOnStart) return;
    final value = await NativeBridge.appVersion();
    if (!mounted || value == _version) return;
    setState(() => _version = value);
  }

  @override
  void dispose() {
    final owned = _ownedMonitor;
    if (owned != null) {
      WidgetsBinding.instance.removeObserver(this);
      owned.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final owned = _ownedMonitor;
    if (owned == null) return;
    switch (state) {
      case AppLifecycleState.resumed:
        owned.start();
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        owned.stop();
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        break;
    }
  }

  /// Silent background check; failures simply leave the banner hidden.
  Future<void> _checkUpdate() async {
    try {
      final result = await UpdateService.check();
      if (!mounted) return;
      setState(() => _update = result);
    } catch (_) {
      // Updates are optional; never disturb the dashboard.
    }
  }

  void _refresh() {
    if (_monitor.snapshot.loading) return;
    unawaited(_monitor.refresh());
  }

  void _openSettings() {
    Navigator.of(context)
        .push(CupertinoPageRoute<void>(builder: (_) => const SettingsScreen()));
  }

  void _openConnection() {
    Navigator.of(
      context,
    ).push(CupertinoPageRoute<void>(builder: (_) => const ConnectionScreen()));
  }

  void _openSubnet() {
    Navigator.of(context)
        .push(CupertinoPageRoute<void>(builder: (_) => const SubnetScreen()));
  }

  void _openWatcher(ServiceWatcher watcher) {
    Navigator.of(context).push(
      CupertinoPageRoute<void>(
        builder: (_) => PingScreen(initialHost: watcher.host),
      ),
    );
  }

  Widget _screenForTool(ToolInfo tool) {
    switch (tool.id) {
      case 'ping':
        return const PingScreen();
      case 'geo':
        return const GeoPingScreen();
      case 'trace':
        return const TracerouteScreen();
      case 'ports':
        return const PortScannerScreen();
      case 'dns':
        return const DnsScreen();
      case 'whois':
        return const WhoisScreen();
      case 'subnet':
        return const SubnetScreen();
      case 'wol':
        return const WolScreen();
      case 'connection':
        return const ConnectionScreen();
      case 'http':
        return const HttpScreen();
      default:
        return const HomeScreen();
    }
  }

  void _pushTool(ToolInfo tool) {
    Navigator.of(context)
        .push(CupertinoPageRoute<void>(builder: (_) => _screenForTool(tool)));
  }

  Future<void> _openToolsDrawer() async {
    if (_drawerOpen) return;
    // The grid is entirely behind the opaque drawer; suspending it keeps the
    // modal surface crisp and avoids duplicate tool labels in the tree.
    setState(() => _drawerOpen = true);
    String? selection;
    try {
      selection = await showGeneralDialog<String>(
        context: context,
        barrierDismissible: true,
        barrierLabel: context.tr('Close tools menu', '關閉工具選單'),
        barrierColor: const Color(0x66000000),
        transitionDuration: const Duration(milliseconds: 300),
        pageBuilder: (dialogContext, animation, secondaryAnimation) {
          return Align(
            alignment: Alignment.centerLeft,
            child: _ToolsDrawer(
              version: _version,
              onSelect: (id) => Navigator.of(dialogContext).pop(id),
            ),
          );
        },
        transitionBuilder:
            (dialogContext, animation, secondaryAnimation, child) {
              final curved = CurvedAnimation(
                parent: animation,
                curve: Curves.easeOutCubic,
                reverseCurve: Curves.easeInCubic,
              );
              return FadeTransition(
                opacity: Tween<double>(begin: 0.4, end: 1).animate(curved),
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(-1.06, 0),
                    end: Offset.zero,
                  ).animate(curved),
                  child: child,
                ),
              );
            },
      );
    } finally {
      if (mounted) setState(() => _drawerOpen = false);
    }
    if (!mounted || selection == null) return;
    if (selection == 'settings') {
      _openSettings();
      return;
    }
    final tool = toolById(selection);
    if (tool != null) _pushTool(tool);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return AnimatedBuilder(
      animation: _monitor,
      builder: (context, _) {
        final snapshot = _monitor.snapshot;
        final connection = snapshot.connection;
        final public = snapshot.publicInfo;
        final update = _update;
        final watchers = snapshot.watchers.isEmpty
            ? NetworkMonitor.defaultWatchers
            : snapshot.watchers;
        final onlineWatchers = watchers
            .where((watcher) => watcher.state == WatcherState.online)
            .length;

        final wifiName = snapshot.wifiLabel ?? connection?.wifi?.ssid;
        final cellularLabel =
            snapshot.cellularLabel ?? connection?.mobileOperator;
        final deviceName = snapshot.deviceName ?? connection?.deviceName;
        final publicName = public?.isp ?? public?.org;

        return FrostedPage(
          title: 'PingTools',
          subtitle: context.tr('Network dashboard', '網路儀表板'),
          showBack: false,
          leading: _HeaderAction(
            key: const ValueKey('tools-menu-button'),
            icon: CupertinoIcons.line_horizontal_3,
            label: context.tr('Tools menu', '工具選單'),
            onPressed: _openToolsDrawer,
          ),
          actions: [
            _HeaderAction(
              key: const ValueKey('refresh-button'),
              icon: CupertinoIcons.arrow_clockwise,
              label: context.tr('Refresh network status', '重新整理網路狀態'),
              loading: snapshot.loading,
              onPressed: snapshot.loading ? null : _refresh,
            ),
            _HeaderAction(
              key: const ValueKey('settings-button'),
              icon: CupertinoIcons.gear,
              label: context.tr('Settings', '設定'),
              onPressed: _openSettings,
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _TopologyCard(
                deviceName: deviceName,
                localIp: connection?.localIpv4,
                wifiName: wifiName,
                gatewayIp: connection?.gateway,
                publicName: publicName,
                publicIp: public?.ip,
                gatewayRttMs: snapshot.gatewayRttMs,
                internetRttMs: snapshot.internetRttMs,
                loading: snapshot.loading,
                connectionError: snapshot.connectionError,
                onTap: _openConnection,
              ),
              const SizedBox(height: 18),
              SectionLabel(
                context.tr('Service watchers', '服務監測'),
                trailing: MonoText(
                  '$onlineWatchers/${watchers.length}',
                  size: 10,
                  color: p.muted,
                ),
              ),
              const SizedBox(height: 8),
              _WatcherStrip(watchers: watchers, onOpen: _openWatcher),
              const SizedBox(height: 18),
              AppCard(
                key: const ValueKey('signal-chart'),
                padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _CardHeader(
                      icon: CupertinoIcons.waveform_path_ecg,
                      title: context.tr('Signal history', '訊號歷史'),
                    ),
                    const SizedBox(height: 4),
                    SignalHistoryChart(
                      samples: snapshot.signalHistory,
                      wifiLabel: wifiName,
                      wifiPercent:
                          snapshot.wifiPercent ??
                          connection?.wifi?.signalPercent,
                      cellularLabel: cellularLabel,
                      cellularPercent: snapshot.cellularPercent,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              AppCard(
                key: const ValueKey('subnet-chart'),
                onTap: _openSubnet,
                padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _CardHeader(
                      icon: CupertinoIcons.square_grid_2x2,
                      title: context.tr('Subnet activity', '子網活動'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          MonoText(
                            '${snapshot.activeSubnetHosts} ${context.tr('hosts', '台')}',
                            size: 10,
                            color: p.muted,
                          ),
                          const SizedBox(width: 5),
                          Icon(
                            CupertinoIcons.chevron_forward,
                            size: 13,
                            color: p.muted,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    SubnetMatrixChart(activity: snapshot.subnetActivity),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              AppCard(
                key: const ValueKey('traffic-chart'),
                padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _CardHeader(
                      icon: CupertinoIcons.arrow_up_arrow_down,
                      title: context.tr('Traffic', '流量'),
                      trailing: Pill(
                        context.tr('LIVE', '即時'),
                        color: adaptiveAccent(context, AppAccents.teal),
                      ),
                    ),
                    const SizedBox(height: 4),
                    TrafficHistoryChart(
                      samples: snapshot.trafficHistory,
                      currentDownBps: snapshot.currentDownBps,
                      currentUpBps: snapshot.currentUpBps,
                    ),
                  ],
                ),
              ),
              if (update != null && update.hasUpdate) ...[
                const SizedBox(height: 16),
                _UpdateBanner(
                  version: update.latestVersion.isNotEmpty
                      ? update.latestVersion
                      : update.tag,
                  onTap: _openSettings,
                ),
              ],
              if (!_drawerOpen) ...[
                const SizedBox(height: 20),
                SectionLabel(context.tr('All tools', '所有工具')),
                const SizedBox(height: 10),
                _ToolsGrid(onOpen: _pushTool),
              ],
              const SizedBox(height: 24),
              _Footer(version: _version),
            ],
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Header actions

class _HeaderAction extends StatelessWidget {
  const _HeaderAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.loading = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final enabled = onPressed != null;
    return Semantics(
      button: true,
      label: label,
      child: CupertinoButton(
        padding: EdgeInsets.zero,
        pressedOpacity: 0.45,
        onPressed: onPressed,
        child: Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: p.elevated.withValues(alpha: p.isDark ? 0.9 : 0.75),
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: p.border, width: 0.7),
          ),
          child: Center(
            child: loading
                ? Padding(
                    padding: const EdgeInsets.all(9),
                    child: CupertinoActivityIndicator(
                      radius: 6,
                      color: enabled ? p.primary : p.muted,
                    ),
                  )
                : Icon(icon, size: 19, color: enabled ? p.text : p.muted),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Topology panel

class _TopologyCard extends StatelessWidget {
  const _TopologyCard({
    required this.deviceName,
    required this.localIp,
    required this.wifiName,
    required this.gatewayIp,
    required this.publicName,
    required this.publicIp,
    required this.gatewayRttMs,
    required this.internetRttMs,
    required this.loading,
    required this.connectionError,
    required this.onTap,
  });

  final String? deviceName;
  final String? localIp;
  final String? wifiName;
  final String? gatewayIp;
  final String? publicName;
  final String? publicIp;
  final double? gatewayRttMs;
  final double? internetRttMs;
  final bool loading;
  final String? connectionError;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final accent = adaptiveAccent(context, AppAccents.teal);
    final phoneLabel = _orFallback(deviceName, context.tr('Phone', '手機'));
    final routerLabel = _orFallback(wifiName, context.tr('Router', '路由器'));
    final internetLabel = _orFallback(
      publicName,
      context.tr('Internet', '網際網路'),
    );

    return Semantics(
      button: true,
      label: context.tr(
        'Network topology, open connection info',
        '網路拓撲，開啟連線資訊',
      ),
      child: AppCard(
        key: const ValueKey('topology-card'),
        onTap: onTap,
        padding: const EdgeInsets.fromLTRB(12, 14, 12, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _CardHeader(
              icon: CupertinoIcons.wifi,
              title: context.tr('Network topology', '網路拓撲'),
              trailing: loading
                  ? CupertinoActivityIndicator(radius: 5, color: accent)
                  : Pill(context.tr('LIVE', '即時'), color: accent),
            ),
            const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  flex: 5,
                  child: _TopologyNode(
                    key: const ValueKey('topology-phone'),
                    icon: CupertinoIcons.device_phone_portrait,
                    label: phoneLabel,
                    value: localIp ?? '—',
                    color: accent,
                  ),
                ),
                Expanded(
                  flex: 4,
                  child: _TopologyConnector(
                    key: const ValueKey('gateway-rtt'),
                    rttMs: gatewayRttMs,
                    color: accent,
                  ),
                ),
                Expanded(
                  flex: 5,
                  child: _TopologyNode(
                    key: const ValueKey('topology-router'),
                    icon: CupertinoIcons.wifi,
                    label: routerLabel,
                    value: gatewayIp ?? '—',
                    color: accent,
                  ),
                ),
                Expanded(
                  flex: 4,
                  child: _TopologyConnector(
                    key: const ValueKey('internet-rtt'),
                    rttMs: internetRttMs,
                    color: accent,
                  ),
                ),
                Expanded(
                  flex: 5,
                  child: _TopologyNode(
                    key: const ValueKey('topology-internet'),
                    icon: CupertinoIcons.globe,
                    label: internetLabel,
                    value: publicIp ?? '—',
                    color: accent,
                  ),
                ),
              ],
            ),
            if (connectionError != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  context.tr(
                    'Network details are unavailable right now.',
                    '目前無法取得網路資訊。',
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: p.danger,
                    fontSize: 10.5,
                    height: 1.3,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _TopologyNode extends StatelessWidget {
  const _TopologyNode({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    required this.color,
  });

  final IconData icon;
  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Column(
      children: [
        Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: color.withValues(alpha: 0.32),
              width: 0.8,
            ),
          ),
          child: Icon(icon, size: 19, color: color),
        ),
        const SizedBox(height: 7),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: p.text,
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.15,
          ),
        ),
        const SizedBox(height: 1),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: MonoText(value, size: 9.5, color: p.muted, maxLines: 1),
        ),
      ],
    );
  }
}

class _TopologyConnector extends StatelessWidget {
  const _TopologyConnector({
    super.key,
    required this.rttMs,
    required this.color,
  });

  final double? rttMs;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.only(top: 3, left: 2, right: 2),
      child: SizedBox(
        height: 32,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Positioned.fill(
              child: Center(
                child: Container(
                  height: 1.4,
                  color: color.withValues(alpha: 0.55),
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2.5),
              decoration: BoxDecoration(
                color: p.card.withValues(alpha: 0.96),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: color.withValues(alpha: 0.3),
                  width: 0.7,
                ),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _rttText(rttMs),
                  maxLines: 1,
                  style: TextStyle(
                    color: rttMs == null ? p.muted : color,
                    fontSize: 9,
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Service watchers

class _WatcherStrip extends StatelessWidget {
  const _WatcherStrip({required this.watchers, required this.onOpen});

  final List<ServiceWatcher> watchers;
  final ValueChanged<ServiceWatcher> onOpen;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final rowWidth = math.min(constraints.maxWidth, 560.0);
        return SizedBox(
          height: 64,
          child: Align(
            alignment: Alignment.centerLeft,
            child: SizedBox(
              width: rowWidth,
              child: Row(
                key: const ValueKey('watchers-row'),
                children: [
                  for (var i = 0; i < watchers.length; i++) ...[
                    if (i > 0) const SizedBox(width: 6),
                    Expanded(
                      child: _WatcherTile(
                        key: ValueKey('watcher-${watchers[i].code}'),
                        watcher: watchers[i],
                        onTap: () => onOpen(watchers[i]),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _WatcherTile extends StatelessWidget {
  const _WatcherTile({super.key, required this.watcher, required this.onTap});

  final ServiceWatcher watcher;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final stateColor = _watcherColor(context, watcher.state);
    final stateLabel = _watcherStateLabel(context, watcher.state);
    final rtt = watcher.rttMs == null ? '--' : _rttText(watcher.rttMs);
    return Semantics(
      button: true,
      label: '${watcher.name}, $stateLabel, $rtt',
      child: SpringyTap(
        onTap: onTap,
        child: Container(
          height: 64,
          decoration: BoxDecoration(
            color: p.card,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: p.border.withValues(alpha: 0.8),
              width: 0.8,
            ),
          ),
          child: Stack(
            children: [
              Center(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      watcher.code,
                      style: TextStyle(
                        color: p.text,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.3,
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                right: 6,
                bottom: 6,
                child: Container(
                  key: ValueKey('watcher-dot-${watcher.code}'),
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    color: stateColor,
                    shape: BoxShape.circle,
                    border: Border.all(color: p.card, width: 1.3),
                    boxShadow: watcher.state == WatcherState.pending
                        ? null
                        : [
                            BoxShadow(
                              color: stateColor.withValues(alpha: 0.45),
                              blurRadius: 4,
                            ),
                          ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Panel chrome

class _CardHeader extends StatelessWidget {
  const _CardHeader({required this.icon, required this.title, this.trailing});

  final IconData icon;
  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Row(
      children: [
        Icon(icon, size: 14, color: p.muted),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            title.toUpperCase(),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: p.muted,
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.9,
            ),
          ),
        ),
        ?trailing,
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Update banner, tool grid and footer

class _UpdateBanner extends StatelessWidget {
  const _UpdateBanner({required this.version, required this.onTap});

  final String version;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final accent = adaptiveAccent(context, AppAccents.green);
    return Semantics(
      button: true,
      label: context.tr('Update available', '有可用的更新'),
      child: SpringyTap(
        onTap: onTap,
        child: Container(
          key: const ValueKey('update-banner'),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: accent.withValues(alpha: 0.35),
              width: 0.8,
            ),
          ),
          child: Row(
            children: [
              Icon(CupertinoIcons.arrow_down_circle, size: 20, color: accent),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.tr('Update available', '有可用的更新'),
                      style: TextStyle(
                        color: p.text,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      context.tr(
                        version.isEmpty
                            ? 'Open Settings to install the latest build.'
                            : 'Version $version is ready — open Settings to install.',
                        version.isEmpty
                            ? '開啟設定以安裝最新版本。'
                            : '版本 $version 已就緒 — 開啟設定即可安裝。',
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: p.muted,
                        fontSize: 11,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(CupertinoIcons.chevron_forward, size: 14, color: accent),
            ],
          ),
        ),
      ),
    );
  }
}

class _ToolsGrid extends StatelessWidget {
  const _ToolsGrid({required this.onOpen});

  final ValueChanged<ToolInfo> onOpen;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final columns = width < 520
            ? 2
            : width < 780
            ? 3
            : 4;
        const spacing = 10.0;
        final cardWidth = (width - spacing * (columns - 1)) / columns;
        return Wrap(
          key: const ValueKey('all-tools-grid'),
          spacing: spacing,
          runSpacing: spacing,
          children: [
            for (final tool in tools)
              SizedBox(
                width: cardWidth,
                child: _CompactToolCard(
                  key: ValueKey('tool-card-${tool.id}'),
                  tool: tool,
                  onTap: () => onOpen(tool),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _CompactToolCard extends StatelessWidget {
  const _CompactToolCard({super.key, required this.tool, required this.onTap});

  final ToolInfo tool;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final accent = adaptiveAccent(context, tool.accent);
    final scale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.6);
    final cardHeight = 74.0 * (1 + (scale - 1) * 0.8);
    return SpringyTap(
      onTap: onTap,
      child: Container(
        height: cardHeight,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        decoration: BoxDecoration(
          color: p.card,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: p.border.withValues(alpha: 0.8),
            width: 0.8,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(tool.icon, size: 17, color: accent),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    tool.title(context),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: p.text,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.2,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    tool.subtitle(context),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: p.muted,
                      fontSize: 9.5,
                      height: 1.25,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Footer extends StatelessWidget {
  const _Footer({required this.version});

  final String version;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Column(
      children: [
        Text(
          version.isEmpty ? 'PingTools v—' : 'PingTools v$version',
          style: TextStyle(
            color: p.muted,
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          context.tr('No ads · No trackers · On-device', '無廣告 · 無追蹤 · 裝置端處理'),
          textAlign: TextAlign.center,
          style: TextStyle(
            color: p.muted.withValues(alpha: 0.75),
            fontSize: 10,
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Tools drawer

class _ToolsDrawer extends StatelessWidget {
  const _ToolsDrawer({required this.version, required this.onSelect});

  final String version;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final width = math.min(MediaQuery.sizeOf(context).width * 0.86, 344.0);
    final accent = adaptiveAccent(context, AppAccents.teal);
    return Container(
      key: const ValueKey('tools-drawer'),
      width: width,
      height: double.infinity,
      decoration: BoxDecoration(
        border: Border(
          right: BorderSide(color: p.border.withValues(alpha: 0.7), width: 0.7),
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0x33000000),
            blurRadius: 26,
            offset: Offset(8, 0),
          ),
        ],
      ),
      child: ClipRect(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 26, sigmaY: 26),
          child: Container(
            color: p.bg.withValues(alpha: 0.95),
            child: SafeArea(
              right: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 8, 14),
                    child: Row(
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(13),
                            border: Border.all(
                              color: accent.withValues(alpha: 0.3),
                              width: 0.8,
                            ),
                          ),
                          child: Icon(
                            CupertinoIcons.wifi,
                            size: 21,
                            color: accent,
                          ),
                        ),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'PingTools',
                                style: TextStyle(
                                  color: p.text,
                                  fontSize: 20,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.5,
                                ),
                              ),
                              Text(
                                version.isEmpty
                                    ? context.tr('Network utilities', '網路工具')
                                    : 'v$version',
                                style: TextStyle(
                                  color: p.muted,
                                  fontSize: 10.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                        _HeaderAction(
                          key: const ValueKey('close-tools-menu'),
                          icon: CupertinoIcons.xmark,
                          label: context.tr('Close tools menu', '關閉工具選單'),
                          onPressed: () => Navigator.of(context).maybePop(),
                        ),
                      ],
                    ),
                  ),
                  DividerLine(color: p.border.withValues(alpha: 0.7)),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                      physics: const BouncingScrollPhysics(),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final tool in tools)
                            _DrawerToolRow(
                              key: ValueKey('drawer-tool-${tool.id}'),
                              tool: tool,
                              onTap: () => onSelect(tool.id),
                            ),
                        ],
                      ),
                    ),
                  ),
                  DividerLine(color: p.border.withValues(alpha: 0.7)),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                    child: Column(
                      children: [
                        _DrawerSettingsRow(
                          key: const ValueKey('drawer-settings'),
                          onTap: () => onSelect('settings'),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          version.isEmpty ? 'PingTools' : 'PingTools v$version',
                          style: TextStyle(
                            color: p.muted,
                            fontSize: 10,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          context.tr(
                            'No ads · No trackers · On-device',
                            '無廣告 · 無追蹤 · 裝置端處理',
                          ),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: p.muted.withValues(alpha: 0.7),
                            fontSize: 9.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DrawerToolRow extends StatelessWidget {
  const _DrawerToolRow({super.key, required this.tool, required this.onTap});

  final ToolInfo tool;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final accent = adaptiveAccent(context, tool.accent);
    return Semantics(
      button: true,
      label: tool.title(context),
      child: SpringyTap(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(13)),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(tool.icon, size: 18, color: accent),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tool.title(context),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: p.text,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.2,
                        ),
                      ),
                      Text(
                        tool.subtitle(context),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: p.muted,
                          fontSize: 10,
                          height: 1.25,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Icon(
                  CupertinoIcons.chevron_forward,
                  size: 13,
                  color: p.muted.withValues(alpha: 0.75),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DrawerSettingsRow extends StatelessWidget {
  const _DrawerSettingsRow({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final accent = adaptiveAccent(context, AppAccents.violet);
    return Semantics(
      button: true,
      label: context.tr('Settings', '設定'),
      child: SpringyTap(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            color: p.card,
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: p.border.withValues(alpha: 0.8),
              width: 0.8,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(CupertinoIcons.gear, size: 17, color: accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  context.tr('Settings', '設定'),
                  style: TextStyle(
                    color: p.text,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Icon(CupertinoIcons.chevron_forward, size: 13, color: p.muted),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Small formatting helpers

String _orFallback(String? value, String fallback) {
  final trimmed = value?.trim() ?? '';
  return trimmed.isEmpty ? fallback : trimmed;
}

String _rttText(double? ms) {
  if (ms == null || !ms.isFinite || ms < 0) return '--';
  if (ms < 1) return '<1 ms';
  return '${ms.round()} ms';
}

Color _watcherColor(BuildContext context, WatcherState state) {
  final p = context.palette;
  switch (state) {
    case WatcherState.online:
      return p.success;
    case WatcherState.slow:
      return p.warning;
    case WatcherState.offline:
      return p.danger;
    case WatcherState.pending:
      return p.muted.withValues(alpha: 0.55);
  }
}

String _watcherStateLabel(BuildContext context, WatcherState state) {
  switch (state) {
    case WatcherState.online:
      return context.tr('online', '線上');
    case WatcherState.slow:
      return context.tr('slow', '緩慢');
    case WatcherState.offline:
      return context.tr('offline', '離線');
    case WatcherState.pending:
      return context.tr('pending', '等待中');
  }
}
