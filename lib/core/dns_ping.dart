import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Пробный запрос DNS: отвечает ли сервер [server] вообще. Живым считается любой ответ с тем же номером
/// запроса — и «имя не найдено» тоже: важно, что путь до сервера и обратно работает.
///
/// Нужен для DNS по программам: запрос из адаптера идёт ядро → посредник службы → ядро, и если какое-то
/// звено молчит, у всего компьютера пропадают адреса сайтов (см. AppState._connect).
class DnsPing {
  /// Запрос записи A для [name] с номером [id], рекурсивный.
  static Uint8List query(String name, int id) {
    final b = BytesBuilder();
    b.add([id >> 8 & 0xFF, id & 0xFF, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
    for (final label in name.split('.').where((l) => l.isNotEmpty)) {
      b.addByte(label.length);
      b.add(label.codeUnits);
    }
    b.add([0, 0, 1, 0, 1]);
    return b.toBytes();
  }

  /// Ответ ли [data] на запрос с номером [id].
  static bool isAnswer(List<int> data, int id) =>
      data.length >= 12 && data[0] == (id >> 8 & 0xFF) && data[1] == (id & 0xFF) && data[2] & 0x80 != 0;

  /// [tries] попыток, каждая ждёт ответа [timeout].
  static Future<bool> answers(
    InternetAddress server, {
    int port = 53,
    String name = 'www.cloudflare.com',
    Duration timeout = const Duration(milliseconds: 2500),
    int tries = 2,
  }) async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(
          server.type == InternetAddressType.IPv6 ? InternetAddress.anyIPv6 : InternetAddress.anyIPv4, 0);
      final id = Random().nextInt(0x10000);
      final answered = Completer<bool>();
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final d = socket!.receive();
        if (d != null && isAnswer(d.data, id) && !answered.isCompleted) answered.complete(true);
      });
      final packet = query(name, id);
      for (var i = 0; i < tries && !answered.isCompleted; i++) {
        socket.send(packet, server, port);
        try {
          return await answered.future.timeout(timeout);
        } on TimeoutException {
          continue;
        }
      }
      return answered.isCompleted;
    } catch (_) {
      return false;
    } finally {
      socket?.close();
    }
  }
}
