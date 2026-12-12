import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../core/core_manager.dart';
import '../core/dns_check.dart';
import '../core/dns_ping.dart';
import '../core/kill_switch.dart';
import '../core/line_check.dart';
import '../core/link_parser.dart';
import '../core/net.dart';
import '../core/pac.dart';
import '../core/paths.dart';
import '../core/ping.dart';
import '../core/report.dart';
import '../core/screen_privacy.dart';
import '../core/rule_list.dart';
import '../core/service_client.dart';
import '../core/site_check.dart';
import '../core/speed_test.dart';
import '../core/singbox_config.dart';
import '../core/tray.dart';
import '../core/updates.dart';
import '../core/util.dart';
import '../core/windows.dart';
import '../core/xray_config.dart';
import '../models/app_rules.dart';
import '../models/routing.dart';
import '../models/server.dart';
import '../models/settings.dart';
import '../models/subscription.dart';
import '../version.dart';
import '../l10n/l10n.dart';
import 'settings_import.dart';

enum ConnStatus { disconnected, connecting, connected, disconnecting }

/// Вид всплывающего сообщения: от него зависят значок и время показа.
enum ToastKind { success, error, info, update }

class ToastMessage {
  ToastMessage(this.text, this.kind, [this.detail, this.undo]);
  final VoidCallback? undo;
  final String text;
  final ToastKind kind;

  /// Вторая строка мельче: подробность к заголовку.
  final String? detail;

  // Слова и русских, и английских сообщений (см. lib/l10n/en.dart: переводы держатся тех же слов).
  static final _error = RegExp(
      r'не удалось|ошибк|не найден|не действует|заблокирован|отказ|сначала |не файл|повреждён|'
      r'failed|could not|couldn.t|error|not found|blocked|refused|denied|first |corrupt|not a file',
      caseSensitive: false);
  static final _success = RegExp(r'обновлен|добавлен|сохранен|скопирован|загружен|последняя версия|'
      r'updated|added|saved|copied|loaded|latest version',
      caseSensitive: false);

  /// Сообщения программа пишет сама, поэтому вид узнаётся по словам: «не удалось», «ошибка» — сбой,
  /// «обновлена», «скопирован», «сохранено» — успех. Остальное — просто сведение.
  static ToastKind kindOf(String text) =>
      _error.hasMatch(text) ? ToastKind.error : (_success.hasMatch(text) ? ToastKind.success : ToastKind.info);
}

class NeedAdminException implements Exception {
  @override
  String toString() => tr('Для режима TUN нужны права администратора');
}

class AppState extends ChangeNotifier {
  AppSettings settings = AppSettings();

  // Временный режим: не записывается в настройки и не изменяет исходные данные.
  bool screenPrivacy = false;
  void toggleScreenPrivacy() {
    screenPrivacy = !screenPrivacy;
    if (screenPrivacy) unawaited(Tray.clearNotification());
    notifyListeners();
  }
  String screenText(String text) => screenPrivacy ? hideScreenAddresses(text) : text;
  final subscriptions = <Subscription>[];
  final servers = <ServerProfile>[];
  final routingProfiles = <RoutingProfile>[];
  AppRules appRules = AppRules();

  final log = LogBuffer();
  final stats = TrafficStats();

  /// Ход идущего замера в разделе «Проверка» (несколько раз в секунду): будит только этот раздел,
  /// а не всё окно со списками серверов.
  final checkPulse = Pulse();
  final _messages = StreamController<ToastMessage>.broadcast();
  Stream<ToastMessage> get messages => _messages.stream;

  late final CoreProcess _xray = CoreProcess('xray', log)
    ..onUnexpectedExit = _onCoreCrash
    ..intercept = _onXrayLine;

  /// Что означает каждый выход текущего конфига Xray: через VPN, напрямую, блокировка.
  final _routes = <String, ConnRoute>{};

  /// Строки журнала доступа Xray — это соединения программ: они идут в список «Подключения»,
  /// а не в общий журнал. Служебные (запросы DNS к самому ядру, статистика) пропускаются.
  bool _onXrayLine(String line) {
    // Ядро не всегда может узнать, какая программа открыла соединение (служебный трафик Windows),
    // и пишет об этом ошибкой на каждое такое соединение. Правилам это не мешает, а журнал забивает.
    // Сама строка в журнал не идёт, но такие соединения считаются и помечаются в «Соединениях»:
    // к ним не применилось правило по приложениям, и это может быть игра из списка «напрямую».
    if (line.contains('Unables to find local process name')) {
      // Первая такая строка за подключение остаётся в журнале как образец — с причиной от Windows.
      final first = (log.current?.unknownProcess ?? 0) == 0;
      _noteUnknownProcess(unknownProcessSource(line));
      return !first;
    }
    final c = ConnEntry.tryParse(line, _routes);
    if (c == null) {
      _watchFirewall('skipit-xray.exe', line);
      return false;
    }
    final failedAt = _unknownSources.remove(c.source);
    if (failedAt != null && DateTime.now().difference(failedAt) < const Duration(seconds: 3)) c.unknownProcess = true;
    // Идёт проверка сайта: запоминаем соединения по порту программы — среди них её собственные.
    if (_watchConns) {
      _siteCheckConns[c.source] = c;
    }
    // Запрос проверки DNS: запоминаем, каким путём ядро его отправило.
    if (c.inbound == XrayConfig.dnsCheckInTag) {
      _dnsCheckRoute = c.route;
      return true;
    }

    // Собственная проверка связи — не соединение программы.
    if (c.route != ConnRoute.dns && c.inbound != 'api' && c.inbound != XrayConfig.checkInTag) log.addConnection(c);
    return true;
  }
  late final CoreProcess _singbox = CoreProcess('sing-box', log)
    ..onUnexpectedExit = _onCoreCrash
    ..intercept = (line) {
      _watchFirewall('skipit-sing-box.exe', line);
      // Та же ситуация у sing-box (строка видна на уровне журнала info и подробнее).
      if (line.contains('failed to search process')) _noteUnknownProcess(null);
      return false;
    };

  /// Адреса программ, для которых ядро только что не узнало программу: следующая строка журнала
  /// доступа с тем же адресом — это то самое соединение.
  final _unknownSources = <String, DateTime>{};

  static final _address = RegExp(r'((?:\d{1,3}\.){3}\d{1,3}|\[[0-9a-fA-F:]+\]):(\d{1,5})');

  /// Локальный адрес программы из строки ядра «Unables to find local process name: …»;
  /// null — адреса в строке нет.
  static String? unknownProcessSource(String line) {
    final at = line.indexOf('Unables to find local process name');
    if (at < 0) return null;
    final m = _address.allMatches(line.substring(at)).lastOrNull;
    return m == null ? null : '${m.group(1)}:${m.group(2)}';
  }

  void _noteUnknownProcess(String? source) {
    if (source != null) {
      if (_unknownSources.length > 500) _unknownSources.clear();
      _unknownSources[source] = DateTime.now();
    }
    final n = log.addUnknownProcess();
    // В журнал — на 1-м, 10-м, 100-м… соединении: иначе строк было бы столько же, сколько соединений.
    if (appRules.mode != AppRoutingMode.off && const {1, 10, 100, 1000, 10000}.contains(n)) {
      log.add('app', tr('Ядро не узнало, какая программа открыла соединение (таких уже {0}). Правила по приложениям '
          'к ним не применились — какие это соединения, отмечено в «Логах» → «Соединения»', [n]));
    }
  }

  /// Так в журнале ядра выглядит запрет файрвола на выход в сеть (ошибки Windows 10013 и 10057) —
  /// по-английски и по-русски, как их печатает Windows.
  static final _firewallLine = RegExp(
      r'forbidden by its access permissions|socket is not connected|'
      r'запрещенным правами доступа|сокет не подключен',
      caseSensitive: false);

  static bool looksLikeFirewall(String line) => _firewallLine.hasMatch(line);

  /// Ядро, которому файрвол не даёт выйти в сеть (имя файла), и сколько раз это встретилось
  /// в журнале текущего подключения. Одна такая строка бывает случайной, несколько подряд — нет.
  String? _firewallCore;
  var _firewallHits = 0;

  void _watchFirewall(String exe, String line) {
    if (!looksLikeFirewall(line)) return;
    _firewallCore = exe;
    if (++_firewallHits == 3) {
      // Не ждём очередной проверки связи: если ядро и правда не выпускают, это видно сразу.
      _linkTimer?.cancel();
      unawaited(_checkLink());
    }
  }

  /// Файл ядра, который нужно разрешить в файрволе; null — признаков блокировки нет.
  /// Показывается, только когда связи через VPN действительно нет.
  String? get firewallBlockedCore => linkDown && _firewallHits >= 3 ? _firewallCore : null;

  Future<void> showCoreFile(String exe) =>
      Process.run(AppPaths.explorer, ['/select,${AppPaths.coreDir.path}\\$exe']);

  // --- Проверка связи через VPN ---

  /// Порт входа проверки связи в ядре (см. [XrayConfig.addCheckInbound]).
  int? _checkPort;

  // --- Проверка DNS-серверов подключения ---

  /// Вход проверки DNS в ядре (см. [XrayConfig.addDnsCheckInbound]) и раздел dns его конфига.
  int? _dnsCheckPort;
  String _dnsCheckPassword = '';
  Map<String, dynamic>? _dnsConfig;
  ConnRoute? _dnsCheckRoute;

  /// Проверка сайтов («Почему тормозит сайт?») — для раздела «Проверка».
  List<SiteReport> siteReports = [];
  bool checkingSite = false;

  /// Пока идёт проверка, соединения, прошедшие через ядро, запоминаются по порту, с которого они шли:
  /// так проверка узнаёт путь и выход каждого своего соединения.
  bool _watchConns = false;
  final _siteCheckConns = <String, ConnEntry>{};

  /// Своё соединение проверки в журнале ядра: шло с порта [port] и подходит под [match] — одного номера
  /// порта мало, с тем же номером за эти секунды могло пройти и чужое соединение.
  ConnEntry? _ownConn(int port, bool Function(ConnEntry) match) {
    for (final e in _siteCheckConns.entries) {
      if (e.key.endsWith(':$port') && match(e.value)) return e.value;
    }
    return null;
  }

  /// Идёт любая из проверок раздела «Проверка». Одновременно их запускать нельзя: они делят список
  /// соединений ядра, а замер скорости сам портит замер стабильности.
  bool get checking => checkingSite || checkingLine || checkingSpeed || checkingDns || udpPending.isNotEmpty;

  /// Когда и на каком сервере сделана каждая проверка.
  CheckStamp? siteStamp, lineStamp, speedStamp, dnsStamp;

  /// «Очистить» у проверки в разделе «Проверка»: её прошлый результат убирается (иначе он висел бы
  /// до перезапуска программы). У проверки UDP убираются и отметки в списке серверов.
  void clearCheck(CheckKind kind) {
    if (checking) return;
    switch (kind) {
      case CheckKind.site:
        siteReports = [];
        siteStamp = null;
      case CheckKind.line:
        lineReport = null;
        lineStamp = null;
      case CheckKind.speed:
        speedReport = null;
        speedStamp = null;
      case CheckKind.dns:
        dnsProbes = [];
        dnsStamp = null;
      case CheckKind.udp:
        for (final s in udpChecked) {
          s.udpMs = null;
        }
        udpChecked = const [];
        udpStamp = null;
    }
    notifyListeners();
  }
  CheckStamp _stampNow() => (
        at: DateTime.now(),
        server: SiteCheck.stampServer(
            log.current?.title ?? selectedServer?.name ?? '', [for (final s in servers) s.address]),
      );

  /// То ли ещё подключение, при котором проверку начали: после отключения или переподключения её
  /// замеры уже не про него, и проверка останавливается.
  bool Function() _sameConnection() {
    final since = connectedAt;
    return () => isConnected && connectedAt == since;
  }

  /// Адреса настоящих сетевых карт — для замеров мимо VPN; пусто, если маршрут Windows в адаптер не ведёт.
  Future<List<InternetAddress>> _pastVpnSources() async {
    final tunnel = WinSys.tunnelOnDefaultRoute();
    return tunnel == null ? const [] : Pinger.physicalSources([tunnel, ...WinSys.tunNames]);
  }

  /// Проверяет сайты [names] по очереди так, как к ним ходит браузер, — через локальный HTTP-порт ядра.
  Future<void> checkSites(List<SiteName> names) async {
    if (checking || !isConnected || names.isEmpty) return;
    siteReports = [for (final name in names) SiteReport(name.host, shown: name.shown)];
    siteStamp = _stampNow();
    final alive = _sameConnection();
    checkingSite = true;
    _watchConns = true;
    notifyListeners();
    try {
      final sources = await _pastVpnSources();
      for (final report in siteReports) {
        if (!alive()) {
          report
            ..stopped = true
            ..done = true;
          continue;
        }
        _siteCheckConns.clear();
        await SiteCheck.run(report,
            port: (_session ?? settings).httpPort,
            auth: Net.proxyAuth,
            checkPort: _checkPort,
            checkHost: XrayConfig.checkHost,
            // Сравнение адресов идёт мимо VPN — при Kill Switch его нет.
            ownTun: WinSys.ownTunActive() && !killSwitchOn,
            sources: sources,
            keepGoing: alive,
            // Свои соединения идут с этого компьютера на HTTP-порт ядра — к самому сайту или к проверочному адресу.
            connOf: (localPort) => _ownConn(
                localPort,
                (c) =>
                    c.network == 'tcp' &&
                    c.source.startsWith('127.0.0.1:') &&
                    (c.host == report.host || c.host == XrayConfig.checkHost)));
        log.add('app', tr('Проверка сайта {0}: {1}', [report.shown, report.summary]));
        notifyListeners();
      }
    } finally {
      _watchConns = false;
      checkingSite = false;
      notifyListeners();
    }
  }

  /// Стабильность связи — для раздела «Проверка».
  LineReport? lineReport;
  bool checkingLine = false;

  /// Шлёт поток пробных пакетов через VPN и мимо него и смотрит на потери и разброс времени ответа.
  Future<void> checkLine() async {
    if (checking || !isConnected) return;
    final report = lineReport = LineReport();
    lineStamp = _stampNow();
    checkingLine = true;
    _watchConns = true;
    _siteCheckConns.clear();
    notifyListeners();
    int? vpnPort;
    try {
      final viaVpn = WinSys.ownTunActive();
      final source = (await _pastVpnSources()).where((a) => a.type == InternetAddressType.IPv4).firstOrNull;
      if (!viaVpn) report.vpnSkipped = tr('в этом режиме нет адаптера VPN — такие пакеты через VPN не идут');
      // При Kill Switch всё, что идёт мимо VPN, закрыто — такой замер показал бы только потери.
      final pastVpn = viaVpn && source != null && !killSwitchOn;
      if (viaVpn && killSwitchOn) report.directSkipped = tr('включён Kill Switch — напрямую пакеты не выпускаются');
      if (viaVpn && source == null) report.directSkipped = tr('не нашлось сетевой карты, кроме адаптера VPN');
      final server = (await InternetAddress.lookup(LineCheck.host, type: InternetAddressType.IPv4)
              .timeout(const Duration(seconds: 4)))
          .first;
      await LineCheck.run(report,
          server: server,
          viaVpn: viaVpn,
          // Без адаптера обычный маршрут и есть путь мимо VPN.
          source: viaVpn ? (pastVpn ? source : null) : InternetAddress.anyIPv4,
          onStart: (port) => vpnPort = port,
          onTick: checkPulse.fire,
          keepGoing: _sameConnection());
      // Проверочный адрес по правилам мог уйти напрямую — тогда «через VPN» измерено не было.
      final own = vpnPort == null ? null : _ownConn(vpnPort!, (c) => c.network == 'udp' && c.port == LineCheck.port);
      if (own?.route == ConnRoute.direct) {
        report
          ..vpn = LinePath()
          ..vpnSkipped = tr('по правилам маршрутизации проверочный адрес идёт напрямую');
      }
      log.add('app', report.copyText.split('\n').first);
    } catch (e) {
      report
        ..error = tr('Не удалось начать замер: {0}', [describeNetError(e)])
        ..done = true;
    } finally {
      _watchConns = false;
      checkingLine = false;
      notifyListeners();
    }
  }

  /// Замер скорости — для раздела «Проверка».
  SpeedReport? speedReport;
  bool checkingSpeed = false;

  /// Качает проверочный файл через VPN и мимо него и сравнивает скорость.
  Future<void> checkSpeed() async {
    final port = _checkPort;
    if (checking || !isConnected || port == null) return;
    speedStamp = _stampNow();
    final alive = _sameConnection();
    final report = speedReport = SpeedReport()
      ..stage = tr('через VPN…')
      ..running = 0;
    checkingSpeed = true;
    notifyListeners();
    // Скорость по ходу замера — для столбиков и полоски времени в окне.
    SpeedProgress live(List<double> samples) => (mbit, done) {
          samples.add(mbit);
          report.progress = done;
          checkPulse.fire();
        };
    // Одна попытка на одном сервере: подпись у кнопки говорит, что происходит (соединение, переход на
    // запасной сервер, скачивание), — иначе 8 секунд ожидания молчащего сервера выглядят как зависание.
    String? silent;
    Future<SpeedResult> attempt(
        SpeedServer server, List<double> samples, Future<SpeedResult> Function(SpeedProgress) run) async {
      samples.clear();
      report.step = silent == null
          ? tr('соединяюсь с {0} — ждём ответа до {1} с', [server.host, SpeedTest.timeoutSeconds])
          : tr('{0} не ответил — пробую {1}…', [silent, server.host]);
      notifyListeners();
      final show = live(samples);
      var started = false;
      final result = await run((mbit, done) {
        if (!started) {
          started = true;
          report.step = tr('качаю файл с {0}…', [server.host]);
          notifyListeners();
        }
        show(mbit, done);
      });
      silent = result.unreachable ? server.host : null;
      return result;
    }

    try {
      // Сервер не ответил — следующий из списка; столбики прошлой попытки убираются.
      final vpn = await SpeedTest.firstReachable(
          SpeedTest.servers,
          (server) => attempt(server, report.vpnSamples,
              (onProgress) => SpeedTest.viaVpn(server, port: port, onProgress: onProgress, keepGoing: alive)),
          alive);
      silent = null;
      report
        ..vpnMbit = vpn.mbit
        ..vpnError = vpn.error
        ..vpnHost = vpn.unreachable ? null : vpn.host
        ..stage = tr('напрямую…')
        ..step = ''
        ..running = 1
        ..progress = 0;
      notifyListeners();
      if (!alive()) {
        report.directError = tr('замер прерван: VPN отключился или переподключился');
      } else if (killSwitchOn) {
        report.directError = tr('включён Kill Switch — напрямую программа ничего не отправляет');
      } else {
        final tunnel = WinSys.tunnelOnDefaultRoute();
        final source = (await _pastVpnSources()).where((a) => a.type == InternetAddressType.IPv4).firstOrNull;
        if (tunnel != null && source == null) {
          report.directError = tr('не нашлось сетевой карты, кроме адаптера VPN');
        } else {
          // Сначала тот же сервер, что и через VPN: тогда разница скоростей — это сам VPN.
          final order = [
            ...SpeedTest.servers.where((s) => s.host == report.vpnHost),
            ...SpeedTest.servers.where((s) => s.host != report.vpnHost),
          ];
          final direct = await SpeedTest.firstReachable(
              order,
              (server) => attempt(server, report.directSamples, (onProgress) async {
                    final InternetAddress address;
                    try {
                      address = (await InternetAddress.lookup(server.host, type: InternetAddressType.IPv4)
                              .timeout(const Duration(seconds: 4)))
                          .first;
                    } catch (e) {
                      return (mbit: null, error: describeNetError(e), unreachable: true, host: server.host);
                    }
                    return SpeedTest.direct(server, address, source, onProgress: onProgress, keepGoing: alive);
                  }),
              alive);
          report
            ..directMbit = direct.mbit
            ..directError = direct.error
            ..directHost = direct.unreachable ? null : direct.host;
        }
      }
      log.add('app', report.copyText.split('\n').first);
    } finally {
      // Замер, оборвавшийся по простою, оставляет в конце нулевые отсчёты — в столбиках им не место.
      for (final samples in [report.vpnSamples, report.directSamples]) {
        while (samples.isNotEmpty && samples.last < 0.5) {
          samples.removeLast();
        }
      }
      report
        ..running = null
        ..step = ''
        ..done = true;
      checkingSpeed = false;
      notifyListeners();
    }
  }

