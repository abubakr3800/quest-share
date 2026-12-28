import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'package:basic_utils/basic_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const root = '/storage/emulated/0';
const port = 8443;

class Device {
  Device(this.ip, this.agent);
  final String ip, agent;
  DateTime seen = DateTime.now();
  bool get online => DateTime.now().difference(seen).inSeconds < 15;
}

List<String> _makeCert() {
  final pair = CryptoUtils.generateRSAKeyPair();
  final key = pair.privateKey as RSAPrivateKey;
  final csr = X509Utils.generateRsaCsrPem(
      {'CN': 'quest-files'}, key, pair.publicKey as RSAPublicKey);
  return [
    X509Utils.generateSelfSignedCertificate(key, csr, 3650),
    CryptoUtils.encodeRSAPrivateKeyToPem(key),
  ];
}

class FileServer extends ChangeNotifier {
  HttpServer? _http;
  String pin = '';
  List<String> ips = [];
  final devices = <String, Device>{}; // session token -> device
  final logs = <Map<String, String>>[];
  final _fails = <String, int>{};
  late File _logFile;
  bool get running => _http != null;

  String _random(int n, String chars) {
    final r = Random.secure();
    return List.generate(n, (_) => chars[r.nextInt(chars.length)]).join();
  }

  void log(String who, String action) {
    final entry = {'time': DateTime.now().toIso8601String(), 'who': who, 'action': action};
    logs.insert(0, entry);
    if (logs.length > 200) logs.removeLast();
    _logFile.writeAsStringSync('${jsonEncode(entry)}\n', mode: FileMode.append);
    notifyListeners();
  }

