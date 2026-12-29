import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'package:basic_utils/basic_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle, MethodChannel;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

var root = '/storage/emulated/0';
const discoveryPort = 8444;

Future<bool> storageAllowed() async =>
    !Platform.isAndroid || await Permission.manageExternalStorage.request().isGranted;

/// Desktop: keep app data, keys and hidden folders private.
bool _private(String full) =>
    !Platform.isAndroid &&
    p.isWithin(root, full) &&
    p.split(p.relative(full, from: root)).any(
        (s) => s.startsWith('.') || const ['appdata', 'library'].contains(s.toLowerCase()));

/// Storage differs per headset account (/storage/emulated/0, /10, ...).
Future<void> initRoot() async {
  if (!Platform.isAndroid) {
    root = Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME']!;
    return;
  }
  final dir = await getExternalStorageDirectory();
  if (dir != null) root = dir.path.split('/Android/').first;
}
const port = 8443;
// Safe to show in the browser. No HTML or SVG: they could run scripts here.
const _preview = {
  '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png', '.gif': 'image/gif',
  '.webp': 'image/webp', '.mp4': 'video/mp4', '.webm': 'video/webm', '.mov': 'video/quicktime',
  '.mp3': 'audio/mpeg', '.wav': 'audio/wav', '.m4a': 'audio/mp4', '.ogg': 'audio/ogg',
  '.pdf': 'application/pdf',
  '.txt': 'text/plain; charset=utf-8', '.log': 'text/plain; charset=utf-8',
  '.json': 'text/plain; charset=utf-8', '.md': 'text/plain; charset=utf-8',
  '.csv': 'text/plain; charset=utf-8', '.xml': 'text/plain; charset=utf-8',
};
const httpPort = 8080;
const _apps = MethodChannel('apps');

class Device {
  Device(this.ip, this.agent);
  final String ip, agent;
  bool approved = false;
  String? back; // lets this device browse the one that connected to it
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
  HttpServer? _http, _plain;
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

  RawDatagramSocket? _finder;

  /// Access for a device we are connecting to, so sharing works both ways.
  String grant(String ip) {
    final token = _random(32, 'abcdefghijklmnopqrstuvwxyz0123456789');
    devices[token] = Device(ip, 'Quest Share app')..approved = true;
    log('Headset', 'Shared this device with $ip');
    return token;
  }

  void drop(String? token) {
    if (devices.remove(token) != null) notifyListeners();
  }

  void approve(String token) {
    devices[token]?.approved = true;
    log('Headset', 'Accepted ${devices[token]?.ip}');
  }

