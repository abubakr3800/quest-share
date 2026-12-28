import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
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

  Widget connect() => ListView(padding: const EdgeInsets.all(26), children: [
        const Text('SHORT CIRCUIT COMPANY',
            style: TextStyle(letterSpacing: 2, color: Colors.grey)),
        const Text('QUEST SHARE',
            style: TextStyle(fontFamily: 'Anton', fontSize: 48, height: 1.1)),
        const Divider(color: red, thickness: 4, height: 26),
        if (server.running) ...[
          for (final ip in server.ips) ...[
            const Text('Secure (recommended)'),
            SelectableText('https://$ip:$port', style: const TextStyle(fontSize: 22)),
            const SizedBox(height: 10),
            const Text('Fast, not encrypted'),
            SelectableText('http://$ip:$httpPort', style: const TextStyle(fontSize: 22)),
          ],
          const SizedBox(height: 26),
          const Text('PIN'),
          Text(server.pin,
              style: const TextStyle(
                  fontFamily: 'Anton', fontSize: 64, letterSpacing: 8, color: red)),
        ] else
          const Text('Start the server to share files and apps on your network.'),
        const SizedBox(height: 26),
        FilledButton(
            onPressed: busy ? null : toggle,
            child: Text(server.running ? 'Stop server' : 'Start server')),
      ]);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: server,
        builder: (context, _) => Scaffold(
          body: SafeArea(
            child: Row(children: [
              Expanded(child: connect()),
              const VerticalDivider(width: 1),
              Expanded(
                child: DefaultTabController(
                  length: 2,
                  child: Column(children: [
                    const TabBar(tabs: [Tab(text: 'Devices'), Tab(text: 'Activity')]),
                    Expanded(
                      child: TabBarView(children: [
                        ListView(children: [
                          for (final e in server.devices.entries)
                            ListTile(
                              leading: Icon(Icons.circle,
                                  size: 12, color: e.value.online ? red : Colors.grey),
                              title: Text(e.value.ip),
                              subtitle: Text(e.value.agent, maxLines: 1),
                              trailing: TextButton(
                                  onPressed: () => server.kick(e.key),
                                  child: const Text('Disconnect')),
                            ),
                        ]),
                        ListView(children: [
                          for (final l in server.logs)
                            ListTile(
                              title: Text(l['action']!),
                              subtitle: Text(
                                  '${l['who']}, ${l['time']!.substring(0, 19).replaceFirst('T', ' ')}'),
                            ),
                        ]),
                      ]),
                    ),
                  ]),
                ),
              ),
            ]),
          ),
        ),
      );
}
