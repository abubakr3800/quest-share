import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'server.dart';

void main() => runApp(MaterialApp(
    theme: ThemeData(colorSchemeSeed: Colors.teal, brightness: Brightness.dark),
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

  @override
  Widget build(BuildContext context) => DefaultTabController(
        length: 2,
        child: ListenableBuilder(
          listenable: server,
          builder: (context, _) => Scaffold(
            appBar: AppBar(
              title: const Text('Quest Files'),
              bottom: const TabBar(tabs: [Tab(text: 'Devices'), Tab(text: 'Activity')]),
            ),
            body: Column(children: [
              Padding(
                padding: const EdgeInsets.all(20),
                child: Column(children: [
                  if (server.running) ...[
                    for (final ip in server.ips)
                      SelectableText('https://$ip:$port', style: const TextStyle(fontSize: 28)),
                    Text('PIN ${server.pin}', style: const TextStyle(fontSize: 40)),
                  ],
                  const SizedBox(height: 12),
                  FilledButton(
                      onPressed: busy ? null : toggle,
                      child: Text(server.running ? 'Stop server' : 'Start server')),
                ]),
              ),
              Expanded(
                child: TabBarView(children: [
                  ListView(children: [
                    for (final e in server.devices.entries)
                      ListTile(
                        leading: Icon(Icons.circle,
                            size: 14, color: e.value.online ? Colors.green : Colors.grey),
                        title: Text(e.value.ip),
                        subtitle: Text(e.value.agent, maxLines: 1),
                        trailing: TextButton(
                            onPressed: () => server.kick(e.key), child: const Text('Disconnect')),
                      ),
                  ]),
                  ListView(children: [
                    for (final l in server.logs)
                      ListTile(
                        title: Text(l['action']!),
                        subtitle: Text('${l['who']}, ${l['time']!.substring(0, 19).replaceFirst('T', ' ')}'),
                      ),
                  ]),
                ]),
              ),
            ]),
          ),
        ),
      );
}
