import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'peers.dart';
import 'server.dart';

const red = Color(0xFFEB1B26);

ThemeData sc(Brightness b) {
  final dark = b == Brightness.dark;
  final bg = dark ? const Color(0xFF0A0A0A) : Colors.white;
  final fg = dark ? Colors.white : Colors.black;
  return ThemeData(
    brightness: b,
    fontFamily: 'Poppins',
    scaffoldBackgroundColor: bg,
    cardTheme: CardThemeData(
        elevation: 0,
        margin: const EdgeInsets.only(bottom: 12),
        color: dark ? const Color(0xFF1A1A1A) : const Color(0xFFF5F5F5)),
    filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56))),
    colorScheme: ColorScheme.fromSeed(seedColor: red, brightness: b)
        .copyWith(primary: red, onPrimary: Colors.white, surface: bg, onSurface: fg),
  );
}

void main() => runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: sc(Brightness.light),
    darkTheme: sc(Brightness.dark),
    home: const Home()));

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final server = FileServer();
  bool busy = false;

  Future<void> toggle() async {
    setState(() => busy = true);
    try {
      if (server.running) {
        await server.stop();
        await WakelockPlus.disable();
      } else if (await Permission.manageExternalStorage.request().isGranted) {
        await server.start();
        await WakelockPlus.enable();
      } else {
        show('Allow "All files access" first (see README).');
      }
    } catch (e) {
      show('$e');
    }
    if (mounted) setState(() => busy = false);
  }

  void show(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  int tab = 0, taps = 0;
  bool showLog = false;
  DateTime lastTap = DateTime(0);

  /// Three quick taps on Devices open the activity log.
  void select(int i) => setState(() {
        final now = DateTime.now();
        taps = i == 1 && now.difference(lastTap).inMilliseconds < 700 ? taps + 1 : 1;
        lastTap = now;
        tab = i;
        showLog = i == 1 && taps >= 3;
      });

  void browse(Device d) => Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => Scaffold(
              appBar: AppBar(title: Text(d.ip)),
              body: PeersPage(server: server, host: d.ip, token: d.back))));

  Widget address(String title, String url) => Card(
        child: ListTile(
          title: Text(title),
          subtitle: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(url, style: const TextStyle(fontSize: 20))),
          trailing: IconButton(
              tooltip: 'Copy address',
              icon: const Icon(Icons.copy),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: url));
                show('Address copied');
              }),
        ),
      );

  Widget page(List<Widget> children) => Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(padding: const EdgeInsets.all(20), children: children),
        ),
      );

  Widget request(String token, Device d) => Card(
        child: ListTile(
          title: Text('${d.ip} wants to connect'),
          subtitle: Text(d.agent, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(
                tooltip: 'Accept',
                icon: const Icon(Icons.check, color: Colors.green),
                onPressed: () => server.approve(token)),
            IconButton(
                tooltip: 'Reject',
                icon: const Icon(Icons.close, color: red),
                onPressed: () => server.kick(token)),
          ]),
        ),
      );

  Widget connect() => page([
        for (final e in server.devices.entries)
          if (!e.value.approved) request(e.key, e.value),
        if (server.running) ...[
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(children: [
                const Text('Enter this PIN in the browser'),
                FittedBox(
                    child: Text(server.pin,
                        style: const TextStyle(
                            fontFamily: 'Anton', fontSize: 64, letterSpacing: 8, color: red))),
              ]),
            ),
          ),
          for (final ip in server.ips) ...[
            address('Secure (recommended)', 'https://$ip:$port'),
            address('Not encrypted', 'http://$ip:$httpPort'),
          ],
        ] else
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 40),
            child: Text('Start the server, then open its address from a device on the same Wi-Fi.',
                textAlign: TextAlign.center),
          ),
        const SizedBox(height: 8),
        FilledButton(
            onPressed: busy ? null : toggle,
            child: busy
                ? const CircularProgressIndicator()
                : Text(server.running ? 'Stop server' : 'Start server')),
      ]);

  Widget empty(String text) =>
      Padding(padding: const EdgeInsets.all(40), child: Text(text, textAlign: TextAlign.center));

  Widget devices() => page([
        if (server.devices.isEmpty) empty('No devices connected'),
        for (final e in server.devices.entries.where((e) => e.value.approved))
          Card(
            child: ListTile(
              leading: Icon(Icons.devices, color: e.value.online ? red : Colors.grey),
              title: Text(e.value.ip),
              subtitle: Text(e.value.agent, maxLines: 2, overflow: TextOverflow.ellipsis),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                if (e.value.back != null)
                  TextButton(onPressed: () => browse(e.value), child: const Text('Browse')),
                IconButton(
                    tooltip: 'Remove and change PIN',
                    icon: const Icon(Icons.link_off),
                    onPressed: () => server.kick(e.key)),
              ]),
            ),
          ),
      ]);

  Widget activity() => page([
        if (server.logs.isEmpty) empty('No activity yet'),
        for (final l in server.logs)
          Card(
            child: ListTile(
              title: Text(l['action']!),
              subtitle: Text('${l['who']}, ${l['time']!.substring(0, 19).replaceFirst('T', ' ')}'),
            ),
          ),
      ]);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: server,
        builder: (context, _) => LayoutBuilder(builder: (context, box) {
          final wide = box.maxWidth >= 700;
          const labels = ['Server', 'Devices', 'Nearby'];
          const icons = [Icons.wifi_tethering, Icons.devices, Icons.radar];
          final body = showLog
              ? activity()
              : [connect, devices, () => PeersPage(server: server)][tab]();
          return Scaffold(
            appBar: AppBar(
              backgroundColor: Colors.black,
              foregroundColor: Colors.white,
              title: const Text('QUEST SHARE', style: TextStyle(fontFamily: 'Anton')),
              bottom: const PreferredSize(
                  preferredSize: Size.fromHeight(4),
                  child: ColoredBox(color: red, child: SizedBox(height: 4, width: double.infinity))),
            ),
            body: SafeArea(
              child: wide
                  ? Row(children: [
                      NavigationRail(
                        selectedIndex: tab,
                        labelType: NavigationRailLabelType.all,
                        onDestinationSelected: select,
                        destinations: [
                          for (var i = 0; i < 3; i++)
                            NavigationRailDestination(icon: Icon(icons[i]), label: Text(labels[i])),
                        ],
                      ),
                      Expanded(child: body),
                    ])
                  : body,
            ),
            bottomNavigationBar: wide
                ? null
                : NavigationBar(
                    selectedIndex: tab,
                    onDestinationSelected: select,
                    destinations: [
                      for (var i = 0; i < 3; i++)
                        NavigationDestination(icon: Icon(icons[i]), label: labels[i]),
                    ],
                  ),
          );
        }),
      );
}
