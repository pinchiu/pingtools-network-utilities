import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../../core/app_settings.dart';
import '../../core/models.dart';
import '../../core/net/subnet_scanner.dart';
import '../../core/util/format.dart';
import '../localization.dart';
import '../tool_registry.dart';
import '../theme.dart';
import '../widgets.dart';
import 'http_screen.dart';
import 'ping_screen.dart';
import 'port_scanner_screen.dart';
import 'wol_screen.dart';

const String _historyKey = 'subnet';
const int _maxRenderedHosts = 200;

enum SubnetSuggestionKind { gateway, local, subnet }

/// Host list ordering offered by the subnet results header.
enum SubnetHostSort { ip, rtt, ports }

class SubnetSuggestion {
  final SubnetSuggestionKind kind;
  final String value;
  final String cidr;

  const SubnetSuggestion({
    required this.kind,
    required this.value,
    required this.cidr,
  });
}

/// Presentation state for the subnet scanner.
class SubnetViewModel extends ChangeNotifier {
  SubnetViewModel({this.probeAdapter}) {
    _recent = AppSettings.instance.recent(_historyKey);
  }

  /// Optional deterministic discovery seam used by widget tests.
  final SubnetProbeAdapter? probeAdapter;

  final TextEditingController cidrController = TextEditingController(
    text: AppSettings.instance.inputOrDefault('subnet', ''),
  );
  final TextEditingController filterController = TextEditingController();

  SubnetInfo? _detected;
  bool _detecting = false;
  String? _detectError;
  SubnetInfo? _info;
  List<LanHost> _hosts = const [];
  int _scanned = 0;
  int _total = 0;
  bool _scanning = false;
  bool _includePortProbe =
      AppSettings.instance.prefBool('subnet_ports') ?? false;
  int _durationMs = 0;
  String? _error;
  String? _gateway;
  List<String> _recent = const [];
  StreamSubscription<SubnetScanEvent>? _subscription;
  bool _cidrTouched = false;
  bool _disposed = false;
  int _runId = 0;

  String _phase = 'hosts';
  int _probedHosts = 0;
  int _totalProbeHosts = 0;
  bool _stopped = false;
  Stopwatch? _scanWatch;

  String _filter = '';
  SubnetHostSort _sort = SubnetHostSort.ip;
  bool _showAllHosts = false;

  SubnetInfo? get detected => _detected;
  bool get detecting => _detecting;
  String? get detectError => _detectError;
  SubnetInfo? get info => _info;
  List<LanHost> get hosts => _hosts;
  int get scanned => _scanned;
  int get total => _total;
  bool get scanning => _scanning;
  bool get includePortProbe => _includePortProbe;
  int get durationMs => _durationMs;
  String? get error => _error;
  String? get gateway => _gateway;
  List<String> get recent => _recent;

  String get phase => _phase;
  int get probedHosts => _probedHosts;
  int get totalProbeHosts => _totalProbeHosts;
  bool get stopped => _stopped;

  String get filter => _filter;
  SubnetHostSort get sort => _sort;
  bool get showAllHosts => _showAllHosts;

  double get progress => _total <= 0 ? 0 : (_scanned / _total).clamp(0.0, 1.0);

  double get portProgress => _totalProbeHosts <= 0
      ? 0
      : (_probedHosts / _totalProbeHosts).clamp(0.0, 1.0);

  bool get probingPorts => _phase == 'ports';

  /// Number of usable addresses for the current input, or 0 when invalid.
  int get plannedHosts {
    final info = parseSubnetInput(cidrController.text);
    if (info == null) return 0;
    return _usableTotal(info);
  }

  /// Hosts after the current filter and sort, before the render cap.
  int get matchingHostCount => _arrangeHosts().length;

  /// Hosts actually rendered: filtered, sorted, and capped unless "Show all".
  List<LanHost> get visibleHosts {
    final arranged = _arrangeHosts();
    if (_showAllHosts || arranged.length <= _maxRenderedHosts) {
      return List<LanHost>.unmodifiable(arranged);
    }
    return List<LanHost>.unmodifiable(arranged.take(_maxRenderedHosts));
  }

