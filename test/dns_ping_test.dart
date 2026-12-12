import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skipit/core/dns_ping.dart';

/// Пробный запрос DNS по программам: живой сервер — любой ответ с тем же номером запроса.
void main() {
  // Поддельный DNS на 127.0.0.1: [reply] превращает запрос в ответ (null — молчать).
  Future<RawDatagramSocket> fakeDns(Uint8List? Function(Uint8List query) reply) async {
    final s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    s.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = s.receive();
      if (d == null) return;
      final r = reply(d.data);
      if (r != null) s.send(r, d.address, d.port);
    });
    return s;
  }

  // Ответ «имя не найдено» (NXDOMAIN) на запрос [q]: тот же номер, флаг ответа.
  Uint8List nxdomain(Uint8List q) => Uint8List.fromList([q[0], q[1], 0x81, 0x83, ...q.sublist(4)]);

  test('запрос: номер, рекурсия, одна запись A для имени по меткам', () {
    final q = DnsPing.query('www.example.com', 0x1234);
    expect(q.sublist(0, 6), [0x12, 0x34, 0x01, 0x00, 0, 1]);
    expect(q.sublist(12), [3, ...'www'.codeUnits, 7, ...'example'.codeUnits, 3, ...'com'.codeUnits, 0, 0, 1, 0, 1]);
    expect(DnsPing.isAnswer(nxdomain(q), 0x1234), isTrue);
    expect(DnsPing.isAnswer(q, 0x1234), isFalse, reason: 'сам запрос — не ответ');
    expect(DnsPing.isAnswer(nxdomain(q), 0x1235), isFalse, reason: 'чужой номер');
  });

  test('сервер ответил «имя не найдено» — путь работает', () async {
    final s = await fakeDns(nxdomain);
    addTearDown(s.close);
    expect(await DnsPing.answers(InternetAddress.loopbackIPv4, port: s.port), isTrue);
  });

  test('сервер молчит — нет ответа после всех попыток', () async {
    var asked = 0;
    final s = await fakeDns((_) {
      asked++;
      return null;
    });
    addTearDown(s.close);
    final ok = await DnsPing.answers(InternetAddress.loopbackIPv4,
        port: s.port, timeout: const Duration(milliseconds: 200), tries: 2);
    expect(ok, isFalse);
    expect(asked, 2);
  });

  test('ответ с чужим номером запроса не засчитывается', () async {
    final s = await fakeDns((q) => nxdomain(Uint8List.fromList([q[0] ^ 0xFF, ...q.sublist(1)])));
    addTearDown(s.close);
    expect(
        await DnsPing.answers(InternetAddress.loopbackIPv4,
            port: s.port, timeout: const Duration(milliseconds: 200), tries: 1),
        isFalse);
  });

  test('первая попытка потерялась, вторая дошла', () async {
    var asked = 0;
    final s = await fakeDns((q) => ++asked == 1 ? null : nxdomain(q));
    addTearDown(s.close);
    expect(
        await DnsPing.answers(InternetAddress.loopbackIPv4,
            port: s.port, timeout: const Duration(milliseconds: 300), tries: 2),
        isTrue);
  });
}