  /// Результаты последней проверки — для блока «DNS» на странице «Маршрутизация».
  List<DnsProbe> dnsProbes = [];
  bool checkingDns = false;

  /// Спрашивает по очереди каждый DNS-сервер подключения: за сколько отвечает и каким путём идёт запрос.
  Future<void> checkDns() async {
    final port = _dnsCheckPort, config = _dnsConfig;
    if (checking || !isConnected || port == null || config == null) return;
    checkingDns = true;
    dnsStamp = _stampNow();
    final alive = _sameConnection();
    dnsProbes = DnsCheck.servers(config, service: XrayConfig.bootstrapAddresses(_session ?? settings).toSet());
    notifyListeners();
    try {
      // Пока маршрут Windows ведёт в адаптер VPN, к серверам «напрямую» нужно идти через настоящую карту.
      final tunnel = WinSys.tunnelOnDefaultRoute();
      final nic = tunnel == null ? null : await DnsCheck.physicalNic([tunnel, ...WinSys.tunNames]);
      final sources =
          tunnel == null ? const <InternetAddress>[] : await Pinger.physicalSources([tunnel, ...WinSys.tunNames]);
      for (final probe in dnsProbes) {
        if (!alive()) {
          probe
            ..error = tr('проверка прервана: VPN отключился или переподключился')
            ..done = true;
          continue;
        }
        _dnsCheckRoute = null;
        // Расстояние до названных адресов меряется только у сервера, к которому запросы идут напрямую:
        // сервер через VPN называет адреса, близкие к VPN-серверу, и для сайтов через VPN это правильно.
        // При Kill Switch мимо VPN программа сама ничего не отправляет — тогда не меряется вовсе.
        await DnsCheck.run(probe,
            checkPort: port,
            password: _dnsCheckPassword,
            nic: nic,
            sources: sources,
            measureReach: () => !killSwitchOn && (probe.local || _dnsCheckRoute == ConnRoute.direct));
        // Строка журнала ядра о том, куда ушёл запрос, приходит чуть позже ответа.
        await Future.delayed(const Duration(milliseconds: 200));
        probe.route = _dnsCheckRoute;
        log.add('app', tr('Проверка DNS: {0} — {1}, {2}'
            '{3}', [probe.label, probe.path, probe.result, probe.reachMs == null ? '' : tr(', до названных адресов напрямую {0} мс', [probe.reachMs])]));
        notifyListeners();
      }
      DnsCheck.compare(dnsProbes);
      for (final probe in dnsProbes.where((p) => p.far)) {
        log.add('app', tr('Проверка DNS: адреса от {0} заметно дальше, чем от {1} — '
            '{2} мс против {3} мс напрямую', [probe.label, probe.nearerLabel, probe.reachMs, probe.nearerMs]));
      }
    } finally {
      checkingDns = false;
      notifyListeners();
    }
  }
  Timer? _linkTimer;
  var _linkFails = 0;

  /// Когда связь через сервер пропала (первая неудачная проверка подряд); null — связь есть.
  DateTime? _linkDownSince;

  /// Когда подключение в последний раз перезапускалось из-за «Нет связи» (см. [_healIfStuck]).
  DateTime? _lastHeal;
  var _healing = false;

  /// За эту пропажу связи уже записали, почему подключение не перезапускается.
  var _healSkipNoted = false;

  /// Страна, из которой сайты видят этот компьютер через VPN (код `fi`); null — ещё не узнали.
  String? exitCountry;

  /// Внешний IP — адрес, с которого сайты видят этот компьютер через VPN; null — ещё не узнали.
  String? exitIp;

  /// VPN числится подключённым, но запросы через сервер не проходят (две проверки подряд).
  /// С признаками блокировки файрволом хватает и одной неудачной проверки.
  bool get linkDown => isConnected && (_linkFails >= 2 || (_linkFails >= 1 && _firewallHits >= 3));

  @visibleForTesting
  set linkFailsForTest(int value) => _linkFails = value;

  @visibleForTesting
  Future<({String? country, String? ip})> Function(String, int) readExitInfo = Net.exitInfo;

  @visibleForTesting
  void startLinkCheckForTest(int port) {
    _stopLinkCheck();
    _checkPort = port;
    status = ConnStatus.connected;
    _startLinkCheck();
  }

  @visibleForTesting
  Future<void> checkLinkForTest() => _checkLink();

  int _linkEpoch = 0;

  void _startLinkCheck() {
    ++_linkEpoch;
    _linkTimer?.cancel();
    _linkFails = 0;
    exitCountry = null;
    exitIp = null;
    _linkTimer = Timer(const Duration(seconds: 1), _checkLink);
    _linkDownSince = null;
    _healSkipNoted = false;
    // Смена сети до этого подключения к нему уже не относится.
    _netChangedAt = null;
    _linkRecheck = false;
  }

  void _stopLinkCheck() {
    ++_linkEpoch;
    _linkTimer?.cancel();
    _linkTimer = null;
    _checkPort = null;
    _linkFails = 0;
    _linkDownSince = null;
    exitCountry = null;
    exitIp = null;
    _firewallCore = null;
    _firewallHits = 0;
    _netChangedAt = null;
    _linkRecheck = false;
  }

  /// Идёт проверка связи; [_linkRecheck] — пока она шла, попросили ещё одну (сменилась сеть).
  var _linkChecking = false;
  var _linkRecheck = false;

  /// Проверки связи идут по одной: две одновременные засчитали бы одну пропажу связи за две неудачи.
  /// Если проверку просят, пока идёт прежняя (сменилась сеть), новая начнётся сразу после неё: прежняя
  /// могла начаться ещё до смены сети.
  Future<void> _checkLink() async {
    if (_stopping) return;
    if (_linkChecking) {
      _linkRecheck = true;
      return;
    }
    _linkChecking = true;
    try {
      await _checkLinkOnce();
    } finally {
      _linkChecking = false;
    }
    if (!_stopping && _linkRecheck) {
      _linkRecheck = false;
      _linkTimer?.cancel();
      unawaited(_checkLink());
    }
  }

  Future<void> _checkLinkOnce() async {
    final epoch = _linkEpoch;
    final port = _checkPort;
    if (_stopping || port == null || status != ConnStatus.connected) return;
    ({String? country, String? ip})? exit;
    var ok = true;
    try {
      exit = await readExitInfo(XrayConfig.checkHost, port);
    } catch (_) {
      ok = false;
    }
    // Пока шёл запрос, подключение могло смениться — его результат уже не про текущее.
    if (_stopping || epoch != _linkEpoch || port != _checkPort || status != ConnStatus.connected) return;
    final wasDown = linkDown;
    if (ok) {
      _linkFails = 0;
      _linkDownSince = null;
      _healSkipNoted = false;
      if (exit?.country != null) exitCountry = exit!.country;
      if (exit?.ip != null) exitIp = exit!.ip;
      if (wasDown) {
        log.add('app', tr('Связь через VPN восстановилась'));
        _notify(tr('Связь через VPN восстановилась'), 'ok');
      }
    } else {
      _linkFails++;
      _linkDownSince ??= DateTime.now();
      if (!wasDown && linkDown) {
        log.add('app', tr('Ошибка: VPN подключён, но связи через сервер нет'));
        _notify(tr('VPN подключён, но связи через сервер нет'), 'warn');
      }
    }
    notifyListeners();
    // После неудачи перепроверяем быстрее: и чтобы не тревожить зря, и чтобы скорее снять тревогу.
    _linkTimer?.cancel();
    _linkTimer = Timer(Duration(seconds: ok ? 15 : 3), _checkLink);
    if (!ok) unawaited(_healIfStuck());
  }

  /// Когда компьютер в последний раз проснулся или сменилась сеть (сообщает оболочка на C++); null — не было.
  DateTime? _netChangedAt;

  /// Компьютер проснулся или сменилась сеть (Wi-Fi, кабель, новый адрес): соединение ядра с сервером, скорее
  /// всего, оборвалось. Связь проверяем сразу, не дожидаясь очередной проверки, а если её нет — перезапускаем
  /// подключение без обычных 20 с ожидания. Первые 15 с после подключения не считаются: сеть тогда меняет
  /// сам адаптер VPN.
  void onNetworkChanged({required bool resume}) {
    Pinger.forgetSources();
    final since = connectedAt;
    if (!isConnected || since == null || DateTime.now().difference(since) < const Duration(seconds: 15)) return;
    _netChangedAt = DateTime.now();
    if (resume) log.add('app', tr('Компьютер проснулся — проверяю связь через VPN'));
    _linkTimer?.cancel();
    unawaited(_checkLink());
  }

  /// Сколько связи через сервер нет, прежде чем подключение перезапускается само.
  static const healAfter = Duration(seconds: 20);

  /// Перезапускать ли подключение из-за «Нет связи»: связи нет дольше [healAfter] (или меньше минуты назад
  /// компьютер проснулся либо сменилась сеть — [netChangedAt]), и с прошлого такого перезапуска прошло
  /// не меньше 5 минут (если он не помог, повторы лишь дёргали бы сеть).
  static bool shouldHeal(
          {required DateTime downSince, required DateTime now, DateTime? lastHeal, DateTime? netChangedAt}) =>
      (now.difference(downSince) >= healAfter ||
          (netChangedAt != null && now.difference(netChangedAt) <= const Duration(minutes: 1))) &&
      (lastHeal == null || now.difference(lastHeal) >= const Duration(minutes: 5));

  /// Ядро живо, но связи через сервер нет, а напрямую интернет есть: соединение ядра с сервером зависло
  /// (обрыв у провайдера, долгий простой, смена адреса). Как и при падении ядра, подключение перезапускается
  /// на том же сервере, а в паузе обновляется его подписка: провайдер мог сменить адрес или ключи сервера.
  /// Если интернета нет и напрямую, перезапуск не поможет — ждём.
  Future<void> _healIfStuck() async {
    final since = _linkDownSince;
    if (_stopping || !settings.autoReconnect || _healing || since == null || !isConnected) return;
    if (!shouldHeal(downSince: since, now: DateTime.now(), lastHeal: _lastHeal, netChangedAt: _netChangedAt)) {
      return;
    }
    _healing = true;
    try {
      // Обе проверки сразу: при зависшем ядре вторая ждёт своего срока, и по очереди перезапуск
      // откладывался бы ещё на десяток секунд.
      final epoch = _linkEpoch;
      final port = _checkPort;
      final viaVpnFuture = port == null ? Future.value(false) : Net.reachable(XrayConfig.checkUrl2, port);
      final direct = await _directInternet();
      final viaVpn = await viaVpnFuture;
      // Пока проверяли, связь могла вернуться, а подключение — смениться.
      if (_stopping || epoch != _linkEpoch || !isConnected || _linkDownSince != since) return;
      if (!direct) {
        if (!_healSkipNoted) {
          _healSkipNoted = true;
          log.add('app', tr('Связи нет и напрямую: пропал сам интернет, перезапуск VPN не поможет — жду, когда он вернётся'));
        }
        return;
      }
      // Не отвечает только сайт проверки (например, выход сервера не пускает к Cloudflare), а через VPN
      // всё идёт — рабочее подключение не трогаем.
      if (viaVpn) {
        // Следующая такая проверка — не раньше чем через 5 минут, а не на каждой неудачной проверке связи.
        _lastHeal = DateTime.now();
        if (!_healSkipNoted) {
          _healSkipNoted = true;
          log.add('app', tr('Сайт проверки связи не отвечает, но другой сайт через VPN открывается — подключение не перезапускаю'));
        }
        return;
      }
      _lastHeal = DateTime.now();
      log.add('app', tr('Предупреждение: связи через сервер нет {0} с, '
          'а напрямую интернет есть — перезапускаю подключение', [DateTime.now().difference(since).inSeconds]));
      // Kill Switch на время перезапуска не снимается — мимо VPN ничего не уходит.
      await disconnect(keepError: true, hold: true, hung: true);
      if (_stopping) return;
      final token = ++_crashRetry;
      // С Kill Switch подписку в паузе не обновляем: он не выпускает запросы DNS мимо VPN, и обновление
      // просто ждало бы своего срока, продлевая время без интернета.
      if (!KillSwitch.active) await _refreshSelectedSubscription();
      // Пока обновлялась подписка, человек мог сам подключиться или открыть интернет без VPN.
      if (_stopping || token != _crashRetry || isBusy || isConnected) return;
      await connect();
      _notify(isConnected ? tr('Связи через сервер не было — VPN переподключён') : tr('Не удалось переподключиться. {0}', [_withoutVpn]),
          isConnected ? 'ok' : 'error');
    } finally {
      _healing = false;
    }
  }

  /// Тихо обновляет подписку выбранного сервера перед переподключением (не дольше 15 с). Не ответила — ничего:
  /// подключаемся с тем, что есть.
  Future<void> _refreshSelectedSubscription() async {
    final server = selectedServer;
    final sub = subscriptions.where((s) => s.id == server?.subscriptionId).firstOrNull;
    // Только подписки по https: мимо VPN ссылка с ключом по http ушла бы интернет-провайдеру открытым текстом.
    if (server == null || sub == null || directSubscriptionHost(sub.url) == null) return;
    final before = server.link;
    try {
      await updateSubscription(sub, silent: true).timeout(const Duration(seconds: 15));
    } catch (_) {}
    final after = selectedServer;
    if (after != null && after.id == server.id && after.link != before) {
      log.add('app', tr('Данные сервера в подписке изменились — подключаюсь с новыми'));
    }
  }

  /// Есть ли интернет мимо VPN: TCP-соединение с 1.1.1.1 или 8.8.8.8 (порт 443) через настоящую сетевую карту.
  /// По адресам, без поиска имён: пока VPN завис, DNS через адаптер тоже может не работать. Kill Switch
  /// такие соединения самой программы пропускает.
  Future<bool> _directInternet() async {
    final sources = await _pastVpnSources();
    final from = sources.isEmpty
        ? const <InternetAddress?>[null]
        : [for (final s in sources) if (s.type == InternetAddressType.IPv4) s];
    for (final ip in ['1.1.1.1', '8.8.8.8']) {
      for (final source in from) {
        try {
          final socket = await Socket.connect(InternetAddress(ip), 443,
              sourceAddress: source, timeout: const Duration(seconds: 3));
          socket.destroy();
          return true;
        } catch (_) {}
      }
    }
    return false;
  }

  ConnStatus status = ConnStatus.disconnected;

  /// Открытый раздел меню — живёт здесь, чтобы пережить перестройку окна при смене темы.
  int pageIndex = 0;

  /// Разделы меню по порядку: главная, серверы, маршрутизация, проверка, логи, настройки.
  static const routingPage = 2;
  static const checkPage = 3;
  static const logsPage = 4;
  static const settingsPage = 5;

  void openPage(int index) {
    pageIndex = index;
    notifyListeners();
  }

  /// Сколько раз уже открытый раздел выбрали в меню ещё раз: «Настройки» по этому возвращаются к плиткам.
  int pageReselected = 0;

  /// Нажатие на раздел в меню (боковом или верхнем).
  void selectPage(int index) {
    if (index == pageIndex) pageReselected++;
    openPage(index);
  }

  /// Какая маршрутизация сейчас действует — коротко, для главной.
  /// У серверов с JSON-конфигом провайдера работают его правила, а правила выбранного профиля — вместе с ними.
  /// [sites] — правила для сайтов и IP, [apps] — правила по программам (null, если их нет
  /// или режим подключения их не применяет).
  ({String sites, String? apps}) get routingSummary {
    final server = selectedServer;
    final sites = server == null || XrayConfig.providerConfig(server) == null
        ? selectedRouting.name
        : XrayConfig.hasOwnRules(selectedRouting)
            ? tr('Правила провайдера + {0}', [selectedRouting.name])
            : tr('Правила провайдера');
    final count = appRules.enabledMatches.length;
    final apps = !usesTun
        ? null
        : switch (appRules.mode) {
            AppRoutingMode.off => null,
            AppRoutingMode.allExcept => count == 0 ? null : tr('Программ напрямую, мимо VPN: {0}', [count]),
            AppRoutingMode.onlySelected => tr('Через VPN только выбранные программы: {0}', [count]),
          };
    return (sites: sites, apps: apps);
  }
  String? lastError;
  DateTime? connectedAt;
  bool pinging = false;
  final updatingSubs = <String>{};
  bool autostart = false;
  final isAdmin = WinSys.isAdmin();

  /// Ответ службы SkipIt при запуске («skipit-service 1») или null — службы нет или она не отвечает.
  /// Проверяется при запуске и перед каждым подключением без прав администратора.
  String? serviceVersion;

  Timer? _statsTimer;

  /// Запрос счётчиков трафика у ядер текущего подключения.
  Future<void> Function({bool xray})? _pollStats;

  /// Окно на экране (не свёрнуто и не спрятано в трей). Пока его не видно, счётчики трафика
  /// у ядра Xray не запрашиваются.
  bool get windowVisible => _windowVisible;
  bool _windowVisible = true;

  set windowVisible(bool value) {
    if (_windowVisible == value) return;
    _windowVisible = value;
    // Окно открыли — цифры обновляются сразу, а не через секунду.
    if (!_stopping && value && status == ConnStatus.connected) {
      unawaited(_pollStats?.call().then((_) => notifyListeners()));
    }
  }
  Timer? _subsTimer, _updateTimer, _startupUpdateTimer, _geoRefreshTimer;
  Timer? _saveTimer;
  final _crashTimes = <DateTime>[];

  // ---------------------------------------------------------------------------
  // Загрузка / сохранение
  // ---------------------------------------------------------------------------