  @override
  void dispose() {
    _disposed = true;
    _scanWatch?.stop();
    unawaited(
      AppSettings.instance.rememberInputNow('subnet', cidrController.text),
    );
    try {
      _subscription?.cancel();
    } catch (_) {
      // The stream may already be closed.
    }
    cidrController.dispose();
    filterController.dispose();
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  List<SubnetSuggestion> get suggestions {
    final info = _detected;
    if (info == null) return const [];
    final out = <SubnetSuggestion>[];
    final seen = <String>{};
    final prefix = info.prefixLength;

    String? networkKey(String ip) {
      final value = ipv4ToInt(ip);
      if (value == null) return null;
      return '${intToIpv4(value & prefixMask(prefix))}/$prefix';
    }

    final subnetIp = info.cidr.split('/').first.trim();
    final subnetKey = networkKey(subnetIp);
    if (subnetKey != null) seen.add(subnetKey);
    if (info.cidr.trim().isNotEmpty) {
      out.add(
        SubnetSuggestion(
          kind: SubnetSuggestionKind.subnet,
          value: info.cidr,
          cidr: info.cidr,
        ),
      );
    }

    final gateway = info.gateway;
    if (gateway != null && isValidIpv4(gateway)) {
      final key = networkKey(gateway);
      if (key != null && seen.add(key)) {
        out.add(
          SubnetSuggestion(
            kind: SubnetSuggestionKind.gateway,
            value: gateway,
            cidr: '$gateway/$prefix',
          ),
        );
      }
    }
    if (isValidIpv4(info.localIp)) {
      final key = networkKey(info.localIp);
      if (key != null && seen.add(key)) {
        out.add(
          SubnetSuggestion(
            kind: SubnetSuggestionKind.local,
            value: info.localIp,
            cidr: '${info.localIp}/$prefix',
          ),
        );
      }
    }
    return out;
  }

  /// Detects the current LAN subnet.
  ///
  /// When [forceApply] is true the detected CIDR overwrites the input even if
  /// the user already typed something (explicit Detect tap). The initial
  /// auto-detection leaves a remembered input untouched.
  Future<void> detect({bool forceApply = false}) async {
    if (_detecting) return;
    _detecting = true;
    _detectError = null;
    _notify();
    SubnetInfo? info;
    try {
      info = await SubnetScanner.detectLocalSubnet(adapter: probeAdapter);
    } catch (_) {
      info = null;
    }
    if (_disposed) return;
    _detecting = false;
    if (info == null) {
      _detectError = 'detectFailed';
      _notify();
      return;
    }
    _detected = info;
    _gateway = info.gateway;
    final shouldApply =
        forceApply ||
        (!_cidrTouched &&
            !_scanning &&
            _info == null &&
            cidrController.text.trim().isEmpty);
    if (shouldApply) {
      cidrController.text = info.cidr;
      cidrController.selection = TextSelection.collapsed(
        offset: info.cidr.length,
      );
      unawaited(AppSettings.instance.rememberInputNow('subnet', info.cidr));
      if (!_scanning) {
        _info = null;
        _hosts = const [];
        _scanned = 0;
        _total = 0;
        _durationMs = 0;
        _error = null;
        _stopped = false;
        _phase = 'hosts';
        _probedHosts = 0;
        _totalProbeHosts = 0;
        _scanWatch = null;
      }
    }
    _notify();
  }

  void markEdited() {
    _cidrTouched = true;
    AppSettings.instance.rememberInput('subnet', cidrController.text);
    if (_scanning) return;
    _info = null;
    _hosts = const [];
    _scanned = 0;
    _total = 0;
    _durationMs = 0;
    _error = null;
    _stopped = false;
    _phase = 'hosts';
    _probedHosts = 0;
    _totalProbeHosts = 0;
    _scanWatch = null;
    _notify();
  }

  void applyCidr(String cidr) {
    if (_scanning) return;
    cidrController.text = cidr;
    cidrController.selection = TextSelection.collapsed(offset: cidr.length);
    unawaited(AppSettings.instance.rememberInputNow('subnet', cidr));
    markEdited();
  }

  void setPortProbe(bool value) {
    if (_scanning || value == _includePortProbe) return;
    _includePortProbe = value;
    unawaited(AppSettings.instance.setPrefBool('subnet_ports', value));
    _notify();
  }

  void setFilter(String value) {
    if (_filter == value) return;
    _filter = value;
    _notify();
  }

  void setSort(SubnetHostSort value) {
    if (_sort == value) return;
    _sort = value;
    _notify();
  }

  void setShowAllHosts(bool value) {
    if (_showAllHosts == value) return;
    _showAllHosts = value;
    _notify();
  }

  Future<void> scan() async {
    if (_scanning) return;
    final input = cidrController.text.trim();
    final info = parseSubnetInput(input);
    unawaited(AppSettings.instance.rememberInputNow('subnet', input));
    if (info == null) {
      _error = _inputProblem(input);
      _notify();
      return;
    }
    final usable = _usableTotal(info);
    if (usable <= 0) {
      _error = 'invalidInput';
      _notify();
      return;
    }
    if (usable > 4096) {
      _error = 'tooLarge';
      _notify();
      return;
    }
    final old = _subscription;
    _subscription = null;
    final run = ++_runId;
    _scanning = true;
    _detectError = null;
    _error = null;
    _stopped = false;
    _hosts = const [];
    _scanned = 0;
    _total = usable;
    _durationMs = 0;
    _phase = 'hosts';
    _probedHosts = 0;
    _totalProbeHosts = 0;
    _info = info;
    _scanWatch?.stop();
    _scanWatch = Stopwatch()..start();
    _notify();
    try {
      await old?.cancel();
    } catch (_) {
      // The old stream may already be closed.
    }
    if (_disposed || run != _runId) return;
    _subscription =
        SubnetScanner.scan(
          SubnetConfig(cidr: input, includePortProbe: _includePortProbe),
          adapter: probeAdapter,
        ).listen(
          (event) => _onEvent(run, event),
          onError: (Object error, StackTrace stackTrace) =>
              _onStreamError(run, error, stackTrace),
          onDone: () => _onStreamDone(run),
          cancelOnError: false,
        );
  }

  Future<void> stop() async {
    if (!_scanning) return;
    _runId += 1;
    _scanning = false;
    _stopped = true;
    _durationMs = _scanWatch?.elapsedMilliseconds ?? _durationMs;
    _scanWatch?.stop();
    _scanWatch = null;
    _notify();
    final sub = _subscription;
    _subscription = null;
    try {
      await sub?.cancel();
    } catch (_) {
      // Cancellation is best-effort.
    }
    final info = _info;
    if (info != null) unawaited(_remember(info.cidr));
  }

  void _onEvent(int run, SubnetScanEvent event) {
    if (_disposed || run != _runId) return;
    switch (event) {
      case SubnetScanStarted(:final info):
        _info = info;
        _gateway = info.gateway;
        if (info.totalHosts > 0) _total = info.totalHosts;
      case SubnetScanProgress(
        :final scanned,
        :final total,
        :final found,
        :final phase,
        :final probedHosts,
        :final totalProbeHosts,
      ):
        _scanned = scanned;
        if (total > 0) _total = total;
        _hosts = _sorted(found);
        _phase = phase;
        _probedHosts = probedHosts;
        _totalProbeHosts = totalProbeHosts;
      case SubnetScanFinished(:final hosts, :final durationMs):
        _scanning = false;
        _hosts = _sorted(hosts);
        _durationMs = durationMs;
        _error = null;
        _stopped = false;
        _phase = 'hosts';
        _scanWatch?.stop();
        _scanWatch = null;
        _subscription = null;
        unawaited(_remember(_info?.cidr ?? cidrController.text.trim()));
      case SubnetScanFailed(:final message):
        _scanning = false;
        _error = message;
        _stopped = false;
        _durationMs = _scanWatch?.elapsedMilliseconds ?? _durationMs;
        _scanWatch?.stop();
        _scanWatch = null;
        _subscription = null;
    }
    _notify();
  }

  void _onStreamError(int run, Object error, StackTrace stackTrace) {
    if (_disposed || run != _runId) return;
    _scanning = false;
    _subscription = null;
    _error = 'network';
    _durationMs = _scanWatch?.elapsedMilliseconds ?? _durationMs;
    _scanWatch?.stop();
    _scanWatch = null;
    _notify();
  }

  void _onStreamDone(int run) {
    if (_disposed || run != _runId) return;
    _subscription = null;
    if (!_scanning) return;
    _scanning = false;
    _error = 'ended';
    _durationMs = _scanWatch?.elapsedMilliseconds ?? _durationMs;
    _scanWatch?.stop();
    _scanWatch = null;
    _notify();
  }

  List<LanHost> _arrangeHosts() {
    final query = _filter.trim().toLowerCase();
    final list = _hosts.where((host) => _matches(host, query)).toList();
    int byIp(LanHost a, LanHost b) =>
        (ipv4ToInt(a.ip) ?? 0).compareTo(ipv4ToInt(b.ip) ?? 0);
    switch (_sort) {
      case SubnetHostSort.ip:
        list.sort(byIp);
      case SubnetHostSort.rtt:
        list.sort((a, b) {
          final left = a.rttMs;
          final right = b.rttMs;
          if (left == null && right == null) return byIp(a, b);
          if (left == null) return 1;
          if (right == null) return -1;
          final cmp = left.compareTo(right);
          return cmp == 0 ? byIp(a, b) : cmp;
        });
      case SubnetHostSort.ports:
        list.sort((a, b) {
          final cmp = b.openPorts.length.compareTo(a.openPorts.length);
          return cmp == 0 ? byIp(a, b) : cmp;
        });
    }
    return list;
  }

  static bool _matches(LanHost host, String query) {
    if (query.isEmpty) return true;
    if (host.ip.contains(query)) return true;
    final name = host.hostname?.toLowerCase();
    if (name != null && name.contains(query)) return true;
    final mac = host.mac?.toLowerCase();
    if (mac != null && mac.contains(query)) return true;
    final method = host.probeMethod?.toLowerCase();
    if (method != null && method.contains(query)) return true;
    for (final port in host.openPorts) {
      if ('$port'.contains(query)) return true;
      final service = serviceNameForPort(port).toLowerCase();
      if (service.isNotEmpty && service.contains(query)) return true;
    }
    return false;
  }

  static List<LanHost> _sorted(List<LanHost> hosts) {
    final list = List<LanHost>.of(hosts);
    list.sort((a, b) => (ipv4ToInt(a.ip) ?? 0).compareTo(ipv4ToInt(b.ip) ?? 0));
    return list;
  }

  static int _usableTotal(SubnetInfo info) {
    if (info.cidr.contains('/')) {
      final range = subnetRange(info);
      if (range.prefix >= 31) {
        return range.broadcast - range.network + 1;
      }
      final usable = range.broadcast - range.network - 1;
      return usable < 0 ? 0 : usable;
    }
    return info.totalHosts;
  }

  /// Distinguishes malformed input from a valid target that exceeds 4096 hosts.
  static String _inputProblem(String input) {
    final value = input.trim();
    if (value.isEmpty) return 'invalidInput';

    final slash = value.indexOf('/');
    if (slash >= 0) {
      if (value.indexOf('/', slash + 1) >= 0) return 'invalidInput';
      final address = value.substring(0, slash).trim();
      final prefix = int.tryParse(value.substring(slash + 1).trim());
      if (!isValidIpv4(address) || prefix == null) return 'invalidInput';
      if (prefix < 8 || prefix > 30) return 'invalidInput';
      final usable = (1 << (32 - prefix)) - 2;
      return usable > 4096 ? 'tooLarge' : 'invalidInput';
    }

    final dash = value.indexOf('-');
    if (dash >= 0) {
      if (value.indexOf('-', dash + 1) >= 0) return 'invalidInput';
      final startText = value.substring(0, dash).trim();
      final endText = value.substring(dash + 1).trim();
      if (!isValidIpv4(startText)) return 'invalidInput';
      final start = ipv4ToInt(startText)!;
      int? end;
      if (endText.contains('.')) {
        if (isValidIpv4(endText)) end = ipv4ToInt(endText);
      } else if (RegExp(r'^\d{1,3}$').hasMatch(endText)) {
        final octet = int.tryParse(endText);
        if (octet != null && octet <= 255) {
          end = (start & 0xFFFFFF00) | octet;
        }
      }
      if (end == null || end < start) return 'invalidInput';
      return end - start + 1 > 4096 ? 'tooLarge' : 'invalidInput';
    }
    return 'invalidInput';
  }

  Future<void> _remember(String value) async {
    try {
      await AppSettings.instance.addRecent(_historyKey, value);
    } catch (_) {
      return;
    }
    if (_disposed) return;
    _recent = AppSettings.instance.recent(_historyKey);
    _notify();
  }
}

class SubnetScreen extends StatefulWidget {
  const SubnetScreen({super.key, this.probeAdapter});

