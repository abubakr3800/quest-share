import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'server.dart';

class PeersPage extends StatefulWidget {
  const PeersPage({super.key, required this.server, this.host, this.token});
  final FileServer server;
  final String? host, token; // set when browsing a device that connected to us
  @override
  State<PeersPage> createState() => _PeersState();
}

class _PeersState extends State<PeersPage> {
  // The outgoing connection survives switching tabs.
  static String? lastIp, grant;
  static Cookie? lastCookie;
  static Timer? watch;

  void endShare() {
    watch?.cancel();
    widget.server.drop(grant);
    lastCookie = null;
    grant = null;
  }

  /// Takes our share back once the other side removes us or goes away.
  void keepAlive() {
    final host = lastIp!, auth = lastCookie!, server = widget.server, mine = grant;
    final http = HttpClient()..badCertificateCallback = (_, __, ___) => true;
    var misses = 0;
    watch?.cancel();
    watch = Timer.periodic(const Duration(seconds: 5), (timer) async {
      try {
        final r = await (await http.openUrl(
                'GET', Uri.parse('https://$host:$port/api/state'))
              ..cookies.add(auth))
            .close();
        await r.drain();
        misses = r.statusCode == 401 ? 3 : 0;
      } catch (_) {
        misses++;
      }
      if (misses >= 3) {
        timer.cancel();
        server.drop(mine);
        if (lastCookie == auth) lastCookie = null;
      }
    });
  }

  final client = HttpClient()..badCertificateCallback = (_, __, ___) => true;
  final found = <String>{};
  String? ip;
  Cookie? cookie;
  String path = '', status = '';
  List items = [], apps = [];
  bool showApps = false;

  @override
  void initState() {
    super.initState();
    if (widget.host != null) {
      ip = widget.host;
      cookie = Cookie('ts', widget.token!);
      run(() => open(''));
    } else if (lastCookie != null) {
      ip = lastIp;
      cookie = lastCookie;
      run(() => open(''));
    } else {
      run(scan);
    }
  }

  @override
  void dispose() {
    client.close(force: true);
    super.dispose();
  }

  void update(VoidCallback change) {
    if (mounted) setState(change);
  }

  Future<void> run(Future<void> Function() job) async {
    try {
      await job();
    } catch (e) {
      update(() => status = '$e');
    }
  }