  /// Читает сохранённые настройки и подписки. Вызывается до показа окна: по настройкам решается,
  /// нужно ли сначала перезапуститься с правами администратора.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    await _load();
  }

  bool _loaded = false;

  /// Настройка «Запускать от имени администратора» включена, а прав нет — нужно перезапуститься.
  /// После отказа в окне Windows (ключ --no-elevate) повторно не спрашиваем.
  bool needsElevation(List<String> args) =>
      settings.runAsAdmin && !isAdmin && !args.contains('--elevated') && !args.contains('--no-elevate');

  Future<void> init(List<String> args) async {
    unawaited(log.open(AppPaths.logDir));
    KillSwitch.onLog = (text) => log.add('app', text);
    await load();
    if (_stopping) return;
    if (protectedUnreadable) {
      lastError = tr('Сохранённые подписки зашифрованы для другой учётной записи Windows и не читаются. '
          'Добавьте подписки заново или загрузите файл экспорта: Настройки → Программа → Импорт.');
    }
    // Окно должно узнать о данных сразу, даже если дальше что-то пойдёт не так.
    notifyListeners();

    // Каждый шаг запуска изолирован: сбой одного не должен оставлять окно пустым.
    Future<void> step(String name, Future<void> Function() f) async {
      try {
        if (_stopping) return;
        await f();
      } catch (e) {
        if (!_stopping) log.add('app', tr('Сбой при запуске ({0}): {1}', [name, e]));
      }
    }

    await step(tr('восстановление'), _recoverAfterCrash);
    // Установщик прошлого обновления больше не нужен.
    await step(tr('уборка обновлений'), () async {
      final dir = Directory('${File(AppPaths.exe).parent.path}\\update');
      if (dir.existsSync()) await dir.delete(recursive: true);
    });
    await step(tr('ссылки skipit://'), WinSys.registerUrlScheme);
    await step(tr('автозапуск'), () async => autostart = await WinSys.isAutostartEnabled());
    unawaited(step(tr('версии ядер'), detectCoreVersions));
    unawaited(step(tr('служба'), () async {
      final version = await ServiceClient.hello();
      if (_stopping) return;
      serviceVersion = version;
      log.add('app', serviceVersion == null ? tr('Служба SkipIt не отвечает') : tr('Служба SkipIt на месте: {0}', [serviceVersion]));
      notifyListeners();
    }));
    // Тихая проверка обновлений через несколько секунд после запуска и потом раз в шесть часов:
    // программу держат открытой сутками, и без повтора о новой версии узнавали бы только после перезапуска.
    if (_stopping) return;
    _startupUpdateTimer = Timer(const Duration(seconds: 8), () => step(tr('обновления'), () => checkUpdates(silent: true)));
    _updateTimer = Timer.periodic(const Duration(hours: 6), (_) {
      if (!downloadingAppUpdate) checkUpdates(silent: true);
      unawaited(_refreshOldGeoFiles());
      unawaited(_refreshOldRuleLists());
    });
    notifyListeners();

    // Раз в минуту смотрим, не пора ли обновить подписки (проверка дешёвая — сравнение времени).
    _subsTimer = Timer.periodic(const Duration(minutes: 1), (_) => _updateDueSubscriptions());

    await handleArgs(args);
    if (_stopping) return;
    // «Подключаться при запуске» — только при автозапуске с Windows. Раньше сюда же попадал перезапуск
    // с правами администратора (--elevated), и программа подключалась и при ручном открытии.
    final wantConnect = args.contains('--connect') || (settings.connectOnStart && args.contains('--autostart'));
    if (wantConnect && selectedServer != null) {
      // Подписки обновляем после подключения, а не одновременно с ним: запросы, начатые напрямую,
      // оборвались бы на полпути, когда трафик уходит в адаптер (а Kill Switch их просто не выпустит).
      unawaited(() async {
        try {
          await connect();
        } catch (_) {
          // Нет прав администратора — об этом уже написано в журнале и на главной.
        }
        if (settings.updateSubsOnStart) await updateSubscriptionsOnStart();
      }());
    } else if (settings.updateSubsOnStart) {
      unawaited(updateSubscriptionsOnStart());
    }
  }

  /// true — файл данных есть, но прочитать его не удалось. Тогда ничего не сохраняем,
  /// чтобы не затереть подписки пустым состоянием.
  bool _stateUnreadable = false;

  /// Читает файл, переживая кратковременные блокировки (антивирус, выходящая копия программы).
  static Future<String> _readWithRetry(File file) async {
    for (var attempt = 1;; attempt++) {
      try {
        return await file.readAsString();
      } on FileSystemException {
        if (attempt >= 15) rethrow;
        await Future.delayed(const Duration(milliseconds: 200));
      }
    }
  }

  Future<void> _load() async {
    final file = File(AppPaths.stateFile);
    if (file.existsSync()) {
      String text;
      try {
        text = await _readWithRetry(file);
      } catch (e) {
        _stateUnreadable = true;
        log.add('app', tr('Файл данных занят или недоступен, сохранение отключено до перезапуска: {0}', [e]));
        text = '';
      }
      if (text.isNotEmpty) try {
        final j = jsonDecode(text) as Map<String, dynamic>;
        _applyData(j, secret: await _readSecret(j, file));
      } catch (e) {
        // Файл повреждён: откладываем копию и продолжаем с чистого листа.
        log.add('app', tr('Не удалось разобрать файл данных, копия сохранена как state.json.broken: {0}', [e]));
        try {
          await file.copy('${file.path}.broken');
        } catch (_) {}
      }
    }
    // Язык — до первых строк журнала, и при первом запуске (файла ещё нет) тоже: тогда он берётся по Windows.
    // При импорте и сбросе настроек язык не трогаем здесь: его меняет окно (main.dart), перестраиваясь целиком.
    lang = resolveLang(settings.language);
    routingProfiles.removeWhere((r) => RoutingProfile.legacyPresetIds.contains(r.id));
    if (!routingProfiles.any((r) => r.id == RoutingProfile.globalPresetId)) {
      routingProfiles.insert(0, RoutingProfile.global());
    }
    if (!routingProfiles.any((r) => r.id == settings.selectedRoutingId)) {
      settings.selectedRoutingId = RoutingProfile.globalPresetId;
    }
  }

  /// Раскладывает прочитанные данные по спискам. Подписки и серверы берутся из [secret]:
  /// в файле они зашифрованы, в старом файле и в файле экспорта лежат открыто рядом с настройками.
  void _applyData(Map<String, dynamic> j, {required Map<String, dynamic> secret}) {
    settings = AppSettings.fromJson(j['settings'] as Map<String, dynamic>? ?? const {});
    subscriptions.addAll(((secret['subscriptions'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(Subscription.fromJson));
    servers.addAll(
        ((secret['servers'] as List?) ?? const []).whereType<Map<String, dynamic>>().map(ServerProfile.fromJson));
    routingProfiles.addAll(
        ((j['routing'] as List?) ?? const []).whereType<Map<String, dynamic>>().map(RoutingProfile.fromJson));
    appRules = AppRules.fromJson(j['apps'] as Map<String, dynamic>? ?? const {});
  }

  /// Подписки и серверы хранятся зашифрованными ключом учётной записи Windows (поле `protected`):
  /// файл, скопированный на другой компьютер или открытый другим пользователем, их не выдаст.
  /// Старый файл без шифрования читается как есть и шифруется при первом сохранении.
  Future<Map<String, dynamic>> _readSecret(Map<String, dynamic> j, File file) async {
    final blob = j['protected'];
    if (blob is! String) return j;
    final plain = WinSys.unprotect(base64Decode(blob));
    if (plain != null) return jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
    // Чужой ключ: файл принесли с другого компьютера или из-под другой учётной записи.
    // Зашифрованную часть откладываем — вдруг её ещё откроют там, где она была создана.
    protectedUnreadable = true;
    log.add('app', tr('Ошибка: подписки в файле данных зашифрованы для другой учётной записи Windows и не читаются. '
        'Копия сохранена как state.json.locked'));
    try {
      final locked = File('${file.path}.locked');
      if (!locked.existsSync()) await file.copy(locked.path);
    } catch (_) {}
    return const {};
  }

  /// Конфиг ядра на диск не пишется: в нём адреса и ключи серверов. Исключение — тестовая копия
  /// разработчика: ей файл нужен для разбора неполадок. Файл, оставшийся от прежних версий, удаляется.
  static Future<void> _debugCopy(String path, String text) async {
    try {
      final file = File(path);
      if (AppPaths.isDev) {
        await file.writeAsString(text);
      } else if (file.existsSync()) {
        await file.delete();
      }
    } catch (_) {}
  }

  /// Подписки из файла данных прочитать не удалось: они зашифрованы не для этой учётной записи.
  /// Окно предлагает импортировать файл экспорта.
  bool protectedUnreadable = false;

  @visibleForTesting
  Uint8List? Function(Uint8List) protectState = WinSys.protect;

  Map<String, dynamic> _dataForFile() => {
        'settings': settings.toJson(),
        'subscriptions': subscriptions.map((e) => e.toJson()).toList(),
        'servers': servers.map((e) => e.toJson()).toList(),
        'routing': routingProfiles.map((e) => e.toJson()).toList(),
        'apps': appRules.toJson(),
      };

  /// Сохраняет все настройки, подписки и серверы в файл в папке [dir] — открытым текстом, чтобы его
  /// можно было перенести на другой компьютер. Возвращает путь к файлу.
  Future<String> exportData(String dir) async {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final path = tr('{0}\\{1} — настройки {2}-{3}-{4}.json', [dir, AppPaths.appName, now.year, two(now.month), two(now.day)]);
    final data = _dataForFile();
    // Состояние текущего подключения в перенос не идёт.
    (data['settings'] as Map<String, dynamic>)
      ..['systemProxyActive'] = false
      ..remove('previousProxy')
      ..remove('lastXrayPid')
      ..remove('lastSingboxPid');
    await File(path).writeAsString(const JsonEncoder.withIndent('  ').convert({'skipitExport': 1, ...data}), flush: true);
    log.add('app', tr('Настройки сохранены в файл экспорта'));
    return path;
  }

  /// Конфиги, с которыми ядра запускались в последний раз, и сведения о том подключении — только в
  /// памяти, для отчёта.
  Map<String, dynamic>? _reportXray, _reportSingbox;
  Map<String, Object?>? _reportConn;

  /// Что в отчёте сказано о сервере и правилах: при подключённом VPN — те, с которыми он подключался.
  Map<String, Object?> _connFacts(ServerProfile? server, RoutingProfile routing) => {
        tr('Сервер'): server == null
            ? tr('не выбран')
            : XrayConfig.providerConfig(server) != null
                ? tr('конфиг провайдера')
                : server.protocolLabel,
        tr('Свои правила'): XrayConfig.hasOwnRules(routing) ? tr('есть') : tr('нет'),
        tr('Правила по программам'): tr('{0}, в списке {1}', [appRules.mode.name, appRules.enabledMatches.length]),
      };

  /// Собирает отчёт в памяти: показанный текст затем сохраняется без повторной сборки.
  Future<String> buildReport() async {
    final now = DateTime.now();
    var session = log.current;
    if (session?.connection != true) session = log.sessions.where((s) => s.connection).lastOrNull ?? session;
    var journal = await DiagReport.readLog(session?.files ?? const []);
    // Журнал без папки на диске (так работают тесты) живёт только в памяти.
    if (journal.tail.isEmpty) {
      journal = (head: '', tail: log.lines.map((l) => '${l.source}\t${l.text}').join('\n'), cut: false);
    }
    final proxy = await WinSys.readProxy();
    // Пока VPN подключён, в отчёт идут настройки, с которыми он подключался: выбор в окне мог уже
    // смениться (режим, ядро, профиль правил применяются со следующего подключения).
    final connected = isConnected;
    final settings = (connected ? _session : null) ?? this.settings;
    final tun = settings.mode == ConnectionMode.tun || settings.mode == ConnectionMode.mixed;
    // На уровне warning ответов DNS в журнале нет, а в ошибках подключения адрес сервера бывает —
    // узнаём, во что имена серверов превращаются сейчас. Только пока весь трафик идёт через свой
    // адаптер: тогда вопрос уходит DNS ядра, а не DNS обычной сети, которому имя сервера знать незачем.
    // Тем же способом — к каким адресам ведут DNS-серверы, записанные именем: у службы с узлами в
    // разных странах от узла зависит, близкие ли адреса сайтов она называет.
    final serverIps = <String>{};
    final dnsNodes = <String, List<String>>{};
    if (connected && _reportXray != null && WinSys.ownTunActive()) {
      Future<List<String>> ask(String name) async {
        try {
          final found = await InternetAddress.lookup(name).timeout(const Duration(seconds: 2));
          return [for (final a in found) a.address];
        } catch (_) {
          return const [];
        }
      }

      await Future.wait([
        for (final name in DiagReport.serverNames(_reportXray!)) ask(name).then(serverIps.addAll),
        for (final name in DiagReport.dnsNames(_reportXray!)) ask(name).then((found) => dnsNodes[name] = found),
      ]);
    }
    final report = DiagReport.build(
      facts: {
        tr('Собран'): now.toIso8601String(),
        tr('Версия'): '$appVersion${AppPaths.isDev ? tr(' (тестовая копия)') : ''}',
        'Windows': Platform.operatingSystemVersion,
        tr('Состояние'): '${status.name}${linkDown ? tr(', связи через сервер нет') : ''}',
        tr('Режим'): settings.mode.label,
        tr('Режим TUN'): tun ? settings.tunCore.name : null,
        tr('Стек sing-box'): tun && settings.tunCore == TunCore.singbox ? settings.singboxStack : null,
        'Kill Switch': tun ? (settings.killSwitch ? tr('включён') : tr('выключен')) : null,
        tr('Служба'): serviceVersion ?? tr('не отвечает'),
        ...(connected ? _reportConn : null) ?? _connFacts(selectedServer, selectedRouting),
        tr('Страна выхода'): exitCountry,
        tr('Мой DNS'): settings.ownDns ? tr('включён') : tr('выключен'),
        'IPv6': settings.ipv6 ? tr('включён') : tr('выключен'),
        tr('Сниффинг'): settings.sniffing ? tr('включён') : tr('выключен'),
        'MTU': settings.mtu,
        tr('Пароль на порты'): settings.portAuth ? tr('включён') : tr('выключен'),
        tr('Уровень логов'): settings.logLevel,
        tr('Подписок'): subscriptions.length,
        tr('Системный прокси Windows'): proxy.enabled ? tr('включён, {0}', [proxy.server]) : tr('выключен'),
        tr('Исключения прокси'): proxy.override.isEmpty ? null : proxy.override,
        tr('Файл автонастройки прокси'): (proxy.autoConfig ?? '').isEmpty ? null : proxy.autoConfig,
        tr('Маршрут по умолчанию через адаптер'): WinSys.tunnelOnDefaultRoute(),
        tr('Журнал'): session == null ? tr('нет') : '${session.id}, ${session.detail}',
      },
      xray: _reportXray,
      singbox: _reportSingbox,
      serverIps: serverIps,
      dnsNodes: dnsNodes,
      // Адрес подписки провайдера — на том же домене, что и его серверы, или на своём. Ссылки на
      // поддержку и сайт сюда не идут: они часто ведут в мессенджер, и скрылся бы весь его домен.
      privateUrls: {
        for (final sub in subscriptions) sub.url,
        for (final sub in subscriptions) if (sub.fallbackUrl != null) sub.fallbackUrl!,
        for (final profile in routingProfiles) for (final source in profile.ruleLists) source.url,
      },
      providerHosts: {
        for (final s in subscriptions)
          for (final url in [s.url, if (s.fallbackUrl != null) s.fallbackUrl!])
            if (Uri.tryParse(url)?.host case final String host when host.isNotEmpty) host,
        for (final p in routingProfiles)
          for (final s in p.ruleLists)
            if (Uri.tryParse(s.url)?.host case final String host when host.isNotEmpty) host,
      },
      log: journal.tail,
      logStart: journal.head,
      logCut: journal.cut,
    );
    return report;
  }

  /// Сохраняет ранее собранный текст и возвращает путь к файлу.
  Future<String> saveReport(String dir, String report) async {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final path = tr('{0}\\{1} — отчёт {2}-{3}-{4} '
        '{5}-{6}.txt', [dir, AppPaths.appName, now.year, two(now.month), two(now.day), two(now.hour), two(now.minute)]);
    await File(path).writeAsString(report, flush: true);
    log.add('app', tr('Отчёт для разбора сохранён в файл'));
    return path;
  }

  Future<String> makeReport(String dir) async => saveReport(dir, await buildReport());

  /// Импорт всех разделов, присутствующих в файле.
  Future<String?> importData(String path) async {
    if (status != ConnStatus.disconnected) return tr('Сначала отключите VPN');
    final result = await SettingsImport.read(path);
    final data = result.data;
    return data == null ? result.error : applyImport(data, data.sections);
  }

  /// Заменяет выбранные разделы снимком, показанным в предпросмотре.
  Future<String?> applyImport(SettingsImport data, Set<SettingsImportSection> sections) async {
    if (status != ConnStatus.disconnected) return tr('Сначала отключите VPN');
    if (sections.isEmpty || !data.sections.containsAll(sections)) return tr('Выберите разделы для импорта');
    if (_stateUnreadable && sections.length != SettingsImportSection.values.length) {
      return tr('Не удалось прочитать текущие данные. Перезапустите SkipIt перед частичным импортом.');
    }
    final old = settings;
    final importSubscriptions = sections.contains(SettingsImportSection.subscriptions);
    final importRouting = sections.contains(SettingsImportSection.routing);
    if (importSubscriptions) {
      subscriptions
        ..clear()
        ..addAll(data.subscriptions);
      servers
        ..clear()
        ..addAll(data.servers);
      _subsNetworkErrors.clear();
      _subsRefused.clear();
      _subRetryAfter.clear();
      protectedUnreadable = false;
    }
    if (importRouting) {
      routingProfiles
        ..clear()
        ..addAll(data.profiles!);
      if (!routingProfiles.any((p) => p.id == RoutingProfile.globalPresetId)) {
        routingProfiles.insert(0, RoutingProfile.global());
      }
    }
    if (importSubscriptions || importRouting) {
      // Профиль можно перенести отдельно от подписки. Тогда его правила остаются самостоятельными.
      final subscriptionIds = subscriptions.map((s) => s.id).toSet();
      for (final profile in routingProfiles) {
        if (!subscriptionIds.contains(profile.subscriptionId)) profile.subscriptionId = null;
      }
    }
    if (sections.contains(SettingsImportSection.settings)) {
      settings = AppSettings.fromJson(data.settings.toJson())
        ..systemProxyActive = old.systemProxyActive
        ..previousProxy = old.previousProxy
        ..lastXrayPid = old.lastXrayPid
        ..lastSingboxPid = old.lastSingboxPid;
      appRules = data.appRules ?? appRules;
    }
    settings.selectedServerId = old.selectedServerId;
    settings.selectedRoutingId = old.selectedRoutingId;
    if (importSubscriptions) {
      final wanted = data.settings.selectedServerId;
      if (servers.any((s) => s.id == wanted)) {
        settings.selectedServerId = wanted;
      } else if (!servers.any((s) => s.id == old.selectedServerId)) {
        settings.selectedServerId = servers.firstOrNull?.id;
      }
    }
    if (importRouting) {
      final wanted = data.settings.selectedRoutingId;
      if (routingProfiles.any((p) => p.id == wanted)) {
        settings.selectedRoutingId = wanted;
      } else if (!routingProfiles.any((p) => p.id == old.selectedRoutingId)) {
        settings.selectedRoutingId = RoutingProfile.globalPresetId;
      }
    }
    _stateUnreadable = false;
    final error = await saveNow(showError: false);
    if (error == null) {
      log.add('app', tr('Настройки загружены из файла: подписок — {0}, серверов — {1}', [subscriptions.length, servers.length]));
    }
    notifyListeners();
    return error;
  }

  /// «Сбросить настройки» (Настройки → Программа → Сброс): настройки — к стандартным. Подписки, серверы, профили
  /// маршрутизации и правила программ остаются, а из настроек — HWID, логин и пароль портов (они вписаны
  /// в другие программы) и выбор сервера и профиля. Возвращает текст ошибки или null.
  Future<String?> resetSettings() async {
    if (status != ConnStatus.disconnected) return tr('Сначала отключите VPN');
    final old = settings;
    settings = _resetKeeping(old)
      ..portUser = old.portUser
      ..portPassword = old.portPassword
      ..selectedServerId = old.selectedServerId
      ..selectedRoutingId = old.selectedRoutingId
      ..updateNotified = old.updateNotified;
    return _afterReset(tr('Настройки сброшены к стандартным'));
  }

  /// «Удалить все данные» (Настройки → Программа → Сброс): подписки, серверы, профили, правила программ и настройки —
  /// как после новой установки. Возвращает текст ошибки или null.
  Future<String?> deleteAllData() async {
    if (status != ConnStatus.disconnected) return tr('Сначала отключите VPN');
    if (checking) return tr('Дождитесь окончания проверки');
    // Результаты проверок — про серверы, которых сейчас не станет.
    for (final kind in CheckKind.values) {
      clearCheck(kind);
    }
    subscriptions.clear();
    servers.clear();
    routingProfiles
      ..clear()
      ..add(RoutingProfile.global());
    appRules = AppRules();
    settings = _resetKeeping(settings)..selectedRoutingId = RoutingProfile.globalPresetId;
    protectedUnreadable = false;
    return _afterReset(tr('Все данные удалены: подписки, серверы, профили, правила программ и настройки'));
  }

  /// Стандартные настройки, в которых осталось то, что не сбрасывается никогда: HWID (с новым провайдер
  /// посчитал бы компьютер новым устройством) и состояние системы этого компьютера.
  static AppSettings _resetKeeping(AppSettings old) => AppSettings()
    ..hwid = old.hwid
    ..systemProxyActive = old.systemProxyActive
    ..previousProxy = old.previousProxy;

  Future<String?> _afterReset(String what) async {
    // Kill Switch по умолчанию выключен: если он держал интернет закрытым, открываем.
    await KillSwitch.release();
    final error = await saveNow(showError: false);
    if (error == null) log.add('app', what);
    notifyListeners();
    return error;
  }

  /// Идёт «Починить сеть».
  bool repairing = false;

  /// «Починить сеть» (Настройки → Программа → Сброс): та же уборка, что при запуске после сбоя, но по кнопке — когда
  /// интернет пропал или VPN «застрял»: отключить VPN, закрыть ядра, снять Kill Switch, вернуть прокси
  /// Windows, убрать свои адаптеры, очистить кэш DNS.
  Future<void> repairNetwork() async {
    if (repairing || isBusy) return;
    repairing = true;
    notifyListeners();
    try {
      log.add('app', tr('Починка сети'));
      await disconnect();
      await KillSwitch.release();
      for (final pid in WinSys.processesUnder(AppPaths.coreDir.path)) {
        await WinSys.killPid(pid);
      }
      if (settings.systemProxyActive) {
        await WinSys.restoreProxy(settings.previousProxy);
        settings.systemProxyActive = false;
      }
      await WinSys.disableDeadLocalProxy();
      await (_tunCleanup = WinSys.removeOwnTunAdapters());
      _flushDns();
      await saveNow();
      log.add('app', tr('Починка сети закончена'));
    } finally {
      repairing = false;
      notifyListeners();
    }
  }

  @visibleForTesting
  Future<void> loadForTest() => _load();

  @visibleForTesting
  Future<void> writeStateFile(File file, String text) async {
    await file.writeAsString(text, flush: true);
  }

  void save() {
    _saveTimer?.cancel();
    if (!_stopping) _saveTimer = Timer(const Duration(milliseconds: 400), saveNow);
  }

  Future<void> _saveQueue = Future<void>.value();

  /// Возвращает ошибку сохранения или null, если данные записаны.

  Future<String?> saveNow({bool showError = true}) {
    _saveTimer?.cancel();
    final pending = _saveQueue.then((_) => _writeStateNow(showError: showError));
    // Ошибка возвращается вызывающему, но не блокирует последующие сохранения.
    _saveQueue = pending.then<void>((_) {}, onError: (Object error, StackTrace stack) {});
    return pending;
  }

  Future<String?> _writeStateNow({required bool showError}) async {
    if (_stateUnreadable) return tr('Файл данных недоступен. Перезапустите SkipIt перед сохранением.');
    String fail(String error) {
      log.add('app', error);
      if (showError && !_stopping && !_messages.isClosed) toast(error, kind: ToastKind.error);
      return error;
    }

    final data = _dataForFile();
    final secret = {
      'subscriptions': data.remove('subscriptions'),
      'servers': data.remove('servers'),
    };
    final blob = protectState(utf8.encode(jsonEncode(secret)));
    if (blob == null || blob.isEmpty) {
      return fail(tr('Windows не удалось зашифровать подписки и серверы. Изменения не сохранены на диск.'));
    }
    data['protected'] = base64Encode(blob);
    final text = const JsonEncoder.withIndent('  ').convert(data);
    // Пишем во временный файл и подменяем; если файл занят — несколько попыток, потом прямая запись.
    for (var attempt = 1; attempt <= 10; attempt++) {
      try {
        final tmp = File('${AppPaths.stateFile}.tmp');
        await writeStateFile(tmp, text);
        await tmp.rename(AppPaths.stateFile);
        return null;
      } on FileSystemException catch (e) {
        if (attempt == 10) {
          try {
            await writeStateFile(File(AppPaths.stateFile), text);
            return null;
          } catch (_) {
            return fail(tr('Не удалось сохранить данные: {0}', [e]));
          }
        }
        await Future.delayed(const Duration(milliseconds: 150));
      }
    }
    return null;
  }

  void changed() {
    save();
    notifyListeners();
  }

  /// Уборка своих зависших адаптеров, начатая при запуске (см. [_recoverAfterCrash]).
  Future<void>? _tunCleanup;

  /// Если прошлый запуск упал — вернуть системный прокси и добить процессы ядра.
  Future<void> _recoverAfterCrash() async {
    // Ядра, оставшиеся от прошлого запуска (например, после принудительного закрытия), держат порты.
    for (final pid in WinSys.processesUnder(AppPaths.coreDir.path)) {
      await WinSys.killPid(pid);
    }
    if (settings.systemProxyActive) {
      await WinSys.restoreProxy(settings.previousProxy);
      settings.systemProxyActive = false;
      // Ядра уже остановлены: возвращённый прокси на мёртвый локальный порт выключаем (см. _teardown).
      await WinSys.disableDeadLocalProxy();
    }
    settings.lastXrayPid = settings.lastSingboxPid = null;
    await saveNow();
    // Свои адаптеры, зависшие после сбоя (ядра уже остановлены выше). В фоне: запуск окна не ждёт,
    // но подключение дождётся конца уборки — иначе она могла бы удалить только что созданный адаптер.
    _tunCleanup = WinSys.removeOwnTunAdapters();
  }

  Future<void>? _shutdownTask;

  Future<void> shutdown() => _shutdownTask ??= _shutdown();

  Future<void> _shutdown() async {
    _stopBackgroundWork();
    await disconnect();
    // Отмена просит connect() остановиться; дожидаемся его уборки до снятия фильтров и выхода.
    await _connectTask;
    // Kill Switch мог держать интернет закрытым и без подключения — при выходе снимаем его.
    await KillSwitch.release();
    await saveNow();
    log.close();
  }

  /// Всплывающее сообщение внизу окна. [kind] не задан — определяется по тексту (см. [ToastMessage.kindOf]).
  void toast(String msg, {ToastKind? kind, String? detail, VoidCallback? undo}) {
    if (!_stopping && !_messages.isClosed) _messages.add(ToastMessage(msg, kind ?? ToastMessage.kindOf(msg), detail, undo));
  }

  // ---------------------------------------------------------------------------
  // Выборки
  // ---------------------------------------------------------------------------

  ServerProfile? get selectedServer {
    final id = settings.selectedServerId;
    for (final s in servers) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// Профиль, с которым собирается конфиг: при включённом «Мой DNS» адреса DNS в нём — из настроек,
  /// а не из самого профиля. Сохранённый профиль при этом не меняется.
  RoutingProfile get routingForConfig {
    final profile = selectedRouting;
    if (!settings.ownDns) return profile;
    final remote = RoutingProfile.splitDns(settings.ownDnsRemote);
    final domestic = RoutingProfile.splitDns(settings.ownDnsDomestic);
    return RoutingProfile.fromJson(profile.toJson())
      ..setDns(remote: remote.firstOrNull ?? '', domestic: domestic.firstOrNull ?? '')
      ..remoteDnsAll = remote.isEmpty ? null : remote
      ..domesticDnsAll = domestic.isEmpty ? null : domestic;
  }

  RoutingProfile get selectedRouting => routingProfiles.firstWhere(
        (r) => r.id == settings.selectedRoutingId,
        orElse: () => routingProfiles.firstWhere((r) => r.id == RoutingProfile.globalPresetId),
      );

  List<ServerProfile> serversOf(String? subscriptionId) =>
      servers.where((s) => s.subscriptionId == subscriptionId).toList();

  /// Серверы в том порядке, в каком они стоят на главной: закреплённые подписки, остальные подписки,
  /// затем свои серверы — без скрытых. Так же идёт список в меню значка в трее.
  List<ServerProfile> get serversInListOrder => [
        for (final sub in [...subscriptions.where((s) => s.pinned), ...subscriptions.where((s) => !s.pinned)])
          if (!sub.hidden) ...serversOf(sub.id).where((s) => !s.hidden),
        ...serversOf(null).where((s) => !s.hidden),
      ];

  /// Виден ли сервер на главной и в меню трея: не скрыт ни он сам, ни его подписка.
  bool isShown(ServerProfile server) =>
      !server.hidden && !(subscriptionById(server.subscriptionId)?.hidden ?? false);

  /// Скрыть подписку с главной или вернуть её (раздел «Серверы» показывает её всегда).
  void setSubscriptionHidden(Subscription sub, bool hidden) {
    sub.hidden = hidden;
    changed();
    _leaveHiddenServer();
  }

  /// Скрыть отдельный сервер с главной или вернуть его.
  void setServerHidden(ServerProfile server, bool hidden) {
    server.hidden = hidden;
    changed();
    _leaveHiddenServer();
  }

  /// Выбранный сервер только что скрыли: выбор переходит на первый видимый (если такой есть).
  void _leaveHiddenServer() {
    final selected = selectedServer;
    if (selected == null || isShown(selected)) return;
    final next = serversInListOrder.firstOrNull;
    if (next == null) return;
    toast(tr('Выбранный сервер скрыт'), detail: tr('Теперь выбран «{0}»', [next.name]));
    unawaited(selectServer(next.id));
  }

  Subscription? subscriptionById(String? id) {
    for (final s in subscriptions) {
      if (s.id == id) return s;
    }
    return null;
  }

  bool get usesTun => settings.mode == ConnectionMode.tun || settings.mode == ConnectionMode.mixed;

  /// TUN поднимает само ядро Xray, sing-box не запускается.
  bool get xrayTun => usesTun && settings.tunCore == TunCore.xray;
  bool get isConnected => status == ConnStatus.connected;
  bool get isBusy => status == ConnStatus.connecting || status == ConnStatus.disconnecting;

  // ---------------------------------------------------------------------------
  // Импорт
  // ---------------------------------------------------------------------------

  /// Ссылки, пришедшие извне (клик по skipit:// на сайте, второй запуск программы). Их не импортируем
  /// молча — окно спрашивает подтверждение: иначе любой сайт мог бы подсунуть свою подписку и сервер.
  final pendingLinks = <String>[];

  Future<void> handleArgs(List<String> args) async {
    final links = [for (final a in args) if (a.contains('://')) a];
    if (links.isEmpty) return;
    pendingLinks.addAll(links);
    notifyListeners();
  }

  /// Ответ пользователя на запрос о внешней ссылке.
  Future<void> resolvePendingLink(String link, {required bool accept}) async {
    pendingLinks.remove(link);
    notifyListeners();
    if (accept) await importText(link);
  }

  /// Вставка из буфера, диплинк или ручной ввод. Возвращает краткий итог.
  Future<String> importText(String text) async {
    final r = LinkParser.parseText(text);
    final parts = <String>[];

    if (r.servers.isNotEmpty) {
      servers.addAll(r.servers);
      settings.selectedServerId ??= r.servers.first.id;
      parts.add(tr('серверов: {0}', [r.servers.length]));
    }
    for (final rd in r.routing) {
      parts.add(_applyRoutingDeeplink(rd));
    }
    for (final url in r.subscriptionUrls) {
      final existing = subscriptions.where((s) => s.url == url).firstOrNull;
      if (existing != null) {
        // Без отдельного сообщения: итог вставки скажет то же самое одним сообщением.
        await updateSubscription(existing, silent: true);
        parts.add(existing.error == null ? tr('подписка обновлена') : tr('подписка с ошибкой: {0}', [existing.error]));
      } else {
        final sub = Subscription(url: url);
        subscriptions.add(sub);
        await updateSubscription(sub, silent: true);
        parts.add(sub.error == null ? tr('подписка «{0}»', [sub.displayName]) : tr('подписка с ошибкой: {0}', [sub.error]));
      }
    }
    changed();

    final summary = parts.isEmpty
        ? (r.errors.isNotEmpty ? r.errors.first : tr('Ничего не найдено'))
        : tr('Добавлено: {0}{1}', [parts.join(', '), r.errors.isNotEmpty ? tr(' (ошибок: {0})', [r.errors.length]) : '']);
    for (final e in r.errors) {
      log.add('import', e);
    }
    toast(summary);
    return summary;
  }

  String _applyRoutingDeeplink(RoutingDeeplink rd, {String? subscriptionId}) {
    if (rd.off) {
      setRouting(RoutingProfile.globalPresetId);
      return tr('маршрутизация отключена');
    }
    final p = rd.profile!..subscriptionId = subscriptionId;
    final idx = routingProfiles.indexWhere((e) =>
        (subscriptionId != null && e.subscriptionId == subscriptionId) ||
        (e.name == p.name && !e.id.startsWith('preset-')));
    if (idx >= 0) {
      p.id = routingProfiles[idx].id;
      routingProfiles[idx] = p;
    } else {
      routingProfiles.add(p);
    }
    if (rd.activate || subscriptionId != null) setRouting(p.id);
    gcRuleListCache();
    return tr('маршрутизация «{0}»', [p.name]);
  }

  // ---------------------------------------------------------------------------
  // Подписки
  // ---------------------------------------------------------------------------

  /// После включения ПК сеть может ещё подниматься; запрос также может попасть на подключение VPN.
  /// Один сетевой сбой при запуске повторяем быстро, не дожидаясь обычных пяти минут.
  Future<void> updateSubscriptionsOnStart() => _updateDueSubscriptions(force: true, startup: true);

  bool _stopping = false;
  bool _disposed = false;
  final _subsNetworkErrors = <String>{};

  Future<void> _updateDueSubscriptions({bool force = false, bool startup = false}) async {
    for (final s in List.of(subscriptions)) {
      if (_stopping) return;
      if (!force && !s.isDue) continue;
      // После неудачи повторяем не чаще раза в 5 минут, а не каждую минуту.
      final failed = _subRetryAfter[s.id];
      if (!force && failed != null && DateTime.now().isBefore(failed)) continue;
      await updateSubscription(s, silent: true);
      if (startup && !_stopping && _subsNetworkErrors.contains(s.id)) {
        await Future<void>.delayed(const Duration(seconds: 3));
        // За это время подписку могли удалить, обновить вручную или закрыть программу.
        if (!_stopping && subscriptions.contains(s) && s.error != null &&
            _subsNetworkErrors.contains(s.id) && !updatingSubs.contains(s.id)) {
          log.add('subscription', tr('{0}: повторяю обновление после сбоя сети при запуске', [s.displayName]));
          await updateSubscription(s, silent: true);
        }
      }
      if (_stopping || !subscriptions.contains(s)) continue;
      if (s.error != null) {
        // Сервер отказал по существу (подписка закончилась, ссылка не действует) — частые повторы
        // ничего не изменят, пробуем раз в час.
        _subRetryAfter[s.id] = DateTime.now().add(Duration(minutes: _subsRefused.contains(s.id) ? 60 : 5));
      } else {
        _subRetryAfter.remove(s.id);
        if (!force) log.add('subscription', tr('«{0}» обновлена автоматически', [s.displayName]));
      }
    }
  }

  final _subRetryAfter = <String, DateTime>{};

  /// Подписки, на последний запрос которых сервер ответил отказом.
  final _subsRefused = <String>{};

  /// Загрузка подписки с общим ограничением по времени: зависший запрос не должен навсегда
  /// блокировать следующие обновления. Если через VPN не получилось — пробуем напрямую.
  /// [url] — запасной адрес подписки вместо основного (см. [Subscription.fallbackUrl]).
  Future<FetchedSubscription> _fetchSubscription(Subscription sub, {String? url}) async {
    final address = url ?? sub.url;
    // Есть запасной адрес — основной ждём недолго (как Happ, ~10 с): заблокированный домен обычно
    // просто молчит, и минута ожидания задержала бы переход на запасной.
    final limit = url == null && sub.fallbackUrl != null ? const Duration(seconds: 10) : const Duration(seconds: 45);
    final key = url == null ? sub.id : '${sub.id}|запасной';
    final viaProxy = isConnected && settings.updateViaProxy ? (_session ?? settings).httpPort : null;
    // Пока VPN подключён, «напрямую» — это через ядро мимо VPN-сервера (см. XrayConfig.addDirectInbound):
    // обычный запрос в режиме TUN ушёл бы в тот же туннель, а Kill Switch его не выпустил бы вовсе.
    // Так идут только подписки по https: по http ссылка с ключом ушла бы открытым текстом через
    // интернет-провайдера. Для них остаётся обычный запрос — в режиме TUN он идёт через туннель.
    // Порт берётся в момент запроса: за время первой попытки VPN могли отключить.
    Future<FetchedSubscription> direct() => Net.fetchSubscription(address, settings,
            proxyPort: isConnected && directSubscriptionHost(address) != null ? _directPort : null,
            isCancelled: () => _stopping)
        .timeout(limit);
    // Сервер подписки уже не ответил через VPN, а напрямую ответил — не ждём таймаута ещё раз.
    if (viaProxy != null && !_subsDirectOnly.contains(key)) {
      try {
        // Первая попытка короче: если через VPN сервер молчит, быстрее перейти к запросу напрямую.
        return await Net.fetchSubscription(address, settings, proxyPort: viaProxy, isCancelled: () => _stopping)
            .timeout(const Duration(seconds: 15));
      } catch (e) {
        // Сервер ответил отказом — запрос дошёл, идти другим путём незачем.
        if (_stopping || (e is ServerRefused && e.isFinal)) rethrow;
        log.add('subscription', tr('{0}: через VPN не удалось ({1}), пробую напрямую', [sub.displayName, scrubUrls('$e')]));
      }
      final fetched = await direct();
      if (!_stopping) _subsDirectOnly.add(key);
      return fetched;
    }
    return direct();
  }

  /// Сервер подписки, к которому можно обращаться мимо VPN-сервера: только для ссылок по https.
  static String? directSubscriptionHost(String url) {
    final uri = Uri.tryParse(url);
    return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty ? uri.host : null;
  }

  /// Подписки, чей сервер не отвечает через VPN, но отвечает напрямую (до перезапуска программы).
  final _subsDirectOnly = <String>{};

  /// Порт входа «мимо VPN-сервера» в текущем подключении (null — не подключены).
  int? _directPort;

  Future<void> updateAllSubscriptions() => _updateDueSubscriptions(force: true);

  Future<void> updateSubscription(Subscription sub, {bool silent = false}) async {
    if (_stopping || !updatingSubs.add(sub.id)) return;
    notifyListeners();
    try {
      FetchedSubscription fetched;
      try {
        fetched = await _fetchSubscription(sub);
      } catch (e, st) {
        if (_stopping) return;
        // Основной адрес не ответил или ответил ошибкой — пробуем запасной, если провайдер его присылал.
        final spare = sub.fallbackUrl;
        if (spare == null || spare == sub.url) rethrow;
        log.add('subscription', tr('{0}: основной адрес не ответил ({1}), '
            'пробую запасной адрес от провайдера', [sub.displayName, scrubUrls('$e')]));
        try {
          fetched = await _fetchSubscription(sub, url: spare);
        } catch (spareError) {
          // Не ответил и запасной — в подписке остаётся ошибка основного адреса: она понятнее (например,
          // «подписка закончилась»), и по ней решается, как часто пробовать снова.
          log.add('subscription', tr('{0}: запасной адрес тоже не ответил ({1})', [sub.displayName, scrubUrls('$spareError')]));
          Error.throwWithStackTrace(e, st);
        }
        log.add('subscription', tr('{0}: обновлена с запасного адреса', [sub.displayName]));
      }
      // Подписку удалили, пока шёл запрос («Удалить подписку», «Удалить все данные») — её серверы не возвращаем.
      if (_stopping || !subscriptions.contains(sub)) return;
      sub.applyMeta(fetched.meta);
      sub.lastUpdated = DateTime.now();
      sub.error = null;
      _subsRefused.remove(sub.id);
      _subsNetworkErrors.remove(sub.id);

      final old = {for (final s in serversOf(sub.id)) s.link: s};
      // Если формат сменился (ссылки → JSON), ссылки не совпадут — узнаём сервер по названию,
      // чтобы не сбросить выбор и замеры задержки.
      final oldByName = {for (final s in serversOf(sub.id)) s.name: s};
      final fresh = <ServerProfile>[];
      for (final s in fetched.result.servers) {
        final prev = old[s.link] ?? oldByName[s.name];
        fresh.add(prev == null
            ? (s..subscriptionId = sub.id)
            : ServerProfile(
                id: prev.id,
                name: s.name,
                protocol: s.protocol,
                address: s.address,
                port: s.port,
                link: s.link,
                outbound: s.outbound,
                subscriptionId: sub.id,
                delayMs: prev.delayMs,
                warning: s.warning,
                hidden: prev.hidden,
              ));
      }
      if (fresh.isEmpty && fetched.result.servers.isEmpty) {
        sub.error = fetched.result.errors.isNotEmpty ? fetched.result.errors.first : tr('Подписка пуста');
      } else {
        final insertAt = servers.indexWhere((s) => s.subscriptionId == sub.id);
        servers.removeWhere((s) => s.subscriptionId == sub.id);
        servers.insertAll(insertAt < 0 ? servers.length : insertAt, fresh);
        if (selectedServer == null && fresh.isNotEmpty) settings.selectedServerId = fresh.first.id;
      }

      // Провайдер может прислать профиль маршрутизации заголовком `routing`.
      final routingLink = fetched.meta['routing'];
      if (routingLink != null && RoutingProfile.isDeeplink(routingLink)) {
        final rd = RoutingProfile.parseDeeplink(routingLink);
        if (rd != null) _applyRoutingDeeplink(rd, subscriptionId: sub.id);
      }
      if (!silent) toast(tr('Подписка «{0}» обновлена', [sub.displayName]), detail: tr('Серверов: {0}', [fresh.length]));
    } catch (e) {
      if (_stopping) return;
      sub.error = describeNetError(e);
      final networkError = e is SocketException || e is TimeoutException || e is HttpException;
      networkError ? _subsNetworkErrors.add(sub.id) : _subsNetworkErrors.remove(sub.id);
      final refused = e is ServerRefused && e.isFinal;
      refused ? _subsRefused.add(sub.id) : _subsRefused.remove(sub.id);
      // Адрес подписки — ключ доступа: в журнал он не пишется, даже если попал в текст ошибки.
      log.add('subscription',
          tr('{0}: не удалось обновить подписку — {1}', [sub.displayName, e is ServerRefused ? e.reason : scrubUrls('$e')]));
      if (!silent) toast(tr('Не удалось обновить «{0}»: {1}', [sub.displayName, sub.error]));
    } finally {
      updatingSubs.remove(sub.id);
      if (!_stopping) changed();
    }
  }

  /// Перетаскивание подписки в списке: [moved] встаёт на место [target], та сдвигается.
  void moveSubscription(Subscription moved, Subscription target) {
    final from = subscriptions.indexOf(moved);
    final to = subscriptions.indexOf(target);
    if (from < 0 || to < 0 || from == to) return;
    subscriptions
      ..removeAt(from)
      ..insert(to, moved);
    changed();
  }

  Future<RoutingProfile> duplicateRoutingProfile(RoutingProfile original) async {
    final copy = original.duplicate(name: tr('Копия: {0}', [original.name]));
    for (final source in copy.ruleLists) {
      final oldFile = File(RuleList.path(original.id, source.url));
      final newFile = File(RuleList.path(copy.id, source.url));
      try {
        if (!await oldFile.exists()) throw const FileSystemException('Rule list cache missing');
        await newFile.parent.create(recursive: true);
        await oldFile.copy(newFile.path);
      } on FileSystemException {
        source.updatedAt = null;
        source.count = 0;
      }
    }
    final baseName = copy.name;
    var number = 2;
    while (routingProfiles.any((p) => p.name == copy.name)) {
      copy.name = '$baseName ($number)';
      number++;
    }
    final index = routingProfiles.indexOf(original);
    routingProfiles.insert(index < 0 ? routingProfiles.length : index + 1, copy);
    changed();
    return copy;
  }

  final _undoProtectedProfiles = <RoutingProfile>[];
  final _undoCleanupTimers = <Timer>[];
  final _undoRuleOrder = <AppEntry>[];
  final _pendingDeletedRules = <AppEntry>{};

  void deleteSubscription(Subscription sub) {
    final index = subscriptions.indexOf(sub);
    if (index < 0) return;
    final removedServers = <(int, ServerProfile)>[
      for (var i = 0; i < servers.length; i++)
        if (servers[i].subscriptionId == sub.id) (i, servers[i]),
    ];
    final removedProfiles = <(int, RoutingProfile)>[
      for (var i = 0; i < routingProfiles.length; i++)
        if (routingProfiles[i].subscriptionId == sub.id) (i, routingProfiles[i]),
    ];
    final selected = settings.selectedServerId;
    subscriptions.removeAt(index);
    servers.removeWhere((s) => s.subscriptionId == sub.id);
    routingProfiles.removeWhere((r) => r.subscriptionId == sub.id);
    _undoProtectedProfiles.addAll(removedProfiles.map((p) => p.$2));
    if (selectedServer == null) settings.selectedServerId = servers.firstOrNull?.id;
    final fallback = settings.selectedServerId;
    changed();
    late final Timer timer;
    timer = Timer(const Duration(seconds: 9), () {
      _undoCleanupTimers.remove(timer);
      _undoProtectedProfiles.removeWhere((p) => removedProfiles.any((r) => identical(r.$2, p)));
      gcRuleListCache();
    });
    _undoCleanupTimers.add(timer);
    toast(tr('Подписка удалена'), undo: () {
      if (subscriptions.any((s) => s.id == sub.id || s.url == sub.url)) return;
      subscriptions.insert(index.clamp(0, subscriptions.length), sub);
      for (final (position, server) in removedServers) {
        if (!servers.any((s) => s.id == server.id)) servers.insert(position.clamp(0, servers.length), server);
      }
      for (final (position, profile) in removedProfiles) {
        if (!routingProfiles.any((p) => p.id == profile.id)) routingProfiles.insert(position.clamp(0, routingProfiles.length), profile);
      }
      if (settings.selectedServerId == fallback && removedServers.any((s) => s.$2.id == selected)) {
        settings.selectedServerId = selected;
      }
      timer.cancel();
      _undoCleanupTimers.remove(timer);
      _undoProtectedProfiles.removeWhere((p) => removedProfiles.any((r) => identical(r.$2, p)));
      changed();
    });
  }

  void deleteAppRule(AppEntry entry) {
    final index = appRules.entries.indexOf(entry);
    if (index < 0) return;
    if (_pendingDeletedRules.isEmpty) {
      _undoRuleOrder
        ..clear()
        ..addAll(appRules.entries);
    } else {
      // Добавленные после первого удаления строки тоже получают место среди прежних.
      for (var i = 0; i < appRules.entries.length; i++) {
        final current = appRules.entries[i];
        if (_undoRuleOrder.contains(current)) continue;
        final next = appRules.entries.skip(i + 1).where(_undoRuleOrder.contains).firstOrNull;
        _undoRuleOrder.insert(next == null ? _undoRuleOrder.length : _undoRuleOrder.indexOf(next), current);
      }
    }
    _pendingDeletedRules.add(entry);
    appRules.entries.removeAt(index);
    changed();
    void release() {
      _pendingDeletedRules.remove(entry);
      if (_pendingDeletedRules.isEmpty) _undoRuleOrder.clear();
    }
    late final Timer timer;
    timer = Timer(const Duration(seconds: 9), () {
      _undoCleanupTimers.remove(timer);
      release();
    });
    _undoCleanupTimers.add(timer);
    toast(tr('Правило удалено'), undo: () {
      if (!appRules.entries.any((e) => e.match.toLowerCase() == entry.match.toLowerCase())) {
        final original = _undoRuleOrder.indexOf(entry);
        final previous = _undoRuleOrder.take(original).toList().reversed
            .where(appRules.entries.contains).firstOrNull;
        final next = _undoRuleOrder.skip(original + 1).where(appRules.entries.contains).firstOrNull;
        final position = previous != null ? appRules.entries.indexOf(previous) + 1
            : next != null ? appRules.entries.indexOf(next) : index.clamp(0, appRules.entries.length);
        appRules.entries.insert(position, entry);
        changed();
      }
      timer.cancel();
      _undoCleanupTimers.remove(timer);
      release();
    });
  }

  void deleteServer(ServerProfile s) {
    servers.remove(s);
    if (settings.selectedServerId == s.id) settings.selectedServerId = servers.firstOrNull?.id;
    changed();
  }

  // ---------------------------------------------------------------------------
  // Пинг
  // ---------------------------------------------------------------------------

  PingCancel? _pingCancel;

  /// Останавливает идущую проверку задержки (повторное нажатие на её кнопку).
  Future<void> cancelPing() async => _pingCancel?.cancel();

  /// false — проверка не прошла до конца (остановлена или не смогла начаться): у серверов прежние замеры.
  Future<bool> ping(List<ServerProfile> list) async {
    if (pinging || list.isEmpty) return false;
    pinging = true;
    final cancel = _pingCancel = PingCancel();
    // Прежние значения: если проверку остановят, у непроверенных серверов они вернутся.
    final before = {for (final s in list) s: s.delayMs};
    for (final s in list) {
      s.delayMs = null;
    }
    notifyListeners();
    // Результаты приходят по одному серверу, а окно обновляется не чаще раза в 200 мс: при сотнях серверов
    // оно иначе перестраивалось бы сотни раз подряд (вместе со списками серверов) и тормозило всю проверку.
    Timer? redraw;
    // Конец проверки — один раз: или когда она закончилась сама, или сразу по «Остановить». Остановленная
    // проверка отпускает кнопку и строки немедленно, не дожидаясь, пока досидят её соединения: какое-то
    // ожидание внутри (у Windows бывают долгие поиски адреса по имени) могло держать её секундами.
    // Проверка не смогла начаться (тестовое ядро не запустилось) — серверы ни при чём.
    var failed = false;
    void finish() {
      if (!identical(_pingCancel, cancel)) return;
      if (cancel.cancelled || failed) {
        for (final s in list) {
          s.delayMs ??= before[s];
        }
      }
      redraw?.cancel();
      _pingCancel = null;
      pinging = false;
      changed();
    }

    unawaited(cancel.whenCancelled.then((_) => finish()));
    void onResult(ServerProfile s, int ms) {
      // Результаты остановленной проверки, пришедшие позже, не показываются.
      if (cancel.cancelled) return;
      s.delayMs = ms;
      redraw ??= Timer(const Duration(milliseconds: 200), () {
        redraw = null;
        notifyListeners();
      });
    }

    try {
      // Пока весь трафик идёт через адаптер VPN, рукопожатие пускаем мимо него — через настоящую сетевую
      // карту: иначе на него отвечает сам адаптер и у всех серверов выходит «0 мс». Смотрим на маршрут
      // Windows, а не на своё состояние: адаптер уже стоит во время подключения, и он может быть чужим.
      // (Kill Switch такие соединения самой программы выпускает — см. kill_switch.cpp.)
      if (settings.pingType == PingType.tcp) {
        final tunnel = WinSys.tunnelOnDefaultRoute();
        // «Остановить» обрывает и ожидание списка сетевых карт.
        final sources = tunnel == null
            ? const <InternetAddress>[]
            : await Future.any([
                Pinger.physicalSources([tunnel, ...WinSys.tunNames]),
                cancel.whenCancelled.then((_) => const <InternetAddress>[]),
              ]);
        if (cancel.cancelled) return false;
        var answered = false;
        await Pinger.tcpAll(list, (s, ms) {
          if (ms >= 0) answered = true;
          onResult(s, ms);
        }, cancel, sources);
        // Ни один сервер не ответил через запомненные карты — сеть могла смениться: следующая проверка
        // возьмёт свежий список.
        if (sources.isNotEmpty && !answered && !cancel.cancelled) Pinger.forgetSources();
      } else {
        await Pinger.realDelayAll(list, settings.testUrl, log, onResult, cancel, settings);
      }
    } on PingSetupException catch (e) {
      // У серверов остаются прежние результаты: «нет» означало бы, что не отвечают они.
      failed = true;
      if (!cancel.cancelled) toast(tr('Проверка задержки не началась: {0}', [e.message]));
    } catch (e) {
      if (!cancel.cancelled) toast(tr('Ошибка проверки: {0}', [e]));
      return false;
    } finally {
      finish();
    }
    return !failed && !cancel.cancelled;
  }

  /// Серверы, у которых сейчас идёт проверка UDP.
  final udpPending = <String>{};

  /// Серверы последней проверки UDP из раздела «Проверка» и когда она сделана.
  List<ServerProfile> udpChecked = const [];
  CheckStamp? udpStamp;

  /// «Проходит ли UDP» в разделе «Проверка»: все серверы с главной. Подключаться к VPN не нужно —
  /// проверка идёт через отдельное ядро.
  Future<void> checkUdpAll() async {
    final list = serversInListOrder;
    if (checking || list.isEmpty) return;
    udpChecked = list;
    udpStamp = (at: DateTime.now(), server: '');
    await checkUdp(list);
  }

  /// Проходит ли UDP через серверы [list] — нужно играм, голосовым чатам и звонкам. Результат — в
  /// [ServerProfile.udpMs]. Идёт одна проверка за раз; окно обновляется не чаще раза в 200 мс.
  Future<void> checkUdp(List<ServerProfile> list) async {
    if (checking || list.isEmpty) return;
    for (final s in list) {
      s.udpMs = null;
      udpPending.add(s.id);
    }
    notifyListeners();
    Timer? redraw;
    try {
      await Pinger.udpAll(list, log, (s, ms) {
        s.udpMs = ms;
        udpPending.remove(s.id);
        redraw ??= Timer(const Duration(milliseconds: 200), () {
          redraw = null;
          notifyListeners();
        });
      }, null, settings);
      final ok = list.where((s) => (s.udpMs ?? -1) >= 0).length;
      log.add('test', tr('Проверка UDP: проходит у {0} из {1}', [ok, list.length]));
    } catch (e) {
      toast(tr('Ошибка проверки UDP: {0}', [e]));
    } finally {
      redraw?.cancel();
      udpPending.clear();
      notifyListeners();
    }
  }

  ServerProfile? bestOf(List<ServerProfile> list) {
    final ok = list.where((s) => (s.delayMs ?? -1) > 0).toList()
      ..sort((a, b) => a.delayMs!.compareTo(b.delayMs!));
    return ok.firstOrNull;
  }

  // ---------------------------------------------------------------------------
  // Подключение
  // ---------------------------------------------------------------------------

  Future<void> selectServer(String id) async {
    settings.selectedServerId = id;
    changed();
    if (isConnected) await reconnect();
  }

  void setRouting(String id) {
    final same = settings.selectedRoutingId == id;
    settings.selectedRoutingId = id;
    changed();
    if (isConnected && !same) unawaited(reconnect());
  }

  /// Пароль на локальные порты SOCKS и HTTP.
  void setPortAuth(bool on) {
    settings.portAuth = on;
    changed();
    if (isConnected) unawaited(reconnect());
  }

  /// Новый случайный логин локальных портов; старый перестаёт действовать.
  void resetPortUser() {
    settings.portUser = randomLogin();
    changed();
    if (isConnected && settings.portAuth) unawaited(reconnect());
  }

  /// Новый случайный пароль локальных портов; старый перестаёт действовать.
  void resetPortPassword() {
    settings.portPassword = randomPassword();
    changed();
    if (isConnected && settings.portAuth) unawaited(reconnect());
  }

  /// «Мой DNS»: свои адреса DNS вместо DNS провайдера или профиля.
  void setOwnDns(bool on) {
    if (settings.ownDns == on) return;
    settings.ownDns = on;
    changed();
    if (isConnected) unawaited(reconnect());
  }

  /// Адреса из блока «Мой DNS». Переподключение — только если они изменились и сейчас в деле.
  void setOwnDnsServers(String remote, String domestic) {
    remote = remote.trim();
    domestic = domestic.trim();
    if (remote == settings.ownDnsRemote && domestic == settings.ownDnsDomestic) return;
    settings
      ..ownDnsRemote = remote
      ..ownDnsDomestic = domestic;
    changed();
    if (isConnected && settings.ownDns) unawaited(reconnect());
  }

  Future<void> setMode(ConnectionMode mode) async {
    settings.mode = mode;
    changed();
    if (isConnected) await reconnect();
  }

  /// Смена ядра TUN с главной: как и смена режима, сразу переподключает, если TUN сейчас работает.
  Future<void> setTunCore(TunCore core) async {
    if (settings.tunCore == core) return;
    settings.tunCore = core;
    changed();
    if (isConnected && usesTun) await reconnect();
  }

  Future<void> toggle({bool ignoreOtherVpn = false}) async {
    // Повторное нажатие, пока идёт подключение, отменяет его.
    if (status == ConnStatus.connecting) return cancelConnect();
    if (isBusy) return;
    isConnected ? await disconnect() : await connect(ignoreOtherVpn: ignoreOtherVpn);
  }

  /// Блокировка рекламы: правило живёт в конфиге ядра, поэтому при подключённом VPN — переподключение.
  Future<void> setAdBlock(bool on) async {
    settings.adBlock = on;
    changed();
    if (isConnected) {
      await reconnect();
    } else if (status == ConnStatus.connecting) {
      // Конфиг этого подключения уже собран — переподключимся, как только оно поднимется.
      _reconnectWhenUp = true;
    }
  }

  /// Переподключиться сразу после текущего подключения (см. [setAdBlock]).
  bool _reconnectWhenUp = false;

  /// Есть ли в гео-базе список рекламы [XrayConfig.adsList]. Ответ запоминается для того же файла
  /// (размер и время изменения): база весит десятки мегабайт, читать её на каждом подключении незачем.
  Future<bool> _geoHasAds() async {
    final file = File(AppPaths.geositeFile);
    try {
      final stat = await file.stat();
      final key = '${stat.size}|${stat.modified.millisecondsSinceEpoch}';
      final known = _geoAdsChecked;
      if (known != null && known.$1 == key) return known.$2;
      final path = file.path;
      final name = XrayConfig.adsList.substring('geosite:'.length).toUpperCase();
      final found = await Isolate.run(() => bytesContain(File(path).readAsBytesSync(), ascii.encode(name)));
      _geoAdsChecked = (key, found);
      return found;
    } catch (_) {
      // Прочитать не вышло — пусть решит само ядро, как раньше.
      return true;
    }
  }

  (String, bool)? _geoAdsChecked;

  @visibleForTesting
  static bool bytesContain(List<int> data, List<int> needle) {
    final first = needle.first;
    for (var i = 0; i <= data.length - needle.length; i++) {
      if (data[i] != first) continue;
      var j = 1;
      while (j < needle.length && data[i + j] == needle[j]) {
        j++;
      }
      if (j == needle.length) return true;
    }
    return false;
  }

  Future<void> reconnect() async {
    // Kill Switch на время переподключения не снимается — иначе в паузе трафик пошёл бы напрямую.
    await disconnect(keepError: true, hold: true);
    await connect();
  }

  /// Kill Switch держит интернет закрытым, а VPN не подключён: ядро упало и не поднялось,
  /// или переподключение не удалось. Окно показывает это и предлагает открыть интернет.
  /// Kill Switch сейчас стоит (отметка на главной).
  bool get killSwitchOn => KillSwitch.active;

  bool get killSwitchHolding => KillSwitch.active && status == ConnStatus.disconnected;

  /// Включение и выключение Kill Switch в настройках действует сразу, без переподключения.
  Future<void> setKillSwitch(bool on) async {
    settings.killSwitch = on;
    changed();
    if (!on) {
      await KillSwitch.release();
    } else if (isConnected && usesTun) {
      try {
        await KillSwitch.engage();
      } catch (e) {
        settings.killSwitch = false;
        toast('$e', kind: ToastKind.error);
      }
    }
    changed();
  }

  /// Пользователь решил открыть интернет без VPN (кнопка на главной).
  Future<void> releaseKillSwitch() async {
    _crashRetry++;
    await KillSwitch.release();
    log.add('app', tr('Интернет открыт без VPN'));
    notifyListeners();
  }

  /// Правила по приложениям, с которыми поднят текущий TUN (null — TUN не запущен).
  String? _appliedAppRules;

  /// Правила по приложениям в окне отличаются от тех, что сейчас действуют: нужно переподключение.
  /// Считается сравнением, а не флажком «что-то трогали»: вернули всё как было или переподключились
  /// любым способом — и просьба применить исчезает сама.
  bool get appRulesPending => _appliedAppRules != null && _appliedAppRules != appRules.signature;

  /// Настройки текущего подключения: те же, что в [settings], но с реально занятыми портами
  /// (если порт из настроек держит другая программа, берётся свободный).
  AppSettings? _session;

  /// Служба держит посредника DNS по программам (см. connect).
  bool _dnsSplit = false;

  /// Отпечаток правил по программам (AppRules.signature), при которых DNS по программам не ответил на
  /// пробный запрос: с ними посредник больше не включается, пока правила не изменятся (см. _connect).
  String? _dnsSplitBrokenFor;

  /// Свободен ли локальный порт UDP.
  static Future<bool> _udpFree(int port) async {
    try {
      final s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, port);
      s.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Свободен ли локальный порт (его никто не слушает).
  static Future<bool> _portFree(int port) async {
    try {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
      await s.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Порт для подключения: из настроек, а если он занят — ближайший свободный.
  /// В режиме «Только порты» порты видит пользователь, поэтому там занятый порт — ошибка.
  Future<int> _pickPort(int preferred, Set<int> taken, String what) async {
    if (!taken.contains(preferred) && await _portFree(preferred)) return preferred;
    if (settings.mode == ConnectionMode.proxyOnly) {
      throw CoreException(tr('Порт {0} ({1}) уже занят другой программой — например, другим VPN-клиентом. '
          'Закройте её или смените порт в Настройки → Для опытных → Локальные порты.', [preferred, what]));
    }
    for (var p = preferred + 1000; p < preferred + 1100; p++) {
      if (!taken.contains(p) && await _portFree(p)) {
        log.add('app', tr('Порт {0} ({1}) занят другой программой, использую {2}', [preferred, what, p]));
        return p;
      }
    }
    throw CoreException(tr('Не нашлось свободного порта для {0}', [what]));
  }

  /// Другие подключённые VPN, которые помешают (проверяется перед подключением).
  /// В режиме «Только порты» система не меняется — там мешать нечему.
  Future<List<VpnConflict>> findVpnConflicts() async =>
      settings.mode == ConnectionMode.proxyOnly ? const [] : await WinSys.vpnConflicts();

  bool _checkingConnection = false;
  bool get checkingConnection => _checkingConnection;

  /// Пока проверка или её диалог открыты, повторное нажатие не начинает ещё одну проверку.
  bool beginConnectionCheck() {
    if (_stopping || _checkingConnection || closingOtherVpn || isBusy || isConnected || repairing) return false;
    _checkingConnection = true;
    notifyListeners();
    return true;
  }

  void endConnectionCheck() {
    _checkingConnection = false;
    if (!_stopping) notifyListeners();
  }

  /// Закрывает мешающие VPN по выбору пользователя.
  /// Идёт закрытие другого VPN перед подключением (несколько секунд): окно показывает это как ход
  /// подключения, а не как «Не подключено».
  bool closingOtherVpn = false;

  Future<void> closeVpnConflicts(List<VpnConflict> conflicts) async {
    log.add('app', tr('Закрываю мешающие VPN: {0}', [conflicts.map((c) => c.name).join(', ')]));
    closingOtherVpn = true;
    notifyListeners();
    try {
      await WinSys.closeVpnConflicts(conflicts);
    } finally {
      closingOtherVpn = false;
      notifyListeners();
    }
  }

  /// Подключение попросили не из окна (значок в трее), а нужен вопрос пользователю —
  /// окно увидит этот флаг и само проведёт проверку с диалогом.
  bool connectRequested = false;

  void requestConnect() {
    if (_stopping) return;
    connectRequested = true;
    notifyListeners();
  }

  /// Пользователь отменил подключение, пока оно шло (см. [cancelConnect]).
  bool _cancelConnect = false;

  /// Отмена идущего подключения. Ядра останавливаются сразу — ожидания в [connect] на этом
  /// заканчиваются, и он сам возвращает всё как было, без сообщения об ошибке.
  Future<void> cancelConnect() async {
    if (status != ConnStatus.connecting || _cancelConnect) return;
    _cancelConnect = true;
    log.add('app', tr('Подключение отменено'));
    // Автовыбор сервера мог ещё мерить задержку — останавливаем и его.
    await cancelPing();
    await _singbox.stop();
    await _xray.stop();
  }

  /// Между шагами подключения: если его отменили, дальше не идём.
  void _checkCancel() {
    if (_cancelConnect || _stopping) throw CoreException(tr('Подключение отменено'));
  }

  /// [ignoreOtherVpn] — пользователь уже предупреждён о другом VPN и решил подключаться всё равно.
  Future<void>? _connectTask;

  Future<void> connect({bool ignoreOtherVpn = false}) {
    if (_stopping || _checkingConnection || _connectTask != null) return Future<void>.value();
    late final Future<void> task;
    task = _connect(ignoreOtherVpn: ignoreOtherVpn).whenComplete(() {
      if (identical(_connectTask, task)) _connectTask = null;
    });
    _connectTask = task;
    return task;
  }

  Future<void> _connect({required bool ignoreOtherVpn}) async {
    // Во время «Починить сеть»: уборка закрыла бы только что запущенное ядро.
    if (isBusy || isConnected || repairing) return;
    // Kill Switch уже держит интернет закрытым (переподключение или сбой ядра): если подключиться
    // не выйдет, он так и останется закрытым.
    final held = KillSwitch.active;
    _crashRetry++;
    _cancelConnect = false;
    _reconnectWhenUp = false;
    lastError = null;
    tunFailed = false;
    status = ConnStatus.connecting;
    notifyListeners();
    // Каждое подключение — отдельный отрезок журнала (раздел «Логи»).
    log.startSession(selectedServer?.name ?? tr('Сервер не выбран'), detail: xrayTun ? '${settings.mode.label} · Xray' : settings.mode.label);
    log.add('app', tr('Подключение…'));
    try {
      // zapret правит пакеты, в том числе на пути к VPN-серверу, — с ним VPN может не заработать.
      // Подключаемся всё равно (пользователя спросили при нажатии кнопки), но оставляем след в журнале.
      final zapret = await WinSys.zapretRunning();
      _checkCancel();
      if (zapret != null) {
        log.add('app', tr('Предупреждение: запущен {0} — он меняет соединения и может мешать VPN. Если VPN-сервер '
            'не отвечает или сайты не открываются, добавьте адрес VPN-сервера в исключения {1} или закройте его',
            [zapret, zapret]));
      }
      // Без прав администратора ядра с адаптером, Kill Switch и уборку адаптеров берёт на себя служба SkipIt.
      final viaService = usesTun && !isAdmin;
      if (viaService) {
        final version = await ServiceClient.hello();
        _checkCancel();
        serviceVersion = version;
        if (serviceVersion != ServiceClient.protocol) throw NeedAdminException();
      }

      // Два VPN с TUN одновременно дерутся за маршруты — сеть ломается до перезагрузки.
      if (usesTun && !ignoreOtherVpn) {
        final other = await WinSys.otherVpnAdapters();
        _checkCancel();
        if (other.isNotEmpty) {
          throw CoreException(tr('Включён другой VPN ({0}). Отключите его и подключитесь снова — '
              'два VPN одновременно мешают друг другу и ломают сеть.', [other.join(', ')]));
        }
      }

      if (settings.autoSelect && selectedServer != null) {
        final group = serversOf(selectedServer!.subscriptionId).where(isShown).toList();
        // Проверка не прошла — у серверов старые замеры, по ним сервер не выбираем.
        if (await ping(group)) {
          final best = bestOf(group);
          if (best != null) settings.selectedServerId = best.id;
        }
      }
      _checkCancel();
      final server = selectedServer;
      if (server == null) throw CoreException(tr('Сначала добавьте и выберите сервер'));

      final routing = routingForConfig;
      // У серверов с JSON-конфигом провайдера действуют его правила, а правила профиля — вместе с ними.
      final preparedRuleLists = await prepareConnectGeoAndLists(routing, XrayConfig.providerConfig(server));

      _checkCancel();
      // Порты проверяются ДО запуска: иначе «порт открыт» мог бы означать чужую программу
      // (например, Happ на тех же 10808/10809), а не наш Xray.
      final session = AppSettings.fromJson(settings.toJson());
      final taken = <int>{};
      session.socksPort = await _pickPort(settings.socksPort, taken, 'SOCKS');
      taken.add(session.socksPort);
      session.httpPort = await _pickPort(settings.httpPort, taken, 'HTTP');
      taken.add(session.httpPort);
      session.apiPort = await _pickPort(settings.apiPort, taken, tr('статистика'));
      _session = session;
      // Своя гео-база профиля может не знать списка рекламы — тогда Xray с таким правилом не запустился
      // бы вовсе. Подключаемся без блокировки и говорим почему.
      if (session.adBlock && !await _geoHasAds()) {
        session.adBlock = false;
        log.add('app', tr('Предупреждение: в гео-базе нет списка рекламы ({0}) — блокировка рекламы '
            'в этом подключении не работает. Верните стандартную гео-базу в профиле маршрутизации', [XrayConfig.adsList]));
      }
      // Сама программа ходит через свой HTTP-порт (обновления, подписки, geo-базы) — с тем же паролем.
      Net.proxyAuth = session.httpAuth ? '${session.portUser}:${session.portPassword}' : null;

      final config = XrayConfig.build(
          server: server, routing: routing, settings: session, ruleLists: preparedRuleLists);
      final xrayTun = this.xrayTun;
      // DNS по программам: запрос DNS отправляет не сама программа, а служба Windows «DNS-клиент», и в ядре
      // не видно, чей он. Служба SkipIt узнаёт это по журналу DNS-клиента: программам, которые идут мимо VPN,
      // адрес ищет местный DNS (иначе сайты с узлами в разных странах называли бы им узел страны VPN-сервера,
      // далёкий, а то и закрытый для прямых подключений), остальным — DNS ядра, как раньше.
      final splitMatches = appRules.enabledMatches;
      int? splitPort, splitRemote, splitLocal;
      // С этими же правилами посредник уже не ответил на пробный запрос — не включаем его снова (см. ниже).
      final split = usesTun &&
          appRules.mode != AppRoutingMode.off &&
          splitMatches.isNotEmpty &&
          _dnsSplitBrokenFor != appRules.signature;
      // С правами администратора ядра запускает сама программа, но посредника всё равно держит служба.
      if (split && !viaService) {
        final version = await ServiceClient.hello();
        _checkCancel();
        serviceVersion = version;
        if (serviceVersion != ServiceClient.protocol) {
          log.add('app', tr('Предупреждение: службы SkipIt нет — DNS по программам не работает, программы мимо VPN '
              'получают адреса, найденные через VPN'));
        }
      }
      if (split && serviceVersion == ServiceClient.protocol) {
        final ports = <int>[];
        for (var p = session.apiPort + 300; ports.length < 3 && p < session.apiPort + 600; p++) {
          if (!taken.contains(p) && await _portFree(p) && await _udpFree(p)) ports.add(p);
        }
        if (ports.length == 3) {
          final reply = await ServiceClient.dnsHold(
              onlySelected: appRules.mode == AppRoutingMode.onlySelected,
              listen: ports[0],
              remote: ports[1],
              local: ports[2],
              matches: splitMatches);
          if (reply == 'ok') {
            _dnsSplit = true;
            taken.addAll(ports);
            (splitPort, splitRemote, splitLocal) = (ports[0], ports[1], ports[2]);
          } else {
            log.add('app', tr('Предупреждение: служба SkipIt не включила DNS по программам ({0}) — программы мимо VPN '
                'получают адреса, найденные через VPN', [reply ?? tr('служба SkipIt не отвечает')]));
          }
        }
      }
      if (xrayTun) {
        final hasWintun = await File(AppPaths.wintunDll).exists();
        _checkCancel();
        if (!hasWintun) {
          throw CoreException(tr('Не найден файл wintun.dll рядом с ядром Xray — без него Xray не может создать адаптер. '
              'Переустановите SkipIt или выберите режим TUN «sing-box».'));
        }
        XrayConfig.addTun(config, settings: session, apps: appRules, dnsSplitPort: splitPort, directDomains: [
          for (final domestic in routing.domesticDnsList.map(Uri.tryParse))
            if (domestic != null && domestic.scheme == 'https' && InternetAddress.tryParse(domestic.host) == null)
              domestic.host,
        ]);
        _appliedAppRules = appRules.signature;
        await _tunCleanup;
      } else if (usesTun) {
        XrayConfig.addProxyAppRules(config, settings: session, apps: appRules);
      }
      // Вход «мимо VPN-сервера» для обновления подписок: пропускает только адреса их серверов.
      taken.add(session.apiPort);
      var directPort = session.apiPort + 1;
      while (taken.contains(directPort) || !await _portFree(directPort)) {
        if (++directPort > session.apiPort + 200) throw CoreException(tr('Не нашлось свободного порта для обновления подписок'));
      }
      XrayConfig.addDirectInbound(config, port: directPort, settings: session, hosts: [
        for (final s in subscriptions)
          // Запасной адрес подписки — тоже: иначе мимо VPN-сервера (и при Kill Switch) он бы не открылся.
          for (final url in [s.url, if (s.fallbackUrl != null) s.fallbackUrl!])
            if (directSubscriptionHost(url) != null) directSubscriptionHost(url)!,
      ]);
      _directPort = directPort;
      // Вход проверки связи: через него программа сама убеждается, что VPN-сервер отвечает.
      taken.add(directPort);
      var checkPort = directPort + 1;
      while (taken.contains(checkPort) || !await _portFree(checkPort)) {
        if (++checkPort > directPort + 200) throw CoreException(tr('Не нашлось свободного порта для проверки связи'));
      }
      taken.add(checkPort);
      XrayConfig.addCheckInbound(config, port: checkPort);
      // Адаптер держит sing-box: запросы DNS он пересылает ядру Xray на отдельный локальный порт.
      int? dnsPort;
      if (splitRemote != null && splitLocal != null) {
        // Посредник службы пересылает запросы в DNS ядра (как sing-box без посредника) или местному DNS.
        dnsPort = splitRemote;
        XrayConfig.addDnsInbound(config, port: splitRemote, settings: session);
        final local = XrayConfig.localDnsServer(routing, session);
        XrayConfig.addLocalDnsInbound(config, port: splitLocal, server: local, settings: session);
        log.add('app', tr('DNS по программам: программам мимо VPN адреса ищет местный DNS {0}', ['${local.$1}:${local.$2}']));
      } else if (usesTun && !xrayTun) {
        var port = checkPort + 1;
        while (taken.contains(port) || !await _portFree(port)) {
          if (++port > checkPort + 200) throw CoreException(tr('Не нашлось свободного порта для DNS'));
        }
        taken.add(port);
        dnsPort = port;
        XrayConfig.addDnsInbound(config, port: port, settings: session);
      }
      // Имя VPN-сервера ядро узнаёт само: запрос Windows к DNS обычной сети не выпускает защита от
      // утечек DNS ядра Xray (а с Kill Switch — и он), и подключение иногда «висело» секунд двенадцать.
      if (xrayTun || (usesTun && settings.killSwitch)) XrayConfig.resolveServersInside(config, settings: session);
      // Вход проверки DNS — последним: к этому месту все правила уже на месте.
      var dnsCheckPort = checkPort + 1;
      while (taken.contains(dnsCheckPort) || !await _portFree(dnsCheckPort)) {
        if (++dnsCheckPort > checkPort + 200) throw CoreException(tr('Не нашлось свободного порта для проверки DNS'));
      }
      taken.add(dnsCheckPort);
      _dnsCheckPassword = randomSecret();
      XrayConfig.addDnsCheckInbound(config, port: dnsCheckPort, password: _dnsCheckPassword);
      _dnsCheckPort = dnsCheckPort;
      _dnsConfig = {'dns': config['dns']};
      LogLine.dnsHasSpare = DnsCheck.servers(config).where((s) => s.domains == 0).length > 1;
      dnsProbes = [];
      _routes
        ..clear()
        ..addEntries([
          for (final o in (config['outbounds'] as List).whereType<Map>())
            if (o['tag'] is String)
              MapEntry(
                  o['tag'] as String,
                  switch (o['protocol']) {
                    'freedom' => ConnRoute.direct,
                    'blackhole' => ConnRoute.block,
                    'dns' => ConnRoute.dns,
                    _ => ConnRoute.proxy,
                  }),
        ]);
      final statsSkip = XrayConfig.chainedOutbounds(config);
      int? tunStatsPort;
      var tunStatsSecret = '';
      // Конфиг с адресами и ключами серверов ядро получает напрямую, а не из файла на диске.
      final configText = const JsonEncoder.withIndent('  ').convert(config);
      await _debugCopy(AppPaths.configFile, configText);
      _reportXray = config;
      _reportSingbox = null;
      _reportConn = _connFacts(server, routing);
      _checkCancel();
      // В «Смешанном» с адаптером Xray прокси Windows включается только после адаптера (ниже). Если он уже
      // смотрит на наш порт (остался после сбоя или от второй копии SkipIt), выключаем его на время подключения:
      // иначе браузеры пойдут в ядро в первые же доли секунды, когда у адаптера ещё нет адреса. Ядро запоминает
      // список адресов компьютера на минуту и всю эту минуту не применяет правила по программам к трафику из
      // адаптера — игры «Напрямую» уходят через VPN.
      if (xrayTun && settings.mode == ConnectionMode.mixed) {
        final port = WinSys.localProxyPort(await WinSys.readProxy());
        if (port != null && (port == session.httpPort || port == settings.httpPort)) await WinSys.restoreProxy(null);
      }
      // Kill Switch ставится до запуска ядер: с этой минуты мимо VPN ничего не выходит.
      if (usesTun && settings.killSwitch) {
        await KillSwitch.engage();
      } else {
        await KillSwitch.release();
      }
      // Без прав администратора через службу идут оба ядра, даже если адаптер держит sing-box: иначе Xray
      // с правами пользователя не узнаёт программу соединений, которые ему передаёт sing-box (у того права
      // системы), — «Access is denied», и правила по программам не срабатывают.
      Future<void> startXray() async {
        if (viaService) {
          await _xray.startViaService('xray', assets: AppPaths.geoDir.path, input: configText);
        } else {
          await _xray.start(AppPaths.xrayExe, ['run', '-c', 'stdin:'],
              env: {'XRAY_LOCATION_ASSET': AppPaths.geoDir.path}, input: configText);
        }
        settings.lastXrayPid = _xray.pid;
        await saveNow();
        if (!await waitForPort(session.socksPort, alive: () => _xray.running)) {
          _checkCancel();
          throw CoreException(tr('Xray не запустился:\n{0}', [log.tail(8, source: 'xray')]));
        }
      }

      await startXray();
      // Ядро могло открыть порт и тут же упасть на следующей ошибке конфига — проверяем, что оно живо.
      await Future.delayed(const Duration(milliseconds: 250));
      _checkCancel();
      if (!_xray.running) throw CoreException(tr('Xray завершился сразу после запуска:\n{0}', [log.tail(8, source: 'xray')]));

      if (xrayTun) {
        // Адаптер поднимает сам Xray: ждём, пока трафик пойдёт через него.
        Future<void> waitTun(int seconds) async {
          final deadline = DateTime.now().add(Duration(seconds: seconds));
          while (_xray.running && !WinSys.ownTunActive() && DateTime.now().isBefore(deadline)) {
            await Future.delayed(const Duration(milliseconds: 100));
          }
          _checkCancel();
        }

        await waitTun(ignoreOtherVpn ? 5 : 4);
        // Windows иногда зависает на создании адаптера: ядро пишет «Creating adapter» и молчит. Следующая
        // попытка обычно проходит за доли секунды (так было у пользователей: отменили — подключились
        // сразу), поэтому зависшее ядро один раз перезапускается, а не держит человека до ошибки.
        if (!ignoreOtherVpn && _xray.running && !WinSys.ownTunActive() && _xrayAdapterStuck()) {
          log.add('app', tr('Предупреждение: Windows не включила адаптер VPN за 4 с — перезапускаю ядро и пробую ещё раз'));
          await _xray.stop();
          _checkCancel();
          await startXray();
          await waitTun(8);
        }
        if (!_xray.running || (!ignoreOtherVpn && !WinSys.ownTunActive())) {
          tunFailed = true;
          throw CoreException(_tunFailure('xray'));
        }
        await _waitTunAddress();
        _checkCancel();
      } else if (usesTun) {
        final domains = <String>[
          if (InternetAddress.tryParse(server.address) == null && server.address.isNotEmpty) server.address,
        ];
        _appliedAppRules = appRules.signature;
        await _tunCleanup;
        // Порт списка соединений sing-box — для счётчика трафика, который он выпускает напрямую сам.
        var port = checkPort + 1;
        while (taken.contains(port) || !await _portFree(port)) {
          if (++port > checkPort + 200) throw CoreException(tr('Не нашлось свободного порта для счётчика трафика'));
        }
        final random = Random.secure();
        tunStatsPort = port;
        tunStatsSecret = [for (var i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
        late String tunText;
        Future<void> buildTun({bool adapterIpv6 = true}) async {
          final tun = SingboxConfig.build(
              settings: session,
              routing: routing,
              apps: appRules,
              serverDomains: domains,
              statsPort: tunStatsPort,
              statsSecret: tunStatsSecret,
              xrayDnsPort: dnsPort,
              dnsSplitPort: splitPort,
              adapterIpv6: adapterIpv6);
          tunText = const JsonEncoder.withIndent('  ').convert(tun);
          await _debugCopy(AppPaths.tunConfigFile, tunText);
          _reportSingbox = tun;
        }

        await buildTun();
        var logStart = log.lines.length;
        _checkCancel();
        Future<void> startSingbox() async {
          if (viaService) {
            await _singbox.startViaService('sing-box', input: tunText);
          } else {
            await _singbox.start(AppPaths.singboxExe, ['run', '-c', 'stdin'], input: tunText);
          }
          settings.lastSingboxPid = _singbox.pid;
        }

        await startSingbox();
        // «Подключено» сообщаем, только когда трафик действительно пошёл через наш адаптер. Обычно это
        // доли секунды. Если Windows не может включить адаптер, sing-box через 10 секунд пишет об этом
        // предупреждение — дальше не ждём и сразу сообщаем об ошибке, а не держим человека минуту.
        // (Если пользователь решил подключаться при чужом VPN, маршрут может остаться за тем VPN —
        // тогда достаточно, что sing-box жив.)
        bool stuck() => log.lines.skip(logStart).any((l) => l.source == 'sing-box' && _adapterTrouble(l.text));
        Future<void> waitTun(int seconds) async {
          final deadline = DateTime.now().add(Duration(seconds: seconds));
          while (_singbox.running && !WinSys.ownTunActive() && !stuck() && DateTime.now().isBefore(deadline)) {
            await Future.delayed(const Duration(milliseconds: 100));
          }
          _checkCancel();
        }

        await waitTun(ignoreOtherVpn ? 5 : 4);
        // IPv6 выключен в самой Windows: адаптеру нельзя дать IPv6-адрес, и sing-box сразу завершается.
        // Поднимаем адаптер без IPv6 — уходить мимо VPN по IPv6 тогда нечему.
        if (!_singbox.running &&
            log.lines.skip(logStart).any((l) => l.source == 'sing-box' && l.text.contains('set ipv6 address'))) {
          log.add('app', tr('Предупреждение: в Windows выключен IPv6 — адаптер VPN поднят без него'));
          await buildTun(adapterIpv6: false);
          _checkCancel();
          logStart = log.lines.length;
          await startSingbox();
          await waitTun(ignoreOtherVpn ? 5 : 4);
        }
        // Как и у Xray: Windows иногда зависает на создании адаптера, а повторная попытка проходит сразу.
        // sing-box сам сообщает о зависании только через 10 секунд — перезапускаем его раньше, один раз.
        if (!ignoreOtherVpn && _singbox.running && !WinSys.ownTunActive()) {
          log.add('app', tr('Предупреждение: Windows не включила адаптер VPN за 4 с — перезапускаю sing-box и пробую ещё раз'));
          await _singbox.stop();
          _checkCancel();
          logStart = log.lines.length;
          await startSingbox();
          await waitTun(8);
        }
        if (!_singbox.running || stuck() || (!ignoreOtherVpn && !WinSys.ownTunActive())) {
          tunFailed = true;
          throw CoreException(_tunFailure('sing-box'));
        }
      }
      _checkCancel();
      // С посредником DNS всего компьютера идёт ядро → служба → ядро. Если какое-то звено молчит (так было у
      // пользователя: стоило добавить программу — пропадал весь интернет), адреса не находит никто. Пробный
      // запрос идёт тем же путём, через адаптер; нет ответа — сразу после подключения переподключаемся без
      // посредника, как до DNS по программам. Правила по программам при этом действуют.
      if (_dnsSplit && !await DnsPing.answers(InternetAddress(XrayConfig.tunDns))) {
        _checkCancel();
        _dnsSplitBrokenFor = appRules.signature;
        _reconnectWhenUp = true;
        log.add('app', tr('Предупреждение: DNS по программам не ответил — переподключаюсь без него. Программы мимо VPN '
            'получают адреса, найденные через VPN'));
      }
      _checkCancel();
      if (settings.mode == ConnectionMode.systemProxy || settings.mode == ConnectionMode.mixed) {
        if (!settings.systemProxyActive) {
          // Прокси, который уже смотрит на наш же порт, «прежним» не считается: его оставили мы сами
          // (после сбоя) или вторая копия SkipIt на том же порту. Вернуть его при отключении значило бы
          // оставить Windows смотреть в мёртвый порт — у браузеров пропал бы интернет.
          final now = await WinSys.readProxy();
          final ours = WinSys.localProxyPort(now) == session.httpPort || PacServer.isOwn(now.autoConfig ?? '');
          settings.previousProxy = ours ? null : now;
        }
        // Сохраняем прежний прокси до записи в реестр, чтобы его можно было вернуть после сбоя.
        final wasProxyActive = settings.systemProxyActive;
        settings.systemProxyActive = true;
        final saveError = await saveNow(showError: false);
        if (saveError != null) {
          settings.systemProxyActive = wasProxyActive;
          throw CoreException(saveError);
        }
        _checkCancel();
        if (settings.mode == ConnectionMode.mixed) {
          // Через файл автонастройки: его понимают браузеры, а программы, которые знают только «ручной» прокси
          // (игры на Python вроде Мира танков ломаются, увидев его), идут через адаптер (см. PacServer).
          _pac = await PacServer.start(PacServer.script(session.httpPort, settings.proxyBypass));
          await WinSys.setAutoProxy(_pac!.url);
        } else {
          await WinSys.setProxy('127.0.0.1:${session.httpPort}', bypass: settings.proxyBypass);
        }
      } else {
        await saveNow();
      }

      _checkCancel();
      status = ConnStatus.connected;
      connectedAt = DateTime.now();
      log.add('app', tr('Подключено'));
      // Через минуту, когда подключение устоялось, — не устарели ли гео-базы и списки по ссылке.
      _geoRefreshTimer?.cancel();
      _geoRefreshTimer = Timer(const Duration(minutes: 1), () {
        unawaited(_refreshOldGeoFiles());
        unawaited(_refreshOldRuleLists());
      });
      _flushDns();
      stats.reset();
      _statsTimer?.cancel();
      _checkPort = checkPort;
      _startLinkCheck();
      _pollStats = ({bool xray = true}) => stats.poll(session.apiPort, _routes,
          skip: statsSkip, tunPort: tunStatsPort, tunSecret: tunStatsSecret, xray: xray);
      var polling = false;
      _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
        // Окно спрятано — цифры никто не видит: ядро Xray не опрашивается, главная не перерисовывается.
        final visible = windowVisible;
        if (!visible && tunStatsPort == null) return;
        // Прежний запрос ещё идёт — новый не начинаем: запросы не накладываются друг на друга.
        if (polling) return;
        polling = true;
        try {
          await _pollStats?.call(xray: visible);
        } finally {
          polling = false;
        }
        // Будятся только плитки скорости на главной, а не всё окно.
        if (visible) stats.changed();
      });
      notifyListeners();
      // Пока шло подключение, переключили блокировку рекламы — применяем.
      if (_reconnectWhenUp) {
        _reconnectWhenUp = false;
        unawaited(reconnect());
      }
    } catch (e) {
      // Отмена пользователем — не ошибка: просто возвращаем всё как было.
      final cancelled = _cancelConnect || _stopping;
      if (cancelled) {
        tunFailed = false;
      } else {
        lastError = e.toString();
        log.add('app', tr('Ошибка подключения: {0}', [e]));
      }
      await _teardown();
      // Подключались с открытым интернетом — возвращаем как было. Если же Kill Switch уже держал
      // его закрытым, оставляем закрытым: решение открыть — за пользователем.
      if (!held) await KillSwitch.release();
      if (KillSwitch.active) log.add('app', tr('Kill Switch держит интернет закрытым'));
      log.endSession();
      status = ConnStatus.disconnected;
      notifyListeners();
      if (e is NeedAdminException && !cancelled) rethrow;
    }
  }

  /// Ждёт (до 3 с), пока у адаптера Xray появится его адрес в списке адресов компьютера — в том, который видит
  /// и ядро. Только после этого через системный прокси в ядро пускается трафик (см. connect).
  Future<void> _waitTunAddress() async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (DateTime.now().isBefore(deadline)) {
      final list = await NetworkInterface.list(type: InternetAddressType.IPv4);
      if (list.any((i) => i.addresses.any((a) => a.address == XrayConfig.tunV4))) return;
      await Future.delayed(const Duration(milliseconds: 50));
    }
    log.add('app', tr('Предупреждение: у адаптера VPN долго не появлялся адрес — первую минуту правила по программам '
        'могут не действовать'));
  }

  /// sing-box сообщает, что Windows не отдаёт ему сетевой адаптер.
  static bool _adapterTrouble(String line) {
    final l = line.toLowerCase();
    return l.contains('configure tun interface') || l.contains('open interface take too much time');
  }

  /// Xray начал создавать адаптер и на этом застрял: ядро так и не сообщило о запуске.
  bool _xrayAdapterStuck() {
    final text = log.lines.where((l) => l.source == 'xray').map((l) => l.text).join('\n');
    final creating = text.lastIndexOf('Creating adapter');
    return creating >= 0 && !text.substring(creating).contains('started');
  }

  /// Последняя ошибка — не поднялся адаптер TUN: на главной предлагается режим «Прокси».
  bool tunFailed = false;

  /// Скрыть сообщение об ошибке на главной (крестик или истёкшее время показа).
  void clearError() {
    if (lastError == null) return;
    lastError = null;
    tunFailed = false;
    notifyListeners();
  }

  /// Понятное объяснение, почему не поднялся TUN, по последним строкам ядра, которое его поднимает.
  String _tunFailure(String core) {
    final tail = log.tail(8, source: core);
    final lower = tail.toLowerCase();
    if (_adapterTrouble(lower) || tail.trim().isEmpty || (core == 'xray' && _xrayAdapterStuck())) {
      return tr('Windows не смогла включить сетевой адаптер VPN — это сбой на стороне Windows, не настроек. '
          'Обычно помогает перезагрузка компьютера. Прямо сейчас можно подключиться в режиме «Прокси»: '
          'он работает без адаптера.');
    }
    if (lower.contains('access is denied')) {
      return tr('Windows не разрешила создать сетевой адаптер VPN — запустите SkipIt от имени администратора.');
    }
    return tr('Не удалось поднять TUN:\n{0}', [tail]);
  }

  /// [hold] — не снимать Kill Switch: отключение не по воле пользователя (сбой ядра, переподключение).
  /// [hung] — ядро зависло (самовосстановление): итог трафика у него не спрашиваем — оно не ответит,
  /// и отключение ждало бы ~3 с.
  Future<void>? _disconnectTask;

  Future<void> disconnect({bool keepError = false, bool hold = false, bool hung = false}) {
    if (_disconnectTask != null) return _disconnectTask!;
    late final Future<void> task;
    task = _disconnect(keepError: keepError, hold: hold, hung: hung).whenComplete(() {
      if (identical(_disconnectTask, task)) _disconnectTask = null;
    });
    _disconnectTask = task;
    return task;
  }

  Future<void> _disconnect({required bool keepError, required bool hold, required bool hung}) async {
    if (status == ConnStatus.disconnected) return;
    // Подключение ещё идёт — отменяем его; всё уберёт сам connect().
    if (status == ConnStatus.connecting) return cancelConnect();
    status = ConnStatus.disconnecting;
    notifyListeners();
    // Последний замер, пока ядра ещё работают: итог сеанса остаётся в журнале.
    _statsTimer?.cancel();
    if (_xray.running && !hung) await _pollStats?.call();
    final summary = trafficSummary(stats);
    await _teardown();
    if (!hold) await KillSwitch.release();
    await KillSwitch.verifyReleased();
    _flushDns();
    log.add('app', tr('Отключено'));
    if (summary != null) log.add('app', summary);
    if (KillSwitch.active) log.add('app', tr('Kill Switch держит интернет закрытым'));
    log.endSession();
    if (!keepError) lastError = null;
    status = ConnStatus.disconnected;
    connectedAt = null;
    notifyListeners();
  }

  /// Строка журнала с трафиком за подключение; null — трафика не было.
  static String? trafficSummary(TrafficStats s) {
    if (s.up + s.down == 0) return null;
    String part(int down, int up) => tr('{0} получено, {1} отправлено', [formatBytes(down), formatBytes(up)]);
    return tr('Трафик за подключение — через VPN: {0}; '
        'напрямую: {1}', [part(s.vpnDown, s.vpnUp), part(s.directDown, s.directUp)]);
  }

  /// Сервер файла автонастройки прокси, пока подключён «Смешанный».
  PacServer? _pac;

  Future<void> _teardown() async {
    _geoRefreshTimer?.cancel();
    _statsTimer?.cancel();
    _statsTimer = null;
    _pollStats = null;
    _stopLinkCheck();
    final restoredProxy = settings.systemProxyActive;
    if (restoredProxy) {
      await WinSys.restoreProxy(settings.previousProxy);
      settings.systemProxyActive = false;
    }
    await _singbox.stop();
    await _xray.stop();
    if (_dnsSplit) {
      _dnsSplit = false;
      await ServiceClient.dnsRelease();
    }
    // Возвращённый нами прокси может указывать на локальный порт, который больше никто не слушает (его
    // запомнили раньше, до этого исправления, или оставил другой клиент) — тогда выключаем его. Если прокси
    // мы не ставили, его не трогаем: это чужая настройка.
    await _pac?.stop();
    _pac = null;
    if (restoredProxy) await WinSys.disableDeadLocalProxy();
    _session = null;
    _directPort = null;
    _appliedAppRules = null;
    settings.lastXrayPid = settings.lastSingboxPid = null;
    await saveNow();
  }

  /// Ядро завершилось само. Сначала сразу отключаемся — иначе TUN продолжает перехватывать трафик
  /// и отправлять его в пустоту, и у пользователя пропадает интернет. Переподключаемся с растущей паузой
  /// ([crashRetryDelay]) и только если ядро успело нормально поработать: частые падения
  /// обычно значат, что его закрывает другая программа, и повторы лишь дёргают сеть.
  @visibleForTesting
  void coreCrashForTest(int code) => _onCoreCrash(code);

  void _onCoreCrash(int code) {
    if (_stopping || status != ConnStatus.connected) return;
    final now = DateTime.now();
    final uptime = connectedAt == null ? Duration.zero : now.difference(connectedAt!);
    final delay = settings.autoReconnect ? countCrash(_crashTimes, now, uptime) : null;
    log.add('app', tr('Ядро завершилось (код {0}) через {1} с работы'
        '{2}', [code, uptime.inSeconds, delay != null ? tr(', переподключаюсь через {0} с', [delay.inSeconds]) : '']));
    unawaited(() async {
      // Включённый Kill Switch остаётся стоять: пока VPN не вернулся, трафик напрямую не идёт.
      await disconnect(keepError: true, hold: true);
      if (_stopping) return;
      if (delay != null) {
        _notify(
            delay > const Duration(seconds: 5)
                ? tr('VPN оборвался, переподключусь через {0} с', [delay.inSeconds])
                : tr('VPN оборвался, переподключаюсь'),
            'warn');
        final token = ++_crashRetry;
        final waiting = tr('Ядро VPN неожиданно закрылось — переподключусь через {0} с', [delay.inSeconds]);
        if (delay > const Duration(seconds: 5)) {
          lastError = waiting;
          notifyListeners();
        }
        await Future.delayed(delay);
        // Пока ждали, человек мог сам подключиться или открыть интернет без VPN — тогда не вмешиваемся,
        // а обещание переподключиться убираем.
        if (_stopping) return;
        if (token != _crashRetry || isBusy || isConnected) {
          if (lastError == waiting) {
            lastError = null;
            notifyListeners();
          }
          return;
        }
        await connect();
        if (isConnected) {
          _notify(tr('VPN снова подключён'), 'ok');
        } else {
          _notify(tr('Не удалось переподключиться. {0}', [_withoutVpn]), 'error');
        }
      } else {
        lastError = tr('Ядро VPN неожиданно закрылось, подключение остановлено. Если запущен другой VPN-клиент '
            '(например, Happ) — закройте его: он может закрывать ядро SkipIt.');
        notifyListeners();
        _notify(tr('VPN отключился: ядро неожиданно закрылось. {0}', [_withoutVpn]), 'error');
      }
    }());
  }

  /// Записывает падение ядра в [times] (падения за последние 10 минут) и возвращает паузу перед повтором
  /// или null. Падение, после которого повтора нет (ядро не проработало и 30 с), не засчитывается:
  /// иначе первый настоящий повтор ждал бы 30 с вместо 3.
  static Duration? countCrash(List<DateTime> times, DateTime now, Duration uptime) {
    times.removeWhere((t) => now.difference(t) > const Duration(minutes: 10));
    if (crashRetryDelay(1, uptime: uptime) == null) return null;
    times.add(now);
    return crashRetryDelay(times.length, uptime: uptime);
  }

  /// Пауза перед повтором после [attempt]-го падения ядра за 10 минут: 3 с, 30 с, 2 мин. После четвёртого —
  /// null, не повторяем: так часто ядро обычно закрывает другая программа, и повторы лишь дёргают сеть.
  /// Не повторяем и тогда, когда ядро проработало меньше 30 с ([uptime]): оно падает на этом подключении
  /// (сломанный конфиг, его закрывает другая программа), и повтор упал бы так же.
  static Duration? crashRetryDelay(int attempt, {required Duration uptime}) => uptime < const Duration(seconds: 30)
      ? null
      : switch (attempt) {
          1 => const Duration(seconds: 3),
          2 => const Duration(seconds: 30),
          3 => const Duration(minutes: 2),
          _ => null,
        };

  /// Меняется, когда человек сам подключается или открывает интернет без VPN: отложенный повтор после
  /// падения ядра тогда отменяется.
  var _crashRetry = 0;

  /// Очистка кэша DNS Windows (при подключении и отключении) с записью результата в журнал:
  /// иначе адреса сайтов, запомненные до смены пути, остались бы прежними.
  void _flushDns() => log.add(
      'app', WinSys.flushDnsCache() ? tr('Кэш DNS Windows очищен') : tr('Не удалось очистить кэш DNS Windows'));

  /// Что с интернетом, когда VPN отключился сам, — для уведомления.
  String get _withoutVpn =>
      killSwitchHolding ? tr('Интернет закрыт: Kill Switch') : tr('Интернет идёт без VPN');

  /// Уведомление Windows о сбое или восстановлении VPN. Показывается, только когда окно спрятано
  /// или свёрнуто (это решает оболочка окна) и уведомления не выключены в настройках.
  void _notify(String text, [String kind = 'info']) {
    if (!_stopping && settings.notifications) unawaited(Tray.notify(screenText(text), kind: kind));
  }

  /// Гео-базы и списки по ссылке перед подключением. Гео-базы скачиваются, если они нужны самому
  /// профилю, конфигу провайдера, блокировке рекламы или спискам по ссылке с записями
  /// geosite:/geoip: (без гео-файлов ядро с таким конфигом не запустится). Профиль для фонового
  /// обновления списков — сохранённый ([selectedRouting]), а не копия из [routingForConfig]
  /// при включённом «Мой DNS»: обновлённые число записей и дата должны попасть в настройки.
  Future<RuleListEntries> prepareConnectGeoAndLists(RoutingProfile routing, Map<String, dynamic>? provider) async {
    // Гео-базы этому подключению могут быть не нужны — тогда профиль прошлого подключения не должен
    // остаться для фонового обновления. То же со списками по ссылке.
    _geoRouting = null;
    _ruleListRouting = null;
    for (final source in routing.ruleLists) {
      if (!await File(RuleList.path(routing.id, source.url)).exists()) {
        throw CoreException(tr('Сначала загрузите списки в редакторе профиля'));
      }
    }
    final preparedRuleLists = await RuleList.readEntriesAsync(routing);
    if (provider != null) {
      final own = XrayConfig.hasOwnRules(routing) &&
          (XrayConfig.needsGeoFiles(routing) || preparedRuleLists.needsGeo);
      if (own || settings.adBlock || XrayConfig.configNeedsGeoFiles(provider)) {
        await _ensureGeoFiles(routing, force: true);
      }
    } else {
      await _ensureGeoFiles(routing, force: settings.adBlock || preparedRuleLists.needsGeo);
    }
    final stored = selectedRouting;
    if (stored.ruleLists.isNotEmpty) _ruleListRouting = stored;
    return preparedRuleLists;
  }

  Future<void> _ensureGeoFiles(RoutingProfile routing, {bool force = false}) async {
    _geoRouting = null;
    if (!force && !XrayConfig.needsGeoFiles(routing)) return;
    _geoRouting = routing;
    // Свежие гео-базы, скачанные в фоне за прошлое подключение, встают на место до запуска ядра.
    for (final path in [AppPaths.geoipFile, AppPaths.geositeFile]) {
      final fresh = File('$path.new');
      try {
        if (fresh.existsSync()) await fresh.rename(path);
      } catch (_) {}
    }
    if (File(AppPaths.geoipFile).existsSync() && File(AppPaths.geositeFile).existsSync()) return;
    await updateGeoFiles(routing);
  }

  bool updatingGeo = false;

  /// Гео-базы старше этого обновляются сами в фоне, пока VPN подключён.
  static const geoMaxAge = Duration(days: 7);

  /// Профиль, чьими гео-базами пользуется текущее подключение; null — подключению они не нужны.
  RoutingProfile? _geoRouting;
  DateTime? _geoTriedAt;

  /// Профиль текущего подключения, у которого есть списки правил по ссылке (их фон обновляет
  /// [_refreshOldRuleLists]); null — списков нет.
  RoutingProfile? _ruleListRouting;

  /// Профиль, чьи списки по ссылке обновляет фон (тесты).
  @visibleForTesting
  RoutingProfile? get ruleListRoutingForUpdate => _ruleListRouting;

  /// Неудачные попытки обновления списков по адресу: повтор не чаще раза в 6 часов.
  final Map<String, DateTime> _ruleListTriedAt = {};

  /// Гео-базы текущего подключения старше недели — тихо качаем свежие через VPN. Ядро читает их при
  /// запуске, поэтому новые файлы ложатся рядом (*.new) и встают на место перед следующим подключением.
  /// Неудачная попытка повторяется не чаще раза в 6 часов.
  Future<void> _refreshOldGeoFiles() async {
    final routing = _geoRouting;
    if (_stopping || routing == null || updatingGeo || !isConnected) return;
    final now = DateTime.now();
    if (_geoTriedAt != null && now.difference(_geoTriedAt!) < const Duration(hours: 6)) return;
    DateTime? age(String path) => File(path).existsSync() ? File(path).lastModifiedSync() : null;
    final dates = [
      for (final path in [AppPaths.geoipFile, AppPaths.geositeFile]) age('$path.new') ?? age(path),
    ];
    if (dates.any((d) => d == null) || dates.every((d) => now.difference(d!) < geoMaxAge)) return;
    _geoTriedAt = now;
    try {
      await updateGeoFiles(routing, true);
    } catch (e) {
      if (!_stopping) log.add('app', tr('Не удалось обновить гео-базы: {0}', [e]));
    }
  }

  /// Списки правил по ссылке у текущего подключения обновляются так же, как гео-базы: записи старше
  /// недели тихо качаются через VPN, неудача помнится 6 часов. Ядро читает кэш при запуске, поэтому
  /// новая копия просто встаёт на место старой и применится при следующем подключении.
  Future<void> _refreshOldRuleLists() async {
    final routing = routingProfiles.where((p) => p.id == _ruleListRouting?.id).firstOrNull;
    if (_stopping || routing == null || !isConnected) return;
    await updateRuleLists(routing);
  }

  /// Скачать список [s] в кэш. Успех — записи посчитаны и дата обновления свежая; неудача — в журнале
  /// предупреждение, старая копия в кэше не тронута, адрес помнится в [_ruleListTriedAt] на 6 часов.
  final Map<String, Future<bool>> _ruleListDownloads = {};

  Future<bool> downloadRuleListSource(String profileId, RuleListSource source) async {
    if (_stopping) return false;
    final key = RuleList.cacheFile(profileId, source.url);
    final pending = _ruleListDownloads[key];
    if (pending != null) {
      final ok = await pending;
      if (ok && !_stopping) {
        final entries = await RuleList.readEntriesAsync(RoutingProfile(id: profileId, name: '', ruleLists: [source]));
        source.count = [entries.proxyDomains, entries.proxyIps, entries.directDomains,
            entries.directIps, entries.blockDomains, entries.blockIps].fold(0, (n, list) => n + list.length);
        source.updatedAt = DateTime.now();
      }
      return ok;
    }
    final task = _downloadRuleList(profileId, source);
    _ruleListDownloads[key] = task;
    try { return await task; } finally { _ruleListDownloads.remove(key); }
  }

  Future<bool> _downloadRuleList(String profileId, RuleListSource source) async {
    final url = source.url;
    final file = File(RuleList.path(profileId, url));
    final tmp = File(file.path + '.part');
    try {
      final parsed = await RuleList.fetch(url, proxyPort: isConnected ? (_session ?? settings).httpPort : null);
      if (_stopping) return false;
      await file.parent.create(recursive: true);
      final text = parsed.text;
      if (utf8.encode(text).length > RuleList.maxBytes) throw const FormatException('Список больше 10 МБ');
      await tmp.writeAsString(text, flush: true);
      await tmp.rename(file.path);
      if (_stopping) return false;
      source
        ..count = parsed.domains.length + parsed.ips.length
        ..updatedAt = DateTime.now();
      _ruleListTriedAt.remove(url);
      if (parsed.skipped > 0) {
        log.add('app', tr('В списке {0} пропущено записей, которые не похожи на домен или адрес: {1}',
            [parsed.skipped, scrubUrls(url)]));
      }
      changed();
      return true;
    } catch (e) {
      if (_stopping) return false;
      _ruleListTriedAt[url] = DateTime.now();
      final reason = e is FormatException ? tr(e.message) : e is HttpException ? tr(e.message) : '$e';
      log.add('app', tr('Предупреждение: список не обновлён ({0}): {1}', [scrubUrls(url), scrubUrls(reason)]));
      return false;
    } finally {
      try { if (await tmp.exists()) await tmp.delete(); } on FileSystemException { /* Уже удалён. */ }
    }
  }

  /// Обновить списки [p] по ссылке. Без [force] — только те, что устарели ([RuleList.updateDue]),
  /// и только если неудачная попытка по этому адресу была больше 6 часов назад.
  Future<void> updateRuleLists(RoutingProfile p, {bool force = false}) async {
    for (final s in List<RuleListSource>.of(p.ruleLists)) {
      if (_stopping) return;
      if (!force &&
          !RuleList.updateDue(s,
              cacheExists:
                  File('${AppPaths.ruleListsDir}\\${RuleList.cacheFile(p.id, s.url)}').existsSync(),
              now: DateTime.now())) {
        continue;
      }
      final tried = _ruleListTriedAt[s.url];
      if (!force && tried != null && DateTime.now().difference(tried) < const Duration(hours: 6)) {
        continue;
      }
      await downloadRuleListSource(p.id, s);
    }
  }

  /// Кэш списков профилей, которых больше нет, — на диске не держим.
  void gcRuleListCache() {
    if (_ruleListDownloads.isEmpty) RuleList.cleanOrphans([...routingProfiles, ..._undoProtectedProfiles]);
  }

  /// [staged] — файлы ложатся рядом (*.new) и встают на место перед следующим подключением: работающее
  /// ядро держит старые открытыми.
  Future<void> updateGeoFiles([RoutingProfile? routing, bool staged = false]) async {
    if (_stopping) return;
    final r = routing ?? selectedRouting;
    updatingGeo = true;
    notifyListeners();
    try {
      final proxy = isConnected ? (_session ?? settings).httpPort : null;
      log.add('app', tr('Загрузка geoip/geosite…'));
      final suffix = staged ? '.new' : '';
      await Net.download(r.geoipUrl, '${AppPaths.geoipFile}$suffix', proxyPort: proxy);
      if (_stopping) return;
      await Net.download(r.geositeUrl, '${AppPaths.geositeFile}$suffix', proxyPort: proxy);
      if (_stopping) return;
      if (!staged) {
        // Скачанное вручную новее отложенного с прошлого раза.
        for (final path in [AppPaths.geoipFile, AppPaths.geositeFile]) {
          try {
            File('$path.new').deleteSync();
          } catch (_) {}
        }
      }
      log.add('app', staged ? tr('Гео-базы обновлены — применятся при следующем подключении') : tr('Геофайлы обновлены'));
    } finally {
      updatingGeo = false;
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Версии и обновления
  // ---------------------------------------------------------------------------

  /// Версии вложенных ядер: CoreSpec.name → версия (null — ядро не найдено). Только для показа:
  /// ядра обновляются вместе с программой, сама она их не скачивает.
  final coreVersions = <String, String?>{};

  /// Найденная новая версия SkipIt (null — обновлений нет или ещё не проверяли).
  Release? appUpdate;
  bool checkingUpdates = false;
  DateTime? lastUpdateCheck;

  Future<void> detectCoreVersions() async {
    for (final core in CoreSpec.all) {
      if (_stopping) return;
      final version = await Updates.installedVersion(core);
      if (_stopping) return;
      coreVersions[core.name] = version;
    }
    notifyListeners();
  }

  int? get _updateProxy => isConnected ? (_session ?? settings).httpPort : null;

  /// [silent] — фоновая проверка (при запуске и раз в шесть часов): сообщает только о найденном
  /// обновлении, а уже найденное держит на месте, пока не придёт новый ответ.
  Future<void> checkUpdates({bool silent = false}) async {
    if (_stopping || checkingUpdates) return;
    // Тестовая сборка не обновляется из релизов: установщик заменил бы установленную программу.
    if (AppPaths.isDev || appRepo.isEmpty) {
      if (!silent) toast(tr('Тестовая сборка не обновляется из релизов'));
      return;
    }
    checkingUpdates = true;
    if (!silent) appUpdate = null;
    notifyListeners();
    try {
      final r = await Updates.latest(appRepo,
          proxyPort: _updateProxy, prerelease: settings.updateChannel == UpdateChannel.beta);
      if (_stopping) return;
      // Релиз без установщика — значит, GitHub его ещё собирает: не предлагаем, пока не будет готов.
      final newer =
          Updates.compare(r.version, appVersion) > 0 && await Updates.hasInstaller(r, proxyPort: _updateProxy, portable: AppPaths.isPortable);
      if (_stopping) return;
      appUpdate = newer ? r : null;
      lastUpdateCheck = DateTime.now();
      if (appUpdate != null) {
        // Фоновая проверка сообщает о каждой версии один раз: дальше о ней напоминает плашка
        // «Установить» в боковом меню.
        final version = appUpdate!.version;
        if (!silent || settings.updateNotified != version) {
          toast(tr('Доступна новая версия'), kind: ToastKind.update, detail: 'SkipIt $version');
        }
        if (settings.updateNotified != version) {
          settings.updateNotified = version;
          save();
        }
      } else if (!silent) {
        toast(tr('У вас установлена последняя версия'));
      }
    } catch (e) {
      if (_stopping) return;
      log.add('update', tr('Проверка обновлений: {0}', [e]));
      if (!silent) {
        toast(e is UpdateLimitedException ? '$e' : tr('Не удалось проверить обновления: {0}', [describeNetError(e)]));
      }
    } finally {
      checkingUpdates = false;
      notifyListeners();
    }
  }

  bool downloadingAppUpdate = false;

  /// Сколько установщика уже скачано, от 0 до 1; null — размер неизвестен или скачивание не идёт.
  double? updateProgress;

  /// Подпись хода скачивания для окна: «Скачиваю обновление… 43 %».
  String get updateProgressLabel => updateProgress == null
      ? tr('Скачиваю обновление…')
      : tr('Скачиваю обновление… {0} %', [(updateProgress! * 100).round()]);

  /// То же коротко — для строки версии в боковом меню: длинная подпись не помещается в её рамку.
  String get updateProgressShort =>
      updateProgress == null ? tr('Скачиваю…') : tr('Скачиваю… {0} %', [(updateProgress! * 100).round()]);

  /// Скачивает установщик новой версии SkipIt из релиза на GitHub и сверяет его контрольную сумму.
  Future<String?> downloadAppUpdate() async {
    final release = appUpdate;
    if (_stopping || AppPaths.isPortable || release == null || downloadingAppUpdate) return null;
    downloadingAppUpdate = true;
    updateProgress = null;
    notifyListeners();
    try {
      // Запускать установщик из временной папки пользователя опасно: между сверкой и запуском его успела бы
      // подменить любая программа. Поэтому запускаем копию в папке рядом с программой — в Program Files
      // писать могут только администраторы. С правами качаем туда сразу, без прав копию делает и сверяет
      // служба SkipIt. Только если нет ни того, ни другого, установщик сверяется во временной папке.
      final viaService = !isAdmin && serviceVersion == ServiceClient.protocol;
      var dir = Directory.systemTemp;
      if (isAdmin) {
        try {
          final own = Directory('${File(AppPaths.exe).parent.path}\\update');
          await own.create(recursive: true);
          dir = own;
        } catch (_) {}
      }
      final path = '${dir.path}\\${release.installerName}';
      await Net.download(release.installerUrl, path, proxyPort: _updateProxy, onProgress: (received, total) {
        if (_stopping || total <= 0) return;
        final p = (received / total).clamp(0.0, 1.0);
        // Окно перерисовывается на каждый процент, а не на каждый полученный кусок файла.
        if (updateProgress != null && (p * 100).floor() == (updateProgress! * 100).floor()) return;
        updateProgress = p;
        notifyListeners();
      });
      // Запускаем только то, что совпало с контрольной суммой из релиза.
      if (_stopping) return null;
      final expected = await Updates.expectedSha256(release, proxyPort: _updateProxy);
      if (_stopping) return null;
      if (viaService && expected != null) {
        try {
          final staged = await ServiceClient.stageUpdate(path, expected);
          log.add('update', tr('Скачан установщик {0}, служба SkipIt сверила его копию: контрольная сумма совпала', [release.version]));
          return staged;
        } finally {
          try {
            await File(path).delete();
          } catch (_) {}
        }
      }
      await Updates.verify(path, expected);
      log.add('update', tr('Скачан установщик {0}, контрольная сумма совпала', [release.version]));
      return path;
    } finally {
      downloadingAppUpdate = false;
      updateProgress = null;
      notifyListeners();
    }
  }

  Future<void> setAutostart(bool v) async {
    await WinSys.setAutostart(v);
    autostart = v;
    notifyListeners();
  }

  void _stopBackgroundWork() {
    _stopping = true;
    ++_crashRetry;
    _reconnectWhenUp = false;
    _startupUpdateTimer?.cancel();
    _geoRefreshTimer?.cancel();
    _subsTimer?.cancel();
    _updateTimer?.cancel();
    _statsTimer?.cancel();
    _saveTimer?.cancel();
    _stopLinkCheck();
    for (final timer in _undoCleanupTimers) { timer.cancel(); }
  }

  @override
  void notifyListeners() {
    if (!_stopping && !_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _stopBackgroundWork();
    _disposed = true;
    _messages.close();
    super.dispose();
  }
}

/// Проверки раздела «Проверка» (см. [AppState.clearCheck]).
enum CheckKind { site, line, speed, dns, udp }

/// Сигнал «что-то обновилось» для тех, кому не нужно перестраивать всё окно (см. [AppState.checkPulse]).
class Pulse extends ChangeNotifier {
  void fire() => notifyListeners();
}
