import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'chat.dart';
import 'drive_backup.dart';
import 'store.dart';

/// Phone-to-phone sync over the home Wi-Fi: no Google account, no size limit, original quality.
/// Every phone serves its photos/videos/records to phones that know the same family code,
/// and "Get from other phone" pulls whatever this phone is missing (works in both directions).
class LanSync extends ChangeNotifier {
  LanSync._();
  static final LanSync i = LanSync._();
  static const port = 47653, beaconPort = 47654;

  HttpServer? _server;
  RawDatagramSocket? _beacon;
  Timer? _beaconTimer, _tick;
  String? _tok;
  String status = '';
  bool busy = false;
  List<String> addresses = [];

  String get myAddress => addresses.isEmpty ? '' : '${addresses.first}:$port';

  Future<String> _hash(String code) async {
    final h = await Sha256().hash(utf8.encode('little-one-lan:$code'));
    return h.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<bool> _ensureTok() async {
    if (!Chat.i.paired) return false;
    _tok ??= await _hash(Chat.i.cfg['code'].toString());
    return true;
  }

  /// Called once at app start; keeps trying until the family chat is set up.
  void init() {
    unawaited(start());
    _tick ??= Timer.periodic(const Duration(seconds: 30), (_) async {
      await start();
      await _refreshAddresses();
    });
  }

  Future<void> start() async {
    if (_server != null || !await _ensureTok()) return;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, port, shared: true);
    } catch (_) {
      return;
    }
    _server!.listen(_handle, onError: (_) {});
    await _refreshAddresses();
    await _startBeacon();
    notifyListeners();
  }

  Future<void> _refreshAddresses() async {
    final l = <String>[];
    try {
      for (final n in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in n.addresses) {
          if (!a.isLoopback) l.add(a.address);
        }
      }
    } catch (_) {}
    if (!listEquals(l, addresses)) {
      addresses = l;
      notifyListeners();
    }
  }

  Future<void> _startBeacon() async {
    try {
      _beacon = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      _beacon!.broadcastEnabled = true;
      final msg = utf8.encode(jsonEncode({'lo': _tok!.substring(0, 12), 'port': port}));
      _beaconTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        try {
          _beacon?.send(msg, InternetAddress('255.255.255.255'), beaconPort);
        } catch (_) {}
      });
    } catch (_) {}
  }

  // ---------- serving ----------

  Future<void> _handle(HttpRequest r) async {
    try {
      if (r.headers.value('x-lo') != _tok) {
        r.response.statusCode = 403;
      } else if (r.uri.path == '/index') {
        final files = <Map<String, dynamic>>[];
        for (final m in Store.i.list('memories')) {
          final p = m['path'];
          if (p == null) continue;
          final f = File(p.toString());
          if (!f.existsSync()) continue;
          files.add({
            for (final k in ['id', 'caption', 'tag', 'date', 'video', 'doc', 'from', 'reacts'])
              if (m[k] != null) k: m[k],
            'fname': m['fname'] ?? p.toString().split('/').last,
            'size': f.lengthSync(),
          });
        }
        r.response.headers.contentType = ContentType.json;
        r.response.write(jsonEncode({'recs': buildRecords(), 'files': files}));
      } else if (r.uri.path == '/file') {
        final id = r.uri.queryParameters['id'];
        final m = Store.i.list('memories').where((x) => x['id'].toString() == id).firstOrNull;
        final p = m?['path'];
        if (p == null || !File(p.toString()).existsSync()) {
          r.response.statusCode = 404;
        } else {
          final f = File(p.toString());
          r.response.headers.contentLength = f.lengthSync();
          await r.response.addStream(f.openRead());
        }
      } else {
        r.response.statusCode = 404;
      }
    } catch (_) {}
    try {
      await r.response.close();
    } catch (_) {}
  }

  // ---------- fetching ----------

  Future<String?> _find() async {
    RawDatagramSocket? s;
    try {
      s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, beaconPort, reuseAddress: true);
      final tok = _tok!.substring(0, 12);
      final c = Completer<String?>();
      final sub = s.listen((ev) {
        if (ev != RawSocketEvent.read) return;
        final d = s!.receive();
        if (d == null) return;
        try {
          final j = jsonDecode(utf8.decode(d.data));
          if (j['lo'] == tok && !addresses.contains(d.address.address) && !c.isCompleted) c.complete('${d.address.address}:${j['port']}');
        } catch (_) {}
      });
      final r = await c.future.timeout(const Duration(seconds: 8), onTimeout: () => null);
      await sub.cancel();
      s.close();
      return r;
    } catch (_) {
      s?.close();
      return null;
    }
  }

  Future<Map<String, dynamic>> _json(HttpClient cl, String url) async {
    final rq = await cl.getUrl(Uri.parse(url));
    rq.headers.set('x-lo', _tok!);
    final rs = await rq.close();
    if (rs.statusCode != 200) {
      await rs.drain<void>();
      throw 'The other phone refused (${rs.statusCode}) – check that both use the same family code';
    }
    return Map<String, dynamic>.from(jsonDecode(await rs.transform(utf8.decoder).join()) as Map);
  }

  /// Pull everything this phone is missing. [manual] = "192.168.1.5" or "192.168.1.5:47653".
  Future<String?> pull({String? manual}) async {
    if (busy) return null;
    busy = true;
    status = '';
    notifyListeners();
    final cl = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      if (!await _ensureTok()) return 'Join the family chat first (same code on both phones)';
      await start();
      status = 'Looking for the other phone on this Wi‑Fi…';
      notifyListeners();
      final typed = manual?.trim() ?? '';
      final hp = typed.isNotEmpty ? (typed.contains(':') ? typed : '$typed:$port') : await _find();
      if (hp == null) return 'Could not find the other phone. Open Little One on it (same Wi‑Fi), or tap "Type address" and enter the address shown on it.';
      final base = 'http://$hp';
      status = 'Connected – reading what is on the other phone…';
      notifyListeners();
      final idx = await _json(cl, '$base/index');
      mergeRecords(Map<String, dynamic>.from(idx['recs'] as Map));

      final have = Store.i.list('memories').where((m) => m['cloud'] == true || m['path'] != null && File(m['path'].toString()).existsSync()).map((m) => m['id'].toString()).toSet();
      final gone = ((Store.i.d['memGone'] as List?) ?? []).map((e) => e.toString()).toSet();
      final todo = [
        for (final f in (idx['files'] as List))
          if (!have.contains((f as Map)['id'].toString()) && !gone.contains(f['id'].toString())) Map<String, dynamic>.from(f),
      ];
      final dir = Directory('${(await getApplicationDocumentsDirectory()).path}/memories');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      var n = 0, ok = 0;
      for (final f in todo) {
        n++;
        status = 'Getting photo/video $n of ${todo.length}…';
        notifyListeners();
        final id = f['id'].toString();
        final name = (f['fname'] ?? '$id.jpg').toString();
        final file = File('${dir.path}/${id}_${name.replaceAll(RegExp(r'[^\w.\- ]'), '_')}');
        try {
          final rq = await cl.getUrl(Uri.parse('$base/file?id=${Uri.encodeQueryComponent(id)}'));
          rq.headers.set('x-lo', _tok!);
          final rs = await rq.close();
          if (rs.statusCode != 200) {
            await rs.drain<void>();
            continue;
          }
          await rs.pipe(file.openWrite());
          if (file.lengthSync() != (f['size'] as num).toInt()) {
            file.deleteSync(); // cut off half-way: try again next time
            continue;
          }
        } catch (_) {
          try {
            if (file.existsSync()) file.deleteSync();
          } catch (_) {}
          continue;
        }
        final date = (f['date'] ?? '').toString();
        final item = <String, dynamic>{
          'id': id,
          'path': file.path,
          'fname': name,
          'date': date.length >= 10 ? date.substring(0, 10) : date,
          'caption': f['caption'] ?? '',
          'tag': f['tag'] ?? '',
          'video': f['video'] == true,
          if (f['doc'] == true) 'doc': true,
          if (f['from'] != null) 'from': f['from'],
          if (f['reacts'] != null) 'reacts': f['reacts'],
          'remote': true,
        };
        final list = Store.i.list('memories'); // fresh: it may have changed during the download
        final at = list.indexWhere((x) => x['id'].toString() == id);
        if (at >= 0) {
          list[at] = {...list[at], ...item, 'url': null, 'urls': null};
        } else {
          list.add(item);
        }
        Store.i.d['memories'] = list;
        ok++;
        if (ok % 10 == 0) {
          await Store.i.saveQuiet(); // keep progress if the app is closed half-way
        }
      }
      await Store.i.save();
      status = todo.isEmpty ? 'Already up to date ✓' : 'Got $ok of ${todo.length} photos/videos ✓${ok < todo.length ? ' – tap again to fetch the rest' : ''}';
      return null;
    } catch (e) {
      status = '';
      return '$e';
    } finally {
      cl.close(force: true);
      busy = false;
      notifyListeners();
    }
  }
}
