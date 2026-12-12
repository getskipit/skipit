import 'package:flutter_test/flutter_test.dart';
import 'package:skipit/core/singbox_config.dart';
import 'package:skipit/models/app_rules.dart';
import 'package:skipit/models/routing.dart';
import 'package:skipit/models/settings.dart';

/// Правила по программам в sing-box сравниваются без учёта регистра, как в Windows.
void main() {
  Map<String, dynamic> build(AppRoutingMode mode, List<String> matches, {int? split}) => SingboxConfig.build(
        settings: AppSettings(),
        routing: RoutingProfile.templates()[0],
        apps: AppRules(mode: mode, entries: [for (final m in matches) AppEntry(match: m, label: m)]),
        serverDomains: const [],
        xrayDnsPort: 11114,
        dnsSplitPort: split,
      );

  // sing-box понимает пометку (?i), Dart — нет: здесь она снимается и задаётся отдельно.
  List<RegExp> regexes(Map<String, dynamic> cfg, String outbound) {
    final rule = ((cfg['route'] as Map)['rules'] as List)
        .cast<Map>()
        .lastWhere((r) => r['outbound'] == outbound && r['process_path_regex'] != null);
    return [
      for (final p in (rule['process_path_regex'] as List).cast<String>())
        RegExp(p.replaceFirst('(?i)', ''), caseSensitive: false)
    ];
  }

  bool any(List<RegExp> rs, String path) => rs.any((r) => r.hasMatch(path));

  test('имя процесса совпадает в любом регистре и только целиком', () {
    final rs = regexes(build(AppRoutingMode.allExcept, ['telegram']), 'direct');
    expect(any(rs, r'C:\Users\u\AppData\Roaming\Telegram Desktop\Telegram.exe'), isTrue);
    expect(any(rs, r'C:\x\NotTelegram.exe'), isFalse);
    expect(any(rs, r'C:\x\telegram.exe.bak'), isFalse);
  });

  test('путь к файлу совпадает в любом регистре и только целиком', () {
    final rs = regexes(build(AppRoutingMode.onlySelected, ['C:/Program Files/Game (x86)/game.exe']), 'proxy');
    expect(any(rs, r'c:\program files\game (x86)\GAME.EXE'), isTrue);
    expect(any(rs, r'C:\Program Files\Game (x86)\game.exe2'), isFalse);
    expect(any(rs, r'D:\C:\Program Files\Game (x86)\game.exe'), isFalse);
  });

  test('системные процессы SkipIt по-прежнему идут напрямую раньше правил пользователя', () {
    final rules = ((build(AppRoutingMode.onlySelected, ['chrome'])['route'] as Map)['rules'] as List).cast<Map>();
    final core = rules.indexWhere((r) => (r['process_name'] as List?)?.contains('skipit-xray.exe') == true);
    final user = rules.indexWhere((r) => r['process_path_regex'] != null);
    expect(core, greaterThanOrEqualTo(0));
    expect(core, lessThan(user));
  });

  test('«только выбранные» с посредником службы: все запросы DNS идут к посреднику', () {
    final dns = build(AppRoutingMode.onlySelected, ['chrome'], split: 11113)['dns'] as Map;
    expect(dns['final'], 'remote');
    expect((dns['servers'] as List).first, {'type': 'udp', 'tag': 'remote', 'server': '127.0.0.1', 'server_port': 11113});
  });

  test('«только выбранные» без посредника: DNS как раньше — местный', () {
    expect((build(AppRoutingMode.onlySelected, ['chrome'])['dns'] as Map)['final'], 'local');
  });
}
