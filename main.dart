import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';

const serviceId = '7a1d0001-9c3b-4e55-a8f2-51c0b2d4e901';
const port = 53317;

void main() => runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(colorSchemeSeed: const Color(0xFF2F6BFF), brightness: Brightness.dark),
    home: const Home()));

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  List<AssetEntity> assets = [];
  final selected = <AssetEntity>{};
  final thumbs = <String, Future<Uint8List?>>{};
  final near = <String, DateTime>{}; // IP -> oxirgi "yaqin" payt
  final hits = <String, int>{};
  String status = 'Tayyorlanmoqda…';
  String? myIp;
  double threshold = -40;
  bool sending = false;
  double? progress;

  @override
  void initState() {
    super.initState();
    start();
  }

  void say(String s) {
    if (mounted) setState(() => status = s);
  }

  Future<void> start() async {
    try {
      if (Platform.isAndroid) {
        await [
          Permission.bluetoothScan,
          Permission.bluetoothAdvertise,
          Permission.bluetoothConnect,
          Permission.locationWhenInUse,
        ].request();
      }
      await loadGallery();
      final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
      server.listen(receive);
      await FlutterBluePlus.adapterState.firstWhere((s) => s == BluetoothAdapterState.on);
      await advertise();
      Timer.periodic(const Duration(seconds: 5), (_) => advertise());
      FlutterBluePlus.onScanResults.listen(onScan);
      await FlutterBluePlus.startScan(
          withServices: [Guid(serviceId)],
          continuousUpdates: true,
          androidScanMode: AndroidScanMode.lowLatency);
      say('Rasm tanlang va telefonlarni yaqinlashtiring');
    } catch (e) {
      say('Xato: $e');
    }
  }

  Future<void> loadGallery() async {
    final perm = await PhotoManager.requestPermissionExtend();
    if (!perm.hasAccess) return say('Galereyaga ruxsat berilmagan');
    final albums = await PhotoManager.getAssetPathList(onlyAll: true, type: RequestType.common);
    if (albums.isEmpty) return;
    final list = await albums.first.getAssetListRange(start: 0, end: await albums.first.assetCountAsync);
    setState(() => assets = list);
  }

  Future<String?> localIp() async {
    final nets = await NetworkInterface.list(type: InternetAddressType.IPv4);
    // Wi-Fi yoki hotspot interfeysi (mobil internet emas)
    for (final n in nets) {
      if (RegExp(r'^(wlan|en0|ap|swlan|bridge|softap)').hasMatch(n.name)) {
        return n.addresses.first.address;
      }
    }
    return null;
  }

  Future<void> advertise() async {
    final ip = await localIp();
    if (ip == null) return say('Wi-Fi yoki hotspotga ulaning');
    if (ip == myIp) return;
    final bytes = Uint8List.fromList(ip.split('.').map(int.parse).toList());
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final ble = FlutterBlePeripheral();
    await ble.stop();
    // iOS faqat nom yubora oladi, Android esa manufacturer data
    await ble.start(
      advertiseData: Platform.isIOS
          ? AdvertiseData(serviceUuid: serviceId, localName: 'QS$hex')
          : AdvertiseData(serviceUuid: serviceId, manufacturerId: 0xFFFF, manufacturerData: bytes),
      advertiseSettings: AdvertiseSettings(connectable: false, timeout: 0),
    );
    myIp = ip;
  }

  String? peerIp(AdvertisementData d) {
    final m = d.manufacturerData[0xFFFF];
    if (m != null && m.length == 4) return m.join('.');
    final n = d.advName;
    if (n.length == 10 && n.startsWith('QS')) {
      return [for (var i = 2; i < 10; i += 2) int.parse(n.substring(i, i + 2), radix: 16)].join('.');
    }
    return null;
  }

  void onScan(List<ScanResult> results) {
    for (final r in results) {
      final ip = peerIp(r.advertisementData);
      if (ip == null) continue;
      if (r.rssi < threshold || r.rssi >= 20) {
        hits[ip] = 0;
        continue;
      }
      hits[ip] = (hits[ip] ?? 0) + 1;
      if (hits[ip]! < 3) continue; // tasodifiy sakrashlardan himoya
      near[ip] = DateTime.now();
      if (selected.isNotEmpty && !sending) send(ip);
    }
  }

  Future<void> send(String ip) async {
    sending = true;
    HapticFeedback.heavyImpact();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    final queue = selected.toList();
    try {
      for (var i = 0; i < queue.length; i++) {
        final a = queue[i];
        say('Yuborilmoqda ${i + 1}/${queue.length}');
        final file = await a.originFile; // asl sifat
        if (file == null) throw 'Fayl ochilmadi';
        final size = await file.length();
        final req = await client.postUrl(Uri(
            scheme: 'http', host: ip, port: port, path: '/f',
            queryParameters: {
              'n': file.uri.pathSegments.last,
              'v': a.type == AssetType.video ? '1' : '0',
            }));
        req.contentLength = size;
        var done = 0;
        await req.addStream(file.openRead().map((c) {
          done += c.length;
          if (mounted) setState(() => progress = done / size);
          return c;
        }));
        final res = await req.close();
        await res.drain();
        if (res.statusCode != 200) throw 'Qabul qilinmadi (${res.statusCode})';
        selected.remove(a);
      }
      HapticFeedback.mediumImpact();
      say('Yuborildi ✓');
    } catch (e) {
      say('Yuborilmadi: $e');
      await Future.delayed(const Duration(seconds: 3));
    } finally {
      client.close();
      sending = false;
      if (mounted) setState(() => progress = null);
    }
  }

  Future<void> receive(HttpRequest req) async {
    final ip = req.connectionInfo?.remoteAddress.address;
    final seen = near[ip];
    // Faqat yaqinda 1–2 sm atrofida ko'ringan telefondan qabul qilinadi.
    // Ko'p fayl yuborilayotganda ruxsat har faylda yangilanadi.
    if (req.method != 'POST' || seen == null || DateTime.now().difference(seen).inSeconds > 30) {
      req.response.statusCode = 403;
      await req.response.close();
      return;
    }
    Directory? dir;
    try {
      final name = (req.uri.queryParameters['n'] ?? 'file').split(RegExp(r'[/\\]')).last;
      dir = await Directory.systemTemp.createTemp('qs');
      final file = File('${dir.path}/$name');
      say('Qabul qilinmoqda: $name');
      await req.cast<List<int>>().pipe(file.openWrite());
      if (await file.length() != req.contentLength) throw 'Uzatish uzildi';
      near[ip!] = DateTime.now();
      if (req.uri.queryParameters['v'] == '1') {
        await PhotoManager.editor.saveVideo(file, title: name);
      } else {
        await PhotoManager.editor.saveImageWithPath(file.path, title: name);
      }
      await loadGallery();
      say('Galereyaga saqlandi ✓');
    } catch (e) {
      req.response.statusCode = 500;
      say('Qabul xatosi: $e');
    } finally {
      await req.response.close();
      await dir?.delete(recursive: true);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: Text(selected.isEmpty ? 'QuickShare' : '${selected.length} ta tanlandi'),
          actions: [
            if (selected.isNotEmpty)
              IconButton(onPressed: () => setState(selected.clear), icon: const Icon(Icons.close)),
          ],
        ),
        body: GridView.builder(
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3, mainAxisSpacing: 2, crossAxisSpacing: 2),
          itemCount: assets.length,
          itemBuilder: (_, i) {
            final a = assets[i];
            final on = selected.contains(a);
            return GestureDetector(
              onTap: () {
                if (!sending) setState(() => on ? selected.remove(a) : selected.add(a));
              },
              child: Stack(fit: StackFit.expand, children: [
                FutureBuilder<Uint8List?>(
                  future: thumbs[a.id] ??= a.thumbnailDataWithSize(const ThumbnailSize.square(250)),
                  builder: (_, s) => s.data == null
                      ? const ColoredBox(color: Colors.white10)
                      : Image.memory(s.data!, fit: BoxFit.cover),
                ),
                if (a.type == AssetType.video)
                  const Positioned(left: 4, bottom: 4, child: Icon(Icons.videocam, size: 20)),
                if (on)
                  const ColoredBox(color: Color(0x882F6BFF), child: Icon(Icons.check_circle, size: 36)),
              ]),
            );
          },
        ),
        bottomNavigationBar: SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (progress != null) LinearProgressIndicator(value: progress),
            Padding(padding: const EdgeInsets.all(8), child: Text(status)),
            Slider(
              min: -60, max: -20, value: threshold,
              label: 'Sezgirlik ${threshold.round()}', divisions: 40,
              onChanged: (v) => setState(() => threshold = v),
            ),
          ]),
        ),
      );
}