  Future<void> start() async {
    final dir = await getApplicationSupportDirectory();
    _logFile = File('${dir.path}/log.jsonl');
    if (logs.isEmpty && _logFile.existsSync()) {
      for (final l in _logFile.readAsLinesSync().reversed.take(200)) {
        logs.add(Map<String, String>.from(jsonDecode(l)));
      }
    }
    final cert = File('${dir.path}/cert.pem'), key = File('${dir.path}/key.pem');
    if (!cert.existsSync() || !key.existsSync()) {
      final pem = await Isolate.run(_makeCert);
      cert.writeAsStringSync(pem[0]);
      key.writeAsStringSync(pem[1]);
    }
    final ctx = SecurityContext()
      ..useCertificateChain(cert.path)
      ..usePrivateKey(key.path);
    pin = _random(6, '0123456789');
    _fails.clear();
    _http = await HttpServer.bindSecure(InternetAddress.anyIPv4, port, ctx);
    _http!.listen(_handle);
    ips = [
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4))
        for (final a in i.addresses) a.address
    ];
    log('Headset', 'Server started');
  }

  Future<void> stop() async {
    await _http?.close(force: true);
    _http = null;
    devices.clear();
    log('Headset', 'Server stopped');
  }

  void kick(String token) {
    final d = devices.remove(token);
    if (d != null) log('Headset', 'Disconnected ${d.ip}');
  }

  /// Keeps every path inside shared storage.
  String _safe(String? rel) {
    final full = p.normalize(p.join(root, './${rel ?? ''}'));
    if (full != root && !p.isWithin(root, full)) {
      throw const FileSystemException('Path not allowed');
    }
    return full;
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    final ip = req.connectionInfo?.remoteAddress.address ?? '?';
    final q = req.uri.queryParameters;
    final route = '${req.method} ${req.uri.path}';
    void json(Object data, [int code = 200]) {
      res.statusCode = code;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(data));
    }

    try {
      res.headers.set('X-Content-Type-Options', 'nosniff');
      res.headers.set('Cache-Control', 'no-store');
      if (route == 'GET /') {
        res.headers.contentType = ContentType.html;
        res.write(await rootBundle.loadString('assets/web/index.html'));
      } else if (route == 'POST /api/login') {
        if ((_fails[ip] ?? 0) >= 5) {
          json({'error': 'Too many attempts. Restart the server.'}, 429);
        } else if (await utf8.decoder.bind(req).join() != pin) {
          _fails[ip] = (_fails[ip] ?? 0) + 1;
          log(ip, 'Wrong PIN');
          json({'error': 'Wrong PIN'}, 401);
        } else {
          final token = _random(32, 'abcdefghijklmnopqrstuvwxyz0123456789');
          devices[token] = Device(ip, req.headers.value('user-agent') ?? '');
          res.cookies.add(Cookie('t', token)
            ..path = '/'
            ..httpOnly = true
            ..secure = true
            ..sameSite = SameSite.strict);
          log(ip, 'Connected');
          json({});
        }
      } else {
        final token = req.cookies.where((c) => c.name == 't').firstOrNull?.value;
        final device = devices[token];
        if (device == null) {
          json({'error': 'Sign in again'}, 401);
        } else {
          device.seen = DateTime.now();
          if (route == 'GET /api/state') {
            json({
              'devices': [for (final d in devices.values) {'ip': d.ip, 'agent': d.agent, 'online': d.online}],
              'logs': logs.take(50).toList(),
            });
            notifyListeners();
          } else if (route == 'GET /api/list') {
            final items = <Map<String, Object>>[];
            await for (final e in Directory(_safe(q['path'])).list(followLinks: false)) {
              try {
                final s = await e.stat();
                items.add({'name': p.basename(e.path), 'dir': e is Directory, 'size': s.size});
              } on FileSystemException {
                // unreadable entry: skip it
              }
            }
            json(items);
          } else if (route == 'GET /api/file') {
            await _download(req, File(_safe(q['path'])), ip);
          } else if (route == 'PUT /api/file') {
            var target = _safe(q['path']);
            final ext = p.extension(target), base = p.withoutExtension(target);
            for (var i = 1; File(target).existsSync(); i++) {
              target = '$base ($i)$ext';
            }
            final part = File('$target.${_random(6, 'abcdef')}.part');
            try {
              await req.cast<List<int>>().pipe(part.openWrite());
              if (req.contentLength >= 0 && await part.length() != req.contentLength) {
                throw const FileSystemException('Upload incomplete');
              }
              await part.rename(target);
            } finally {
              if (part.existsSync()) part.deleteSync();
            }
            log(ip, 'Uploaded ${p.relative(target, from: root)}');
            json({});
          } else if (route == 'POST /api/mkdir') {
            await Directory(_safe(q['path'])).create();
            log(ip, 'Created folder ${q['path']}');
            json({});
          } else if (route == 'POST /api/rename' || route == 'DELETE /api/file') {
            final from = _safe(q['path']);
            if (from == root) throw const FileSystemException('Path not allowed');
            final FileSystemEntity item =
                FileSystemEntity.isDirectorySync(from) ? Directory(from) : File(from);
            if (req.method == 'DELETE') {
              await item.delete(recursive: true);
              log(ip, 'Deleted ${q['path']}');
            } else {
              final to = _safe(q['to']);
              if (FileSystemEntity.typeSync(to) != FileSystemEntityType.notFound) {
                throw const FileSystemException('Name already exists');
              }
              await item.rename(to);
              log(ip, 'Renamed ${q['path']} to ${q['to']}');
            }
            json({});
          } else {
            json({'error': 'Not found'}, 404);
          }
        }
      }
    } catch (e) {
      try {
        json({'error': e is FileSystemException ? e.message : 'Request failed'}, 400);
      } catch (_) {}
    }
    try {
      await res.close();
    } catch (_) {}
  }

  Future<void> _download(HttpRequest req, File file, String ip) async {
    final res = req.response;
    final size = await file.length();
    var start = 0, end = size - 1;
    final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(req.headers.value('range') ?? '');
    if (m != null) {
      start = int.parse(m[1]!);
      if (m[2]!.isNotEmpty) end = min(int.parse(m[2]!), end);
      if (start > end) {
        res.statusCode = 416;
        return;
      }
      res.statusCode = 206;
      res.headers.set('Content-Range', 'bytes $start-$end/$size');
    } else {
      log(ip, 'Downloaded ${p.relative(file.path, from: root)}');
    }
    res.headers.contentType = ContentType.binary;
    res.headers.set('Accept-Ranges', 'bytes');
    res.headers.set('Content-Disposition',
        "attachment; filename*=UTF-8''${Uri.encodeComponent(p.basename(file.path))}");
    res.contentLength = end - start + 1;
    await res.addStream(file.openRead(start, end + 1));
  }
}