  /// Broadcasts a question; every running server answers.
  Future<void> scan() async {
    update(() => status = 'Searching the network');
    found.clear();
    final mine = <String>{};
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    socket.broadcastEnabled = true;
    socket.listen((_) {
      final d = socket.receive();
      if (d != null && !mine.contains(d.address.address) && utf8.decode(d.data) == 'QS!') {
        update(() => found.add(d.address.address));
      }
    });
    for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      for (final a in i.addresses) {
        mine.add(a.address);
        final net = a.address.substring(0, a.address.lastIndexOf('.'));
        socket.send(utf8.encode('QS?'), InternetAddress('$net.255'), discoveryPort);
      }
    }
    await Future.delayed(const Duration(seconds: 3));
    socket.close();
    update(() => status = found.isEmpty ? 'No devices found. Enter the IP address.' : '');
  }

  Future<HttpClientResponse> send(String method, String route,
      [Map<String, String>? query, String? body, String? back]) async {
    final r = await client.openUrl(method,
        Uri(scheme: 'https', host: ip, port: port, path: route, queryParameters: query));
    if (cookie != null) r.cookies.add(cookie!);
    if (back != null) r.headers.set('x-back', back);
    if (body != null) r.write(body);
    return r.close();
  }

  Future<dynamic> getJson(String route, [Map<String, String>? query]) async {
    final r = await send('GET', route, query);
    final data = jsonDecode(await utf8.decoder.bind(r).join());
    if (r.statusCode != 200) throw data['error'] as String;
    return data;
  }

  Future<String?> prompt(String title, [String initial = '']) {
    var value = initial;
    return showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: TextFormField(
            initialValue: initial, autofocus: true, onChanged: (v) => value = v),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(c, value.trim()), child: const Text('OK')),
        ],
      ),
    );
  }

  Future<void> connect(String host) async {
    final pin = await prompt('PIN of $host');
    if (pin == null) return;
    if (!widget.server.running) {
      if (!await storageAllowed()) {
        throw 'Allow "All files access" first';
      }
      await widget.server.start();
    }
    endShare();
    ip = host;
    cookie = null;
    grant = widget.server.grant(host);
    final r = await send('POST', '/api/login', null, pin, grant);
    await r.drain();
    if (r.statusCode != 200) {
      endShare();
      throw 'Wrong PIN or too many attempts';
    }
    cookie = r.cookies.firstWhere((c) => c.name == 'ts');
    update(() => status = 'Waiting for the other device to accept');
    while (mounted) {
      final s = await send('GET', '/api/state');
      await s.drain();
      if (s.statusCode == 200) break;
      if (s.statusCode != 403) {
        cookie = null;
        endShare();
        throw 'Request rejected';
      }
      await Future.delayed(const Duration(seconds: 2));
    }
    lastIp = host;
    lastCookie = cookie;
    keepAlive();
    await open('');
  }

  Future<void> open(String to) async {
    final list = await getJson('/api/list', {'path': to}) as List;
    list.sort((a, b) => a['dir'] == b['dir']
        ? (a['name'] as String).compareTo(b['name'] as String)
        : (a['dir'] ? -1 : 1));
    update(() {
      path = to;
      items = list;
      showApps = false;
      status = '';
    });
  }

  Future<String> fetch(String route, Map<String, String> query, String name) async {
    if (!await storageAllowed()) {
      throw 'Allow "All files access" first';
    }
    await initRoot();
    final dir = await Directory('$root/${Platform.isAndroid ? 'Download' : 'Downloads'}/QuestShare').create(recursive: true);
    final r = await send('GET', route, query);
    if (r.statusCode != 200) {
      await r.drain();
      throw 'Download failed';
    }
    update(() => status = 'Downloading $name');
    // A name from another device must not leave the folder or break Windows.
    name = name.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_');
    final file = File('${dir.path}/$name');
    await r.cast<List<int>>().pipe(file.openWrite());
    update(() => status = 'Saved to ${file.path}');
    return file.path;
  }

  Future<void> install(Map app) async {
    final files = <String>[];
    for (var n = 0; n < (app['files'] as List).length; n++) {
      files.add(await fetch(
          '/api/apk', {'pkg': app['pkg'], 'n': '$n'}, '${app['pkg']}-$n.apk'));
    }
    if (!Platform.isAndroid) return; // a computer only keeps the APK files
    await const MethodChannel('apps').invokeMethod('install', files);
  }

  @override
  Widget build(BuildContext context) => ListView(padding: const EdgeInsets.all(16), children: [
        if (status.isNotEmpty) Padding(padding: const EdgeInsets.all(8), child: Text(status)),
        if (cookie == null || items.isEmpty && path.isEmpty && !showApps) ...[
          for (final host in found)
            Card(
              child: ListTile(
                title: Text(host),
                trailing: FilledButton.tonal(
                    onPressed: () => run(() => connect(host)), child: const Text('Connect')),
              ),
            ),
          OverflowBar(children: [
            TextButton(onPressed: () => run(scan), child: const Text('Search again')),
            TextButton(
                onPressed: () => run(() async {
                      final host = await prompt('IP address', '192.168.1.');
                      if (host != null) await connect(host);
                    }),
                child: const Text('Enter IP')),
          ]),
        ] else ...[
          OverflowBar(children: [
            TextButton(onPressed: () => run(() => open('')), child: const Text('Files')),
            TextButton(
                onPressed: () => run(() async {
                      final list = await getJson('/api/apps') as List;
                      update(() {
                        apps = list;
                        showApps = true;
                      });
                    }),
                child: const Text('Apps')),
            if (widget.host == null) TextButton(
                onPressed: () => update(() {
                      endShare();
                      cookie = null;
                      status = '';
                    }),
                child: const Text('Disconnect')),
          ]),
          if (showApps)
            for (final a in apps)
              ListTile(
                title: Text(a['label']),
                subtitle: Text(a['pkg']),
                trailing:
                    TextButton(onPressed: () => run(() => install(a)), child: Text(Platform.isAndroid ? 'Install' : 'Download')),
              )
          else ...[
            if (path.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.arrow_upward),
                title: Text('/$path'),
                onTap: () => run(() => open(
                    path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '')),
              ),
            for (final f in items)
              ListTile(
                leading: Icon(f['dir'] ? Icons.folder : Icons.insert_drive_file),
                title: Text(f['name']),
                trailing: f['dir'] ? null : const Icon(Icons.download),
                onTap: () => run(() async {
                  final full = path.isEmpty ? '${f['name']}' : '$path/${f['name']}';
                  if (f['dir']) {
                    await open(full);
                  } else {
                    await fetch('/api/file', {'path': full}, f['name']);
                  }
                }),
              ),
          ],
        ],
      ]);
}