  Future<void> start() async {
    await initRoot();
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
    _http!.listen((r) => _handle(r, true));
    _plain = await HttpServer.bind(InternetAddress.anyIPv4, httpPort);
    _plain!.listen((r) => _handle(r, false));
    ips = [
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4))
        for (final a in i.addresses) a.address
    ];
    final finder = await RawDatagramSocket.bind(InternetAddress.anyIPv4, discoveryPort);
    finder.listen((_) {
      final d = finder.receive();
      if (d != null && utf8.decode(d.data, allowMalformed: true) == 'QS?') {
        finder.send(utf8.encode('QS!'), d.address, d.port);
      }
    });
    _finder = finder;
    log('Headset', 'Server started');
  }

  Future<void> stop() async {
    await _http?.close(force: true);
    await _plain?.close(force: true);
    _http = _plain = null;
    _finder?.close();
    devices.clear();
    log('Headset', 'Server stopped');
  }

  void kick(String token) {
    final d = devices.remove(token);
    if (d == null) return;
    pin = _random(6, '0123456789'); // the old PIN stops working at once
    log('Headset', 'Removed ${d.ip}, PIN changed');
  }

  /// Sideloaded apps only (Meta Store apps are excluded on the native side).
  Future<List<Map>> installedApps() async => !Platform.isAndroid
      ? []
      : (await _apps.invokeListMethod<Map>('list')) ?? [];

  /// Never overwrites: adds (1), (2)... to a taken name.
  String _free(String path) {
    final ext = p.extension(path), base = p.withoutExtension(path);
    var out = path;
    for (var i = 1; FileSystemEntity.typeSync(out) != FileSystemEntityType.notFound; i++) {
      out = '$base ($i)$ext';
    }
    return out;
  }

  Future<void> _transfer(String from, String to, bool cut) async {
    final isDir = FileSystemEntity.isDirectorySync(from);
    if (cut) {
      await (isDir ? Directory(from) : File(from) as FileSystemEntity).rename(to);
    } else if (isDir) {
      await Directory(to).create();
      await for (final e in Directory(from).list(followLinks: false)) {
        if (e is! Link) await _transfer(e.path, p.join(to, p.basename(e.path)), false);
      }
    } else {
      await File(from).copy(to);
    }
  }

  /// Keeps every path inside shared storage.
  String _safe(String? rel) {
    final full = p.normalize(p.join(root, './${rel ?? ''}'));
    if (full != root && !p.isWithin(root, full)) {
      throw const FileSystemException('Path not allowed');
    }
    var real = full;
    try {
      real = File(full).resolveSymbolicLinksSync(); // follows shortcuts into AppData
    } on FileSystemException {
      // does not exist yet
    }
    if (_private(full) || _private(real)) {
      throw const FileSystemException('Path not allowed');
    }
    return full;
  }

  Future<void> _handle(HttpRequest req, bool secure) async {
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
      } else if (const ['Anton-Regular', 'Poppins-Regular', 'Poppins-Medium']
          .any((f) => route == 'GET /font/$f.ttf')) {
        final data = await rootBundle.load('assets/fonts/${p.basename(req.uri.path)}');
        res.headers.contentType = ContentType('font', 'ttf');
        res.add(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
      } else if (route == 'POST /api/login') {
        if ((_fails[ip] ?? 0) >= 5) {
          json({'error': 'Too many attempts. Restart the server.'}, 429);
        } else if (await utf8.decoder.bind(req).join() != pin) {
          _fails[ip] = (_fails[ip] ?? 0) + 1;
          log(ip, 'Wrong PIN');
          json({'error': 'Wrong PIN'}, 401);
        } else {
          final token = _random(32, 'abcdefghijklmnopqrstuvwxyz0123456789');
          devices[token] = Device(ip, req.headers.value('user-agent') ?? '')
            ..back = req.headers.value('x-back');
          res.cookies.add(Cookie(secure ? 'ts' : 't', token)
            ..path = '/'
            ..httpOnly = true
            ..secure = secure
            ..sameSite = SameSite.strict);
          log(ip, 'Asks to connect');
          json({});
        }
      } else {
        final token = req.cookies.where((c) => c.name == (secure ? 'ts' : 't')).firstOrNull?.value;
        final device = devices[token];
        if (device == null) {
          json({'error': 'Sign in again'}, 401);
        } else if (!device.approved) {
          json({'error': 'Waiting for approval'}, 403);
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
              if (_private(e.path)) continue;
              try {
                final s = await e.stat();
                items.add({'name': p.basename(e.path), 'dir': e is Directory, 'size': s.size});
              } on FileSystemException {
                // unreadable entry: skip it
              }
            }
            json(items);
          } else if (route == 'GET /api/apps') {
            json([
              for (final a in await installedApps())
                {
                  'pkg': a['pkg']!,
                  'label': a['label']!,
                  'files': [
                    for (final f in a['files'] as List)
                      {'name': p.basename(f as String), 'size': File(f).lengthSync()}
                  ],
                }
            ]);
          } else if (route == 'GET /api/apk') {
            final app = (await installedApps()).firstWhere((a) => a['pkg'] == q['pkg']);
            final path = (app['files'] as List)[int.parse(q['n'] ?? '0')] as String;
            final suffix = q['n'] == '0' ? '' : '-${p.basenameWithoutExtension(path)}';
            await _download(req, File(path), ip, '${app['pkg']}$suffix.apk');
          } else if (route == 'GET /api/file') {
            await _download(req, File(_safe(q['path'])), ip);
          } else if (route == 'PUT /api/file') {
            final target = _free(_safe(q['path']));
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
          } else if (route == 'POST /api/paste') {
            final body = jsonDecode(await utf8.decoder.bind(req).join());
            final cut = body['mode'] == 'cut';
            final dir = _safe(body['to'] as String);
            for (final rel in List<String>.from(body['items'])) {
              final from = _safe(rel);
              if (from == root || from == dir || p.isWithin(from, dir)) {
                throw const FileSystemException('Cannot paste a folder into itself');
              }
              if (cut && p.dirname(from) == dir) continue;
              await _transfer(from, _free(p.join(dir, p.basename(from))), cut);
              log(ip, '${cut ? 'Moved' : 'Copied'} $rel to /${body['to']}');
            }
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
        json({'error': e is FileSystemException ? '${e.message} ${e.osError?.message ?? ''}' : 'Request failed'}, 400);
      } catch (_) {}
    }
    try {
      await res.close();
    } catch (_) {}
  }

  Future<void> _download(HttpRequest req, File file, String ip, [String? name]) async {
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
      log(ip, 'Downloaded ${name ?? p.relative(file.path, from: root)}');
    }
    final type = req.uri.queryParameters['view'] == '1'
        ? _preview[p.extension(file.path).toLowerCase()]
        : null;
    res.headers.set('Content-Type', type ?? 'application/octet-stream');
    res.headers.set('Accept-Ranges', 'bytes');
    res.headers.set('Content-Disposition',
        "${type == null ? 'attachment' : 'inline'}; filename*=UTF-8''${Uri.encodeComponent(name ?? p.basename(file.path))}");
    res.contentLength = end - start + 1;
    await res.addStream(file.openRead(start, end + 1));
  }
}