  /// Optional deterministic discovery seam used by widget tests.
  final SubnetProbeAdapter? probeAdapter;

  @override
  State<SubnetScreen> createState() => _SubnetScreenState();
}

enum _HostAction { ping, portScan, httpInspect, wakeOnLan, copyIp }

class _SubnetScreenState extends State<SubnetScreen> {
  late final SubnetViewModel _vm;
  Timer? _copiedTimer;
  bool _copied = false;

  Color get _accent => adaptiveAccent(context, toolById('subnet')!.accent);

  @override
  void initState() {
    super.initState();
    _vm = SubnetViewModel(probeAdapter: widget.probeAdapter);
    _vm.detect();
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _vm.dispose();
    super.dispose();
  }

  void _flashCopied() {
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(milliseconds: 1600), () {
      if (!mounted) return;
      setState(() => _copied = false);
    });
  }

  Future<void> _copyHosts() async {
    final hosts = _vm.hosts;
    if (hosts.isEmpty) return;
    final lines = <String>[];
    for (final host in hosts) {
      final parts = <String>[host.ip];
      if (host.isLocal) parts.add('local');
      if (host.isGateway || host.ip == _vm.gateway) parts.add('gateway');
      if (host.mac != null) parts.add(host.mac!);
      if (host.hostname != null) parts.add(host.hostname!);
      if (host.openPorts.isNotEmpty) {
        parts.add('ports=${host.openPorts.join(',')}');
      }
      lines.add(parts.join('\t'));
    }
    try {
      await Clipboard.setData(ClipboardData(text: lines.join('\n')));
    } catch (_) {
      return;
    }
    HapticFeedback.selectionClick();
    _flashCopied();
  }

  void _push(Widget screen) {
    if (!mounted) return;
    Navigator.of(context)
        .push(CupertinoPageRoute<void>(builder: (_) => screen));
  }

  Future<void> _showHostActions(LanHost host) async {
    final action = await showCupertinoModalPopup<_HostAction>(
      context: context,
      builder: (sheetContext) => CupertinoActionSheet(
        title: Text(
          host.ip,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 15),
        ),
        message: Text(
          host.hostname ??
              context.tr('Choose an action for this host', '選擇要對這台主機執行的動作'),
        ),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () => Navigator.of(sheetContext).pop(_HostAction.ping),
            child: _sheetLabel(
              CupertinoIcons.wifi,
              context.tr('Ping', 'Ping 測試'),
            ),
          ),
          CupertinoActionSheetAction(
            onPressed: () =>
                Navigator.of(sheetContext).pop(_HostAction.portScan),
            child: _sheetLabel(
              CupertinoIcons.square_grid_2x2,
              context.tr('Port Scan', '連接埠掃描'),
            ),
          ),
          CupertinoActionSheetAction(
            onPressed: () =>
                Navigator.of(sheetContext).pop(_HostAction.httpInspect),
            child: _sheetLabel(
              CupertinoIcons.link,
              context.tr('HTTP Inspect', 'HTTP 檢查'),
            ),
          ),
          if (host.mac != null)
            CupertinoActionSheetAction(
              onPressed: () =>
                  Navigator.of(sheetContext).pop(_HostAction.wakeOnLan),
              child: _sheetLabel(
                CupertinoIcons.power,
                context.tr('Wake-on-LAN', '網路喚醒'),
              ),
            ),
          CupertinoActionSheetAction(
            onPressed: () => Navigator.of(sheetContext).pop(_HostAction.copyIp),
            child: _sheetLabel(
              CupertinoIcons.doc_on_doc,
              context.tr('Copy IP', '複製 IP'),
            ),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.of(sheetContext).pop(),
          child: Text(context.tr('Cancel', '取消')),
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _HostAction.ping:
        _push(PingScreen(initialHost: host.ip));
      case _HostAction.portScan:
        _push(PortScannerScreen(initialHost: host.ip));
      case _HostAction.httpInspect:
        _push(HttpScreen(initialUrl: 'http://${host.ip}'));
      case _HostAction.wakeOnLan:
        final mac = host.mac;
        if (mac == null) return;
        _push(
          WolScreen(initialMac: mac, initialName: host.hostname ?? host.ip),
        );
      case _HostAction.copyIp:
        try {
          await Clipboard.setData(ClipboardData(text: host.ip));
          HapticFeedback.selectionClick();
        } catch (_) {
          // Clipboard access can be unavailable on some platforms.
        }
    }
  }

  Widget _sheetLabel(IconData icon, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [Icon(icon, size: 18), const SizedBox(width: 8), Text(label)],
    );
  }

  String _errorText(BuildContext context, String? error) {
    if (error == null) return '';
    if (error == 'tooLarge' || error.contains('too large')) {
      return context.tr(
        'That subnet is too large (max 4096 hosts). Try a /20 or a smaller range.',
        '此子網路過大（最多 4096 台主機）。請改用 /20 或更小的範圍。',
      );
    }
    if (error.contains('Invalid subnet') ||
        error.contains('does not contain')) {
      return context.tr(
        'Enter a valid CIDR, IP range, or single IP (max 4096 hosts).',
        '請輸入有效的 CIDR、IP 範圍或單一 IP（最多 4096 台主機）。',
      );
    }
    if (error.contains('Unable to run ping')) {
      return context.tr(
        'Ping is not available on this device, so the subnet could not be scanned.',
        '此裝置無法執行 ping，因此無法掃描子網路。',
      );
    }
    switch (error) {
      case 'invalidInput':
        return context.tr(
          'Enter a valid CIDR, IP range, or single IP (max 4096 hosts).',
          '請輸入有效的 CIDR、IP 範圍或單一 IP（最多 4096 台主機）。',
        );
      case 'network':
        return context.tr(
          'Network error while scanning. Try again.',
          '掃描時發生網路錯誤，請再試一次。',
        );
      case 'ended':
        return context.tr(
          'The scan ended unexpectedly. Try again.',
          '掃描意外結束，請再試一次。',
        );
      default:
        return error;
    }
  }

  String _suggestionLabel(BuildContext context, SubnetSuggestion suggestion) {
    switch (suggestion.kind) {
      case SubnetSuggestionKind.gateway:
        return '${context.tr('Gateway', '閘道')} · ${suggestion.value}';
      case SubnetSuggestionKind.local:
        return '${context.tr('This device', '本機')} · ${suggestion.value}';
      case SubnetSuggestionKind.subnet:
        return '${context.tr('Subnet', '子網路')} · ${suggestion.value}';
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return FrostedPage(
      title: context.tr('Subnet Scanner', '子網路掃描'),
      subtitle: context.tr('LAN host discovery', '區域網路裝置探索'),
      child: ListenableBuilder(
        listenable: _vm,
        builder: (context, _) {
          final hosts = _vm.hosts;
          final visible = _vm.visibleHosts;
          final matching = _vm.matchingHostCount;
          final info = _vm.info;
          final error = _vm.error;
          final portPhase = _vm.probingPorts && _vm.totalProbeHosts > 0;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_vm.detecting)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: AppCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 14,
                    ),
                    child: Row(
                      children: [
                        const CupertinoActivityIndicator(radius: 8),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            context.tr('Detecting your network…', '正在偵測您的網路…'),
                            style: TextStyle(color: p.muted, fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              else if (_vm.detectError != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: AppCard(
                    color: p.warning.withValues(alpha: 0.08),
                    padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
                    child: Row(
                      children: [
                        Icon(
                          CupertinoIcons.exclamationmark_triangle,
                          size: 16,
                          color: p.warning,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            context.tr(
                              'Could not detect your network. Enter a subnet manually.',
                              '無法自動偵測網路，請手動輸入子網路。',
                            ),
                            style: TextStyle(
                              color: p.text,
                              fontSize: 12,
                              height: 1.35,
                            ),
                          ),
                        ),
                        CupertinoButton(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          onPressed: _vm.detecting || _vm.scanning
                              ? null
                              : () {
                                  FocusScope.of(context).unfocus();
                                  _vm.detect(forceApply: true);
                                },
                          child: Text(
                            context.tr('Retry', '重試'),
                            style: TextStyle(
                              color: _accent,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              AppCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Text(
                          context.tr('Target subnet', '目標子網路'),
                          style: TextStyle(
                            color: p.text,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Pill(
                          _vm.plannedHosts > 0
                              ? '${_vm.plannedHosts} ${context.tr('hosts', '台主機')}'
                              : context.tr('Enter a range', '請輸入範圍'),
                          color: _vm.plannedHosts > 0 ? p.muted : p.warning,
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    AppField(
                      label: context.tr('CIDR or IP range', 'CIDR 或 IP 範圍'),
                      controller: _vm.cidrController,
                      placeholder: '192.168.1.0/24',
                      monospace: true,
                      enabled: !_vm.scanning,
                      onChanged: (_) => _vm.markEdited(),
                      suffix: CupertinoButton(
                        padding: const EdgeInsets.only(right: 10, left: 4),
                        onPressed: _vm.scanning || _vm.detecting
                            ? null
                            : () {
                                FocusScope.of(context).unfocus();
                                _vm.detect(forceApply: true);
                              },
                        child: Icon(
                          CupertinoIcons.location,
                          size: 20,
                          color: _accent,
                          semanticLabel: context.tr(
                            'Detect local subnet',
                            '偵測區域子網路',
                          ),
                        ),
                      ),
                    ),
                    if (_vm.suggestions.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final suggestion in _vm.suggestions)
                            SpringyTap(
                              onTap: _vm.scanning
                                  ? null
                                  : () {
                                      FocusScope.of(context).unfocus();
                                      _vm.applyCidr(suggestion.cidr);
                                    },
                              child: Pill(
                                _suggestionLabel(context, suggestion),
                                color: _accent,
                              ),
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: _accent.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(
                            CupertinoIcons.square_grid_2x2,
                            size: 16,
                            color: _accent,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                context.tr('Probe common ports', '探測常用連接埠'),
                                style: TextStyle(
                                  color: p.text,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                '22, 80, 443, 445, 3389, 8080',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: p.muted, fontSize: 10),
                              ),
                            ],
                          ),
                        ),
                        Semantics(
                          label: context.tr('Probe common ports', '探測常用連接埠'),
                          child: SizedBox(
                            height: 44,
                            child: Center(
                              child: CupertinoSwitch(
                                value: _vm.includePortProbe,
                                onChanged: _vm.scanning
                                    ? null
                                    : (value) => _vm.setPortProbe(value),
                                activeTrackColor: _accent,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    AppButton(
                      label: _vm.scanning
                          ? context.tr('Stop', '停止')
                          : context.tr('Scan', '掃描'),
                      icon: _vm.scanning
                          ? CupertinoIcons.stop_fill
                          : CupertinoIcons.arrow_clockwise,
                      secondary: _vm.scanning,
                      onPressed: _vm.scanning
                          ? () => _vm.stop()
                          : (_vm.detecting
                                ? null
                                : () {
                                    FocusScope.of(context).unfocus();
                                    _vm.scan();
                                  }),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              if (error != null) ...[
                ErrorBanner(_errorText(context, error)),
                const SizedBox(height: 12),
              ],
              if (_vm.stopped && !_vm.scanning) ...[
                AppCard(
                  color: p.warning.withValues(alpha: 0.08),
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        CupertinoIcons.pause_circle,
                        size: 18,
                        color: p.warning,
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.tr('Scan stopped', '掃描已停止'),
                              style: TextStyle(
                                color: p.text,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${context.tr('Stopped after', '已於')} '
                              '${formatDuration(_vm.durationMs)} · '
                              '${context.tr('${hosts.length} hosts found', '找到 ${hosts.length} 台主機')}',
                              style: TextStyle(
                                color: p.muted,
                                fontSize: 11,
                                height: 1.35,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (_vm.scanning) ...[
                AppCard(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          const CupertinoActivityIndicator(radius: 8),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              portPhase
                                  ? context.tr('Probing ports…', '正在探測連接埠…')
                                  : context.tr('Scanning subnet…', '正在掃描子網路…'),
                              style: TextStyle(color: p.text, fontSize: 13),
                            ),
                          ),
                          MonoText(
                            portPhase
                                ? '${_vm.probedHosts} / ${_vm.totalProbeHosts}'
                                : '${_vm.scanned} / ${_vm.total}',
                            size: 12,
                            color: p.muted,
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      ProgressTrack(
                        portPhase ? _vm.portProgress : _vm.progress,
                        color: _accent,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        portPhase
                            ? '${context.tr('Probing common ports', '正在探測常用連接埠')}'
                                  ' · ${_vm.probedHosts}/${_vm.totalProbeHosts}'
                            : '${hosts.length} '
                                  '${context.tr('hosts found', '台主機找到')}',
                        style: TextStyle(color: p.muted, fontSize: 11),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
              ],
              if ((hosts.isNotEmpty || (info != null && !_vm.scanning)) &&
                  (error == null || hosts.isNotEmpty)) ...[
                SectionLabel(
                  context.tr('Hosts', '主機'),
                  trailing: hosts.isEmpty
                      ? null
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: Text(
                                _copied
                                    ? context.tr('Copied', '已複製')
                                    : context.tr('Copy', '複製'),
                                style: TextStyle(
                                  color: _copied ? p.success : p.muted,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                            CupertinoButton(
                              padding: EdgeInsets.zero,
                              onPressed: _copyHosts,
                              child: Icon(
                                CupertinoIcons.doc_on_doc,
                                size: 18,
                                color: p.muted,
                                semanticLabel: context.tr(
                                  'Copy host list',
                                  '複製主機清單',
                                ),
                              ),
                            ),
                          ],
                        ),
                ),
                const SizedBox(height: 8),
                if (!_vm.scanning) ...[
                  Row(
                    children: [
                      Expanded(
                        child: StatTile(
                          label: context.tr('Hosts found', '找到主機'),
                          value: '${hosts.length}',
                          accent: _accent,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: StatTile(
                          label: context.tr('Duration', '耗時'),
                          value: (_vm.durationMs > 0 || _vm.stopped)
                              ? formatDuration(_vm.durationMs)
                              : '--',
                          accent: _accent,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${info?.cidr ?? _vm.cidrController.text} · '
                    '${context.tr('scanned', '已掃描')} ${_vm.scanned}/${_vm.total}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: p.muted, fontSize: 11),
                  ),
                  if (hosts.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    AppField(
                      label: context.tr('Filter hosts', '篩選主機'),
                      controller: _vm.filterController,
                      placeholder: context.tr(
                        'IP, name, MAC or port',
                        'IP、名稱、MAC 或連接埠',
                      ),
                      monospace: true,
                      onChanged: _vm.setFilter,
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Text(
                          context.tr('Sort', '排序'),
                          style: TextStyle(
                            color: p.muted,
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: CupertinoSegmentedControl<SubnetHostSort>(
                            groupValue: _vm.sort,
                            onValueChanged: _vm.setSort,
                            borderColor: p.border,
                            unselectedColor: p.card,
                            selectedColor: _accent,
                            children: {
                              SubnetHostSort.ip: _sortSegment(
                                context,
                                'IP',
                                SubnetHostSort.ip,
                              ),
                              SubnetHostSort.rtt: _sortSegment(
                                context,
                                'RTT',
                                SubnetHostSort.rtt,
                              ),
                              SubnetHostSort.ports: _sortSegment(
                                context,
                                context.tr('Ports', '連接埠'),
                                SubnetHostSort.ports,
                              ),
                            },
                          ),
                        ),
                      ],
                    ),
                    if (matching > _maxRenderedHosts) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _vm.showAllHosts
                                  ? context.tr(
                                      'Showing all $matching hosts.',
                                      '顯示全部 $matching 台主機。',
                                    )
                                  : context.tr(
                                      'Showing first $_maxRenderedHosts of '
                                          '$matching hosts.',
                                      '僅顯示前 $_maxRenderedHosts / '
                                          '$matching 台主機。',
                                    ),
                              style: TextStyle(color: p.muted, fontSize: 11),
                            ),
                          ),
                          Semantics(
                            label: context.tr('Show all', '顯示全部'),
                            child: SizedBox(
                              height: 40,
                              child: Center(
                                child: CupertinoSwitch(
                                  value: _vm.showAllHosts,
                                  onChanged: _vm.setShowAllHosts,
                                  activeTrackColor: _accent,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            context.tr('Show all', '顯示全部'),
                            style: TextStyle(color: p.muted, fontSize: 11),
                          ),
                        ],
                      ),
                    ],
                  ],
                  const SizedBox(height: 10),
                ],
                if (visible.isEmpty && !_vm.scanning) ...[
                  if (hosts.isNotEmpty)
                    EmptyState(
                      icon: CupertinoIcons.search,
                      title: context.tr('No matching hosts', '沒有符合的主機'),
                      body: context.tr(
                        'Try a different filter, or clear it to see every host.',
                        '嘗試其他篩選條件，或清除篩選以顯示所有主機。',
                      ),
                    )
                  else if (!_vm.stopped)
                    EmptyState(
                      icon: CupertinoIcons.antenna_radiowaves_left_right,
                      title: context.tr('No hosts found', '未找到主機'),
                      body: context.tr(
                        'Try a wider range, or confirm this device is on the same Wi-Fi or LAN.',
                        '嘗試更大的範圍，或確認本機連線到同一個 Wi-Fi 或區域網路。',
                      ),
                    ),
                ] else
                  for (final host in visible) ...[
                    _HostCard(
                      host: host,
                      gateway: _vm.gateway,
                      accent: _accent,
                      onTap: () => _showHostActions(host),
                    ),
                    const SizedBox(height: 8),
                  ],
                if (hosts.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(CupertinoIcons.info, size: 14, color: p.muted),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          context.tr(
                            'Android 10+ may hide MAC addresses for privacy. IP and latency are still shown.',
                            'Android 10 以上可能基於隱私隱藏 MAC 位址；IP 與延遲仍可正常顯示。',
                          ),
                          style: TextStyle(
                            color: p.muted,
                            fontSize: 11,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ] else if (!_vm.scanning && !_vm.detecting && error == null) ...[
                const SizedBox(height: 8),
                EmptyState(
                  icon: CupertinoIcons.antenna_radiowaves_left_right,
                  title: context.tr('Ready to scan', '準備掃描'),
                  body: context.tr(
                    'Choose a suggested subnet or type a range, then tap Scan.',
                    '選擇建議的子網路或輸入範圍，然後點選掃描。',
                  ),
                ),
              ],
              if (_vm.recent.isNotEmpty) ...[
                const SizedBox(height: 18),
                SectionLabel(context.tr('Recent', '最近掃描')),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final item in _vm.recent.take(5))
                      SpringyTap(
                        onTap: _vm.scanning
                            ? null
                            : () {
                                FocusScope.of(context).unfocus();
                                _vm.applyCidr(item);
                              },
                        child: Pill(item, color: _accent),
                      ),
                  ],
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _sortSegment(
    BuildContext context,
    String label,
    SubnetHostSort value,
  ) {
    final p = context.palette;
    final selected = _vm.sort == value;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      child: Text(
        label,
        style: TextStyle(
          color: selected ? p.onPrimary : p.text,
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _HostCard extends StatelessWidget {
  final LanHost host;
  final String? gateway;
  final Color accent;
  final VoidCallback? onTap;

  const _HostCard({
    required this.host,
    required this.accent,
    this.gateway,
    this.onTap,
  });

  String? _probeLabel() {
    switch (host.probeMethod?.toLowerCase()) {
      case 'icmp':
        return 'ICMP';
      case 'tcp':
        return 'TCP';
      case 'arp':
        return 'ARP';
      default:
        return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final isGateway = host.isGateway || host.ip == gateway;
    final probe = _probeLabel();
    return AppCard(
      padding: const EdgeInsets.all(14),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(
                  host.isLocal
                      ? CupertinoIcons.phone
                      : isGateway
                      ? CupertinoIcons.wifi
                      : CupertinoIcons.desktopcomputer,
                  size: 18,
                  color: accent,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    MonoText(host.ip, size: 15, weight: FontWeight.w600),
                    const SizedBox(height: 2),
                    Text(
                      host.hostname ?? context.tr('No hostname', '無主機名稱'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: p.muted, fontSize: 11),
                    ),
                  ],
                ),
              ),
              if (onTap != null)
                Icon(CupertinoIcons.chevron_right, size: 16, color: p.muted),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (host.isLocal)
                Pill(context.tr('This device', '本機'), color: accent),
              if (isGateway) Pill(context.tr('Gateway', '閘道'), color: accent),
              if (probe != null) Pill(probe, color: p.primary),
              if (host.rttMs != null)
                Pill(fmtLatency(host.rttMs!), color: p.success),
              Pill(
                host.mac ?? context.tr('MAC unavailable', 'MAC 無法取得'),
                color: host.mac == null ? p.warning : p.muted,
              ),
              for (final port in host.openPorts.take(10))
                Pill(
                  serviceNameForPort(port).isEmpty
                      ? '$port'
                      : '$port · ${serviceNameForPort(port)}',
                  color: accent,
                ),
              if (host.openPorts.length > 10)
                Pill('+${host.openPorts.length - 10}', color: p.muted),
            ],
          ),
        ],
      ),
    );
  }
}
