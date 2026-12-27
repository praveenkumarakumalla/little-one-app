import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:record/record.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import 'baby_say.dart';
import 'call.dart';
import 'chat_bg.dart';
import 'clay.dart';

import 'data.dart';
import 'store.dart';
import 'watch.dart';

// ───────────────────────── encryption (runs off the UI thread for files) ─────────────────────────
Future<Uint8List> _enc(List<int> key, List<int> data) async {
  final box = await AesGcm.with256bits().encrypt(data, secretKey: SecretKey(key));
  return Uint8List.fromList(box.concatenation());
}

Future<Uint8List> _dec(List<int> key, List<int> data) async {
  final box = SecretBox.fromConcatenation(data, nonceLength: 12, macLength: 16);
  return Uint8List.fromList(await AesGcm.with256bits().decrypt(box, secretKey: SecretKey(key)));
}

// Big files are encrypted in a background isolate so the screen never freezes.
Future<Uint8List> _encIso(List<int> key, List<int> data) => Isolate.run(() => _enc(key, data));
List<int>? _shrink(Uint8List bytes) {
  final im = img.decodeImage(bytes);
  if (im == null) return null;
  final o = img.bakeOrientation(im);
  final r = (o.width > 2560 || o.height > 2560)
      ? (o.width >= o.height ? img.copyResize(o, width: 2560, interpolation: img.Interpolation.average) : img.copyResize(o, height: 2560, interpolation: img.Interpolation.average))
      : o;
  return img.encodeJpg(r, quality: 92);
}

Future<List<int>?> _shrinkIso(Uint8List b) => Isolate.run(() => _shrink(b));
Future<Uint8List> _decIso(List<int> key, List<int> data) => Isolate.run(() => _dec(key, data));

/// Private family group chat (up to 10 phones).
///
/// Everything — text, photos, videos, documents — is end-to-end encrypted (AES-256-GCM) with a key
/// made from the group code, then passed through the free ntfy.sh relay, which only ever sees
/// scrambled bytes. The relay keeps text ~12 h and files ~3 h, so every phone keeps the full
/// history itself (forever, included in Backup), re-sends anything a member hasn't received yet,
/// and gives the whole history to anyone who joins later.
class Chat extends ChangeNotifier with WidgetsBindingObserver {
  Chat._();
  static final Chat i = Chat._();
  static const relay = 'https://ntfy.sh';
  /// Second free relay: used when ntfy.sh is busy / limits this network, so chat keeps working.
  static const relay2 = 'https://ntfy.envs.net';
  static const maxMembers = 10;
  static const maxFile = 14 * 1024 * 1024;
  /// Memories (photos/videos) up to 50 MB: bigger ones are sent in 12 MB encrypted parts.
  static const maxMem = 50 * 1024 * 1024;
  static const _part = 12 * 1024 * 1024;

  List<int>? _key;
  String? _topic;
  http.Client? _client;
  StreamSubscription<String>? _sub;
  bool _connecting = false;
  int _backoff = 2;
  Future<void> _chain = Future.value();
  final Set<String> _acks = {};
  Timer? _ackTimer, _resendTimer;
  final Set<String> _histDone = {};
  final Set<String> _downloading = {};
  bool pageOpen = false;
  bool appVisible = true;
  bool online = false;
  bool online2 = false;
  String? lastErr; // why we are offline, shown in the chat header
  http.Client? _client2;
  StreamSubscription<String>? _sub2;
  bool _connecting2 = false;
  int _backoff2 = 4;
  bool get isOnline => online || online2;
  String? notice; // e.g. "group is full"

  Map<String, dynamic> get cfg => Map<String, dynamic>.from((Store.i.d['chatCfg'] ?? {}) as Map);
  bool get paired => (cfg['code'] ?? '').toString().isNotEmpty;
  String get me => (cfg['device'] ?? '').toString();
  String get myName => (cfg['name'] ?? '').toString();
  Map<String, Map<String, dynamic>> get members =>
      Map<String, dynamic>.from((cfg['members'] ?? {}) as Map).map((k, v) => MapEntry(k, Map<String, dynamic>.from(v as Map)));
  List<Map<String, dynamic>> get msgs => (Store.i.d['chat'] as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();

  int get unread {
    final seen = (cfg['readAt'] as num?)?.toInt() ?? 0;
    return msgs.where((m) => m['from'] != me && m['from'] != 'sys' && (m['at'] as num) > seen).length;
  }

  // ───────────────────────── shared family records (notes, calendar, growth) ─────────────────────────
  static const syncKeys = ['notes', 'events', 'growth', 'dates'];

  Set<String> _tombs(String k) => ((Store.i.d['tomb_$k'] as List?) ?? []).map((e) => e.toString()).toSet();
  void _tomb(String k, String id) {
    final t = _tombs(k)..add(id);
    final l = t.toList();
    Store.i.d['tomb_$k'] = l.length > 500 ? l.sublist(l.length - 500) : l;
  }

  /// Add a record that came from another family phone (ignored if we already have it or deleted it).
  Future<bool> _gotRecord(String k, Map item) async {
    if (!syncKeys.contains(k)) return false;
    final id = (item['id'] ?? '').toString();
    if (id.isEmpty || _tombs(k).contains(id)) return false;
    if (Store.i.list(k).any((e) => e['id'].toString() == id)) return false;
    final l = (Store.i.d[k] as List? ?? []).toList()..add({...Map<String, dynamic>.from(item), 'remote': true});
    Store.i.d[k] = l;
    return true;
  }

  /// Every phone shares its full lists now and then, so a phone that was off still catches up.
  Future<void> _shareRecords({bool force = false}) async {
    if (!paired) return;
    final last = (cfg['recShared'] as num?)?.toInt() ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && now - last < 6 * 3600 * 1000) return;
    final bundle = <String, dynamic>{};
    for (final k in syncKeys) {
      final items = Store.i.list(k);
      bundle[k] = items.length > 300 ? items.sublist(items.length - 300) : items;
      bundle['tomb_$k'] = _tombs(k).toList();
    }
    if (await _publish({'t': 'recs', 'b': bundle, 'name': myName})) {
      await _saveCfg(cfg..['recShared'] = now);
    }
  }

  // ───────────────────────── lifecycle ─────────────────────────
  Future<void> init() async {
    Store.i.d.putIfAbsent('chat', () => <dynamic>[]);
    WidgetsBinding.instance.addObserver(this);
    if (paired) {
      await _setup();
      unawaited(_connect());
      unawaited(ChatNotify.start());
    }
    _resendTimer = Timer.periodic(const Duration(minutes: 2), (_) => _resend());
    Store.onAdd = (k, item) {
      if (k == 'memories' && item['remote'] != true) unawaited(_shareQueued(item));
      if (syncKeys.contains(k) && item['remote'] != true && paired) unawaited(_publish({'t': 'rec', 'k': k, 'item': {...item, 'by': myName}, 'name': myName}));
    };
    Store.onRemove = (k, id) {
      if (k == 'memories' && paired) unawaited(_publish({'t': 'memdel', 'ref': id, 'name': myName}));
      if (syncKeys.contains(k)) {
        _tomb(k, id);
        if (paired) unawaited(_publish({'t': 'recdel', 'k': k, 'ref': id, 'name': myName}));
      }
    };
  }

  // ───────────────────────── shared family gallery ─────────────────────────
  List<Map<String, dynamic>> get memOut => (Store.i.d['memOut'] as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();

  Future<void> _saveMemOut(List<Map<String, dynamic>> l) async {
    Store.i.d['memOut'] = l.length > 2000 ? l.sublist(l.length - 2000) : l;
    await Store.i.save();
  }

  /// Sends one memory (photo / video) to every phone in the family group.
  // One memory at a time – picking 10 big photos used to start 10 uploads at once and froze the phone.
  Future<void> _shareChain = Future.value();
  Future<void> _shareQueued(Map<String, dynamic> m) => _shareChain = _shareChain.then((_) => shareMemory(m)).catchError((_) => null);

  /// Family copy of a big photo: 2560 px JPEG (~1 MB) so it reaches every phone in seconds.
  /// The 100% original stays on this phone and in Google Drive.
  Future<File> _familyCopy(File f, String id) async {
    final ext = f.path.split('.').last.toLowerCase();
    if (!['jpg', 'jpeg', 'png', 'heic', 'heif', 'webp'].contains(ext) || await f.length() < 2500000) return f;
    try {
      final dir = Directory('${(await getApplicationSupportDirectory()).path}/family');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final out = File('${dir.path}/$id.jpg');
      if (out.existsSync()) return out;
      final bytes = await f.readAsBytes();
      final jpg = await _shrinkIso(bytes);
      if (jpg == null) return f;
      await out.writeAsBytes(jpg);
      return out;
    } catch (_) {
      return f; // HEIC etc. that can't be decoded → send the original
    }
  }

  Future<String?> shareMemory(Map<String, dynamic> m) async {
    if (!paired || m['path'] == null) return 'not paired';
    final orig = File(m['path'].toString());
    if (!orig.existsSync()) return 'missing';
    final f = (m['video'] == true || m['doc'] == true) ? orig : await _familyCopy(orig, m['id'].toString());
    final size = await f.length();
    if (size > maxMem) return 'too big';
    final meta = <String, dynamic>{
      't': 'mem',
      'id': m['id'],
      'name': myName,
      'at': DateTime.now().millisecondsSinceEpoch,
      'caption': m['caption'] ?? '',
      'tag': m['tag'] ?? '',
      'date': m['date'] ?? ymd(DateTime.now()),
      'video': m['video'] == true,
      if (m['doc'] == true) 'doc': true,
      if (m['filter'] != null) 'filter': m['filter'],
      'fname': f.path.split('/').last,
      'size': size,
    };
    final ok = await _publishMem(meta, await f.readAsBytes());
    final l = memOut.where((x) => x['id'] != m['id']).toList()
      ..add({'id': m['id'], 'path': f.path, 'meta': meta, 'at': meta['at'], 'sent': ok, 'pubAt': DateTime.now().millisecondsSinceEpoch, 'gotBy': <String>[]});
    await _saveMemOut(l);
    return null;
  }

  /// Shares every memory on this phone that the family doesn't have yet.
  Future<int> shareAllMemories() async {
    final sent = memOut.map((x) => x['id']).toSet();
    var n = 0;
    for (final m in Store.i.list('memories')) {
      if (m['remote'] == true || sent.contains(m['id'])) continue;
      if (await shareMemory(m) == null) n++;
    }
    return n;
  }

  Future<void> _gotMemory(Map<String, dynamic> m, Map<String, dynamic>? att) async {
    final id = m['id'].toString();
    final parts = (m['parts'] as num?)?.toInt() ?? 1;
    final list = Store.i.list('memories');
    final i = list.indexWhere((x) => x['id'] == id);
    if (i >= 0 && (list[i]['path'] != null || list[i]['cloud'] == true)) {
      _ack(id);
      return;
    }
    Map<String, dynamic> urls = i >= 0 && list[i]['urls'] is Map ? Map<String, dynamic>.from(list[i]['urls'] as Map) : {};
    if (parts > 1 && att != null) urls['${m['part'] ?? 0}'] = att['url'];
    if (parts <= 1 || urls.length >= parts) _ack(id); // tell the sender only when every part is here
    if (i >= 0) {
      if (att == null) return;
      list[i] = parts > 1 ? {...list[i], 'urls': urls, 'parts': parts} : {...list[i], 'url': att['url']};
    } else {
      list.add({
        'id': id,
        'path': null,
        'url': parts > 1 ? null : att?['url'],
        if (parts > 1) 'urls': urls,
        if (parts > 1) 'parts': parts,
        'video': m['video'] == true,
        if (m['doc'] == true) 'doc': true,
        'caption': m['caption'] ?? '',
        'tag': m['tag'] ?? '',
        'date': m['date'] ?? ymd(DateTime.now()),
        if (m['filter'] != null) 'filter': m['filter'],
        'fname': m['fname'] ?? '$id.jpg',
        'from': m['name'] ?? 'Family',
        'remote': true,
      });
      if (!appVisible) unawaited(ChatNotify.show('mem_$id', (m['name'] ?? 'Family').toString(), '${m['doc'] == true ? '📄 added a document' : '🖼️ added a new memory'}${(m['caption'] ?? '').toString().isNotEmpty ? ': ${m['caption']}' : ''}'));
    }
    Store.i.d['memories'] = list;
    await Store.i.save();
    notifyListeners();
    unawaited(downloadMemory(id));
  }

  final Set<String> _memDl = {};
  final Map<String, int> _memTries = {};
  /// A failed download (slow network, relay hiccup) is retried in 15 s, 30 s, 1 min … up to ~1 hour.
  void _retryDownload(String id) {
    final n = (_memTries[id] ?? 0) + 1;
    _memTries[id] = n;
    if (n > 8) return;
    const waits = [15, 30, 60, 120, 300, 600, 900, 1800];
    Timer(Duration(seconds: waits[n - 1]), () => downloadMemory(id));
  }

  Future<void> downloadMemory(String id) async {
    final m = Store.i.list('memories').where((x) => x['id'] == id).firstOrNull;
    if (m == null || m['path'] != null || m['cloud'] == true || _memDl.contains(id)) return;
    final parts = (m['parts'] as num?)?.toInt() ?? 1;
    final urls = m['urls'] is Map ? Map<String, dynamic>.from(m['urls'] as Map) : <String, dynamic>{};
    if (parts > 1 ? urls.length < parts : m['url'] == null) return;
    _memDl.add(id);
    try {
      final b = BytesBuilder(copy: false);
      var good = true;
      for (var k = 0; k < parts && good; k++) {
        final r = await http.get(Uri.parse((parts > 1 ? urls['$k'] : m['url']).toString())).timeout(const Duration(minutes: 6));
        if (r.statusCode != 200) {
          good = false;
          break;
        }
        b.add(await _decIso(_key!, r.bodyBytes));
      }
      if (good) {
        final clear = b.takeBytes();
        final dir = Directory('${(await getApplicationDocumentsDirectory()).path}/memories');
        if (!dir.existsSync()) dir.createSync(recursive: true);
        final safe = (m['fname'] ?? 'memory').toString().replaceAll(RegExp(r'[^\w.\- ]'), '_');
        final f = File('${dir.path}/${id}_$safe');
        await f.writeAsBytes(clear, flush: true);
        Store.i.d['memories'] = Store.i.list('memories').map((x) => x['id'] == id ? {...x, 'path': f.path, 'url': null, 'urls': null} : x).toList();
        await Store.i.save();
        _memTries.remove(id);
        notifyListeners();
      } else {
        _retryDownload(id);
      }
    } catch (_) {
      _retryDownload(id);
    }
    _memDl.remove(id);
  }

  Future<void> _memDeleted(String id) async {
    final m = Store.i.list('memories').where((x) => x['id'] == id).firstOrNull;
    if (m == null) return;
    Store.i.d['memories'] = Store.i.list('memories').where((x) => x['id'] != id).toList();
    Store.i.d['memGone'] = {...((Store.i.d['memGone'] as List?) ?? []), id}.toList();
    await Store.i.save();
    try {
      if (m['path'] != null) File(m['path'].toString()).deleteSync();
    } catch (_) {}
    notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    appVisible = s == AppLifecycleState.resumed;
    if (s == AppLifecycleState.resumed && paired && _sub == null) {
      _backoff = 2;
      unawaited(_connect());
    }
  }

  void setPageOpen(bool v) {
    pageOpen = v;
    if (v) markRead();
  }

  static String normalise(String code) => code.toUpperCase().replaceAll(RegExp('[^A-Z0-9]'), '');

  static String newCode() {
    const abc = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final r = math.Random.secure();
    final s = List.generate(16, (_) => abc[r.nextInt(abc.length)]).join();
    return '${s.substring(0, 4)}-${s.substring(4, 8)}-${s.substring(8, 12)}-${s.substring(12)}';
  }

  Future<void> _saveCfg(Map<String, dynamic> c) async {
    Store.i.d['chatCfg'] = c;
    await Store.i.save();
  }

  Future<void> _setup() async {
    final code = normalise(cfg['code'].toString());
    final h = await Sha256().hash(utf8.encode('little-one-topic:$code'));
    _topic = 'lo_${h.bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    final k = await Sha256().hash(utf8.encode('little-one-key:$code'));
    _key = k.bytes;
  }

  bool get isMaster => cfg['master'] == true;

  Future<void> setMaster(bool v) async {
    await _saveCfg(cfg..['master'] = v);
    notifyListeners();
  }

  Future<void> pair(String code, String name, {bool master = false}) async {
    final c = cfg;
    c['code'] = code;
    c['name'] = name;
    c['master'] = master;
    c['device'] = c['device'] ?? Store.newId();
    c.remove('since');
    c['members'] = <String, dynamic>{};
    c['joinedAt'] = DateTime.now().millisecondsSinceEpoch;
    notice = null;
    await _saveCfg(c);
    await _setup();
    _disconnect();
    _backoff = 2;
    await _connect();
    await _publish({'t': 'join', 'name': name});
    unawaited(ChatNotify.start());
    await _addSys('👋 You joined the family chat as $name');
  }

  Future<void> setName(String n) async {
    await _saveCfg(cfg..['name'] = n);
    await _publish({'t': 'name', 'name': n});
  }

  Future<void> leave() async {
    await _publish({'t': 'leave'});
    unawaited(ChatNotify.stop());
    _disconnect();
    final c = cfg
      ..remove('code')
      ..remove('since')
      ..remove('members');
    await _saveCfg(c);
    _key = null;
    _topic = null;
    notifyListeners();
  }

  Future<void> markRead() async {
    Store.i.d['chatCfg'] = cfg..['readAt'] = DateTime.now().millisecondsSinceEpoch;
    await Store.i.save();
    notifyListeners();
  }

  // ───────────────────────── relay connection (live stream) ─────────────────────────
  void _disconnect() {
    _sub?.cancel();
    _sub = null;
    _client?.close();
    _client = null;
    _sub2?.cancel();
    _sub2 = null;
    _client2?.close();
    _client2 = null;
    online2 = false;
  }

  /// Backup relay stream (same encrypted messages; duplicates are ignored by id).
  Future<void> _connect2() async {
    if (!paired || _topic == null || _sub2 != null || _connecting2) return;
    _connecting2 = true;
    try {
      final since = cfg['since']?.toString() ?? 'all';
      _client2 = http.Client();
      final res = await _client2!.send(http.Request('GET', Uri.parse('$relay2/$_topic/json?since=$since'))).timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) throw 'status ${res.statusCode}';
      online2 = true;
      _backoff2 = 4;
      notifyListeners();
      _sub2 = res.stream.transform(utf8.decoder).transform(const LineSplitter()).listen(
            (line) => _chain = _chain.then((_) => _line(line)).catchError((_) {}),
            onDone: _reconnect2,
            onError: (_) => _reconnect2(),
            cancelOnError: true,
          );
    } catch (_) {
      _reconnect2();
    } finally {
      _connecting2 = false;
    }
  }

  void _reconnect2() {
    _sub2?.cancel();
    _sub2 = null;
    _client2?.close();
    _client2 = null;
    online2 = false;
    notifyListeners();
    if (!paired) return;
    Timer(Duration(seconds: _backoff2), _connect2);
    _backoff2 = math.min(_backoff2 * 2, 120);
  }

  Future<void> _connect() async {
    unawaited(_connect2());
    if (!paired || _topic == null || _sub != null || _connecting) return;
    _connecting = true;
    try {
      final since = cfg['since']?.toString() ?? 'all';
      _client = http.Client();
      final res = await _client!.send(http.Request('GET', Uri.parse('$relay/$_topic/json?since=$since'))).timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) throw res.statusCode == 429 ? 'busy' : 'status ${res.statusCode}';
      online = true;
      lastErr = null;
      _backoff = 2;
      notifyListeners();
      _sub = res.stream.transform(utf8.decoder).transform(const LineSplitter()).listen(
            (line) => _chain = _chain.then((_) => _line(line)).catchError((_) {}),
            onDone: _reconnect,
            onError: (_) => _reconnect(),
            cancelOnError: true,
          );
      unawaited(_resend());
    } catch (e) {
      lastErr = e == 'busy'
          ? 'main relay is busy – using the backup'
          : e is SocketException || e is TimeoutException || e is http.ClientException
              ? 'no internet on this phone'
              : 'main relay: $e';
      _reconnect();
    } finally {
      _connecting = false;
    }
  }

  void _reconnect() {
    _disconnect();
    online = false;
    notifyListeners();
    if (!paired) return;
    Timer(Duration(seconds: _backoff), _connect);
    _backoff = math.min(_backoff * 2, 60);
  }

  Future<void> reconnectNow() async {
    _disconnect();
    _backoff = 2;
    await _connect();
  }

  Future<String> _seal(Map<String, dynamic> m) async => base64Encode(await _enc(_key!, utf8.encode(jsonEncode(m))));

  Future<Map<String, dynamic>?> _open(String s) async {
    try {
      return Map<String, dynamic>.from(jsonDecode(utf8.decode(await _dec(_key!, base64Decode(s)))) as Map);
    } catch (_) {
      return null;
    }
  }

  Future<bool> _publish(Map<String, dynamic> m) async {
    if (_topic == null || _key == null) return false;
    try {
      final body = await _seal({...m, 'from': me});
      try {
        final r = await http.post(Uri.parse('$relay/$_topic'), body: body).timeout(const Duration(seconds: 20));
        if (r.statusCode == 200) return true;
      } catch (_) {}
      // main relay failed or is busy → backup relay
      final r2 = await http.post(Uri.parse('$relay2/$_topic'), body: body).timeout(const Duration(seconds: 20));
      return r2.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// A memory up to 50 MB: one upload, or several 12 MB parts that the other phones join back together.
  Future<bool> _publishMem(Map<String, dynamic> meta, List<int> bytes) async {
    if (bytes.length <= maxFile) return _publishFile(meta, bytes);
    final n = (bytes.length / _part).ceil();
    var ok = true;
    for (var k = 0; k < n; k++) {
      final end = math.min(bytes.length, (k + 1) * _part);
      ok = await _publishFile({...meta, 'part': k, 'parts': n}, bytes.sublist(k * _part, end)) && ok;
    }
    return ok;
  }

  /// Cute emoji reaction on a memory; shown on every family phone.
  Future<void> reactMemory(String id, String emoji) async {
    _applyReact(id, emoji, myName.isEmpty ? 'Me' : myName);
    await Store.i.save();
    notifyListeners();
    if (paired) unawaited(_publish({'t': 'memreact', 'ref': id, 'e': emoji, 'name': myName}));
  }

  void _applyReact(String id, String emoji, String who) {
    Store.i.d['memories'] = Store.i.list('memories').map((x) {
      if (x['id'] != id) return x;
      final r = x['reacts'] is Map ? Map<String, dynamic>.from(x['reacts'] as Map) : <String, dynamic>{};
      final l = ((r[emoji] as List?) ?? []).map((e) => e.toString()).toList();
      if (!l.contains(who)) l.add(who);
      r[emoji] = l;
      return {...x, 'reacts': r};
    }).toList();
  }

  /// Encrypted file upload; [meta] travels (encrypted) as the message text.
  Future<bool> _publishFile(Map<String, dynamic> meta, List<int> bytes) async {
    if (_topic == null || _key == null) return false;
    try {
      final blob = await _encIso(_key!, bytes);
      final sealed = await _seal({...meta, 'from': me});
      final headers = {'Filename': '${meta['id'] ?? 'f'}.bin', 'Message': sealed};
      try {
        final r = await http.put(Uri.parse('$relay/$_topic'), body: blob, headers: headers).timeout(const Duration(minutes: 4));
        if (r.statusCode == 200) return true;
      } catch (_) {}
      final r2 = await http.put(Uri.parse('$relay2/$_topic'), body: blob, headers: headers).timeout(const Duration(minutes: 4));
      return r2.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  // ───────────────────────── incoming ─────────────────────────
  Future<void> _line(String line) async {
    if (line.trim().isEmpty) return;
    final ev = jsonDecode(line) as Map;
    if (ev['event'] == 'open') {
      online = true;
      notifyListeners();
      return;
    }
    if (ev['event'] != 'message') return;
    final c = cfg;
    final t = (ev['time'] as num?)?.toInt() ?? 0;
    if (t > 0) c['since'] = '${t - 5}';
    Store.i.d['chatCfg'] = c;
    final m = await _open((ev['message'] ?? '').toString());
    if (m == null) return;
    final from = (m['from'] ?? '').toString();
    if (from.isEmpty || from == me) return;
    final att = ev['attachment'] is Map ? Map<String, dynamic>.from(ev['attachment'] as Map) : null;
    final mem = members;
    final type = m['t'];
    if (type == 'leave') {
      final n = mem[from]?['name'] ?? 'Someone';
      mem.remove(from);
      _setMembers(mem);
      await _addSys('👋 $n left the chat');
      return;
    }
    final known = mem.containsKey(from);
    mem[from] = {...?mem[from], 'name': m['name'] ?? mem[from]?['name'] ?? 'Family', 'seen': DateTime.now().millisecondsSinceEpoch, 'joined': mem[from]?['joined'] ?? (m['at'] ?? DateTime.now().millisecondsSinceEpoch)};
    _setMembers(mem);

    switch (type) {
      case 'join':
        unawaited(_shareRecords(force: true));
        if (!known) await _addSys('👋 ${m['name']} joined the family chat');
        _histDone.remove(from);
        Timer(Duration(seconds: 3 + math.Random().nextInt(18)), () => _sendHistory(from));
        break;
      case 'name':
        break;
      case 'mem':
        await _gotMemory(m, att);
        break;
      case 'memdel':
        await _memDeleted(m['ref'].toString());
        break;
      case 'memreact':
        _applyReact(m['ref'].toString(), m['e'].toString(), (m['name'] ?? 'Family').toString());
        await Store.i.save();
        notifyListeners();
        break;
      case 'rec':
        if (await _gotRecord(m['k'].toString(), Map.from(m['item'] as Map))) await Store.i.save();
        break;
      case 'recdel':
        {
          final k = m['k'].toString(), id = m['ref'].toString();
          if (syncKeys.contains(k)) {
            _tomb(k, id);
            Store.i.d[k] = (Store.i.d[k] as List? ?? []).where((e) => (e as Map)['id'].toString() != id).toList();
            await Store.i.save();
          }
        }
        break;
      case 'recs':
        {
          final b = Map<String, dynamic>.from(m['b'] as Map);
          var changed = false;
          for (final k in syncKeys) {
            for (final id in ((b['tomb_$k'] as List?) ?? [])) {
              _tomb(k, id.toString());
              final before = (Store.i.d[k] as List? ?? []).length;
              Store.i.d[k] = (Store.i.d[k] as List? ?? []).where((e) => (e as Map)['id'].toString() != id.toString()).toList();
              if ((Store.i.d[k] as List).length != before) changed = true;
            }
            for (final it in ((b[k] as List?) ?? [])) {
              if (await _gotRecord(k, Map.from(it as Map))) changed = true;
            }
          }
          if (changed) await Store.i.save();
        }
        break;
      case 'ack':
        final ref = (m['ref'] as List).map((e) => e.toString()).toSet();
        final mo = memOut;
        if (mo.any((x) => ref.contains(x['id']))) {
          await _saveMemOut(mo.map((x) {
            if (!ref.contains(x['id'])) return x;
            final g = ((x['gotBy'] as List?) ?? []).map((e) => e.toString()).toSet()..add(from);
            return {...x, 'gotBy': g.toList()};
          }).toList());
        }
        await _store(msgs.map((x) {
          if (x['from'] != me || !ref.contains(x['id'])) return x;
          final g = ((x['gotBy'] as List?) ?? []).map((e) => e.toString()).toSet()..add(from);
          return {...x, 'gotBy': g.toList()};
        }).toList());
        break;
      case 'react':
        await _store(msgs.map((x) {
          if (x['id'] != m['ref']) return x;
          final r = Map<String, dynamic>.from((x['reacts'] ?? {}) as Map);
          if ((m['e'] ?? '').toString().isEmpty) {
            r.remove(from);
          } else {
            r[from] = m['e'];
          }
          return {...x, 'reacts': r};
        }).toList());
        break;
      case 'hist':
        if (m['for'] != me) {
          _histDone.add(m['for'].toString());
        } else if (att != null) {
          await _takeHistory(att['url'].toString());
        }
        break;
      case 'msg':
      case 'file':
        _ack(m['id'].toString());
        final l = msgs;
        final idx = l.indexWhere((x) => x['id'] == m['id']);
        final entry = <String, dynamic>{
          'id': m['id'],
          'from': from,
          'name': m['name'],
          'at': m['at'],
          'kind': m['kind'] ?? 'text',
          'text': m['text'] ?? '',
          if (m['fname'] != null) 'fname': m['fname'],
          if (m['size'] != null) 'size': m['size'],
          if (m['clip'] != null) 'clip': m['clip'],
          if (m['room'] != null) 'room': m['room'],
          if (m['video'] != null) 'video': m['video'],
          if (m['reply'] != null) 'reply': m['reply'],
          if (m['dur'] != null) 'dur': m['dur'],
          if (att != null) 'url': att['url'],
        };
        if (idx < 0) {
          l.add(entry);
          l.sort((a, b) => (a['at'] as num).compareTo((b['at'] as num)));
          await _store(l);
          // "Baby says" from the master phone: speak it out loud here
          final at = (m['at'] as num?)?.toInt() ?? 0;
          if (entry['kind'] == 'say' && from != me && DateTime.now().millisecondsSinceEpoch - at < 10 * 60 * 1000) {
            unawaited(BabySay.play(entry['text'].toString(), entry['clip']?.toString(), background: !appVisible));
          }
          // a family member is calling – ring
          if (entry['kind'] == 'call' && from != me && DateTime.now().millisecondsSinceEpoch - at < 45 * 1000) {
            unawaited(Calls.incoming(entry, visible: appVisible, context: Calls.nav?.currentContext));
          }
          if (pageOpen && appVisible) {
            await markRead();
          } else if (appVisible) {
            HapticFeedback.vibrate();
          } else {
            unawaited(ChatNotify.show(entry['id'].toString(), (entry['name'] ?? 'Family').toString(), ChatNotify.summary(entry)));
          }
        } else if (att != null && l[idx]['path'] == null) {
          l[idx] = {...l[idx], 'url': att['url'], 'st': null};
          await _store(l);
        }
        if (type == 'file' && att != null) unawaited(download(m['id'].toString()));
        break;
    }
  }

  void _setMembers(Map<String, Map<String, dynamic>> m) => Store.i.d['chatCfg'] = cfg..['members'] = m;

  void _ack(String id) {
    _acks.add(id);
    _ackTimer?.cancel();
    _ackTimer = Timer(const Duration(seconds: 2), () async {
      final ids = _acks.toList();
      _acks.clear();
      if (ids.isNotEmpty) await _publish({'t': 'ack', 'ref': ids, 'name': myName});
    });
  }

  static Future<Directory> _mediaDir() async {
    final d = Directory('${(await getApplicationDocumentsDirectory()).path}/chat_media');
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  /// Fetch + decrypt a photo / video / document.
  Future<void> download(String id) async {
    final m = msgs.where((x) => x['id'] == id).firstOrNull;
    if (m == null || m['url'] == null || m['path'] != null || _downloading.contains(id)) return;
    _downloading.add(id);
    await _patch(id, {'st': 'dl'});
    try {
      final r = await http.get(Uri.parse(m['url'].toString())).timeout(const Duration(minutes: 4));
      if (r.statusCode != 200) throw 'gone';
      final clear = await _decIso(_key!, r.bodyBytes);
      final safe = (m['fname'] ?? 'file').toString().replaceAll(RegExp(r'[^\w.\- ]'), '_');
      final f = File('${(await _mediaDir()).path}/${id}_$safe');
      await f.writeAsBytes(clear, flush: true);
      await _patch(id, {'path': f.path, 'st': null});
    } catch (_) {
      await _patch(id, {'st': 'wait'}); // the sender's phone will send it again
    }
    _downloading.remove(id);
  }

  Future<void> _sendHistory(String forDev) async {
    if (_histDone.contains(forDev) || !paired) return;
    _histDone.add(forDev);
    final l = msgs.where((x) => x['from'] != 'sys').toList();
    if (l.isEmpty) return;
    final hist = l.length > 3000 ? l.sublist(l.length - 3000) : l;
    final slim = hist.map((x) => {for (final k in ['id', 'from', 'name', 'at', 'kind', 'text', 'fname', 'size', 'reacts', 'clip', 'room', 'video']) if (x[k] != null) k: x[k]}).toList();
    final mem = members..[me] = {'name': myName, 'seen': DateTime.now().millisecondsSinceEpoch, 'joined': cfg['joinedAt'] ?? 0};
    await _publishFile({'t': 'hist', 'for': forDev, 'name': myName}, utf8.encode(jsonEncode({'msgs': slim, 'members': mem})));
  }

  Future<void> _takeHistory(String url) async {
    try {
      final r = await http.get(Uri.parse(url)).timeout(const Duration(minutes: 2));
      if (r.statusCode != 200) return;
      final clear = await _decIso(_key!, r.bodyBytes);
      final h = jsonDecode(utf8.decode(clear)) as Map;
      final mem = members;
      (h['members'] as Map).forEach((k, v) {
        if (k != me) mem[k.toString()] = Map<String, dynamic>.from(v as Map);
      });
      _setMembers(mem);
      final l = msgs;
      final ids = l.map((x) => x['id']).toSet();
      var n = 0;
      for (final x in (h['msgs'] as List)) {
        final mm = Map<String, dynamic>.from(x as Map);
        if (ids.contains(mm['id'])) continue;
        if (mm['kind'] != 'text' && mm['kind'] != 'status' && mm['kind'] != 'join') mm['st'] = 'old';
        l.add(mm);
        n++;
      }
      l.sort((a, b) => (a['at'] as num).compareTo((b['at'] as num)));
      await _store(l);
      if (n > 0) await _addSys('📜 $n earlier messages received');
      if (mem.length + 1 > maxMembers) {
        notice = 'This group already has $maxMembers members, so you were not added.';
        await leave();
      }
    } catch (_) {}
  }

  // ───────────────────────── outgoing ─────────────────────────
  Future<void> _store(List<Map<String, dynamic>> l) async {
    Store.i.d['chat'] = l.length > 50000 ? l.sublist(l.length - 50000) : l;
    await Store.i.save();
    notifyListeners();
  }

  Future<void> _patch(String id, Map<String, dynamic> f) async => _store(msgs.map((x) => x['id'] == id ? {...x, ...f} : x).toList());

  Future<void> _addSys(String t) async {
    final l = msgs..add({'id': Store.newId(), 'from': 'sys', 'kind': 'sys', 'text': t, 'at': DateTime.now().millisecondsSinceEpoch});
    await _store(l);
  }

  Future<void> deleteLocal(String id) async => _store(msgs.where((x) => x['id'] != id).toList());

  Future<void> send(String text, {String kind = 'text', Map<String, dynamic>? extra}) async {
    text = text.trim();
    if (text.isEmpty || !paired) return;
    if (text.length > 1500) text = text.substring(0, 1500);
    final m = <String, dynamic>{'id': Store.newId(), 'from': me, 'name': myName, 'text': text, 'at': DateTime.now().millisecondsSinceEpoch, 'kind': kind, ...?extra};
    await _store(msgs..add({...m, 'sent': false}));
    final ok = await _publish({'t': 'msg', ...m});
    if (ok) await _patch(m['id'].toString(), {'sent': true, 'pubAt': DateTime.now().millisecondsSinceEpoch});
  }

  static String kindOf(String path) {
    final e = path.split('.').last.toLowerCase();
    if (['jpg', 'jpeg', 'png', 'webp', 'heic', 'gif'].contains(e)) return 'image';
    if (['mp4', 'mov', '3gp', 'mkv', 'webm', 'm4v'].contains(e)) return 'video';
    if (['m4a', 'aac', 'ogg', 'opus', 'mp3', 'wav'].contains(e)) return 'voice';
    return 'doc';
  }

  /// Returns an error message, or null.
  Future<String?> sendFile(String srcPath, {String caption = '', Map<String, dynamic>? extra}) async {
    if (!paired) return 'Join the chat first';
    final src = File(srcPath);
    final size = await src.length();
    final fname = srcPath.split('/').last;
    if (size > maxFile) return '$fname is ${(size / 1048576).toStringAsFixed(1)} MB. Max is 14 MB — trim the video or send a smaller file.';
    final id = Store.newId();
    final local = await src.copy('${(await _mediaDir()).path}/${id}_${fname.replaceAll(RegExp(r'[^\w.\- ]'), '_')}');
    final m = <String, dynamic>{'id': id, 'from': me, 'name': myName, 'text': caption, 'at': DateTime.now().millisecondsSinceEpoch, 'kind': kindOf(fname), 'fname': fname, 'size': size, ...?extra};
    await _store(msgs..add({...m, 'path': local.path, 'sent': false}));
    final ok = await _publishFile({'t': 'file', ...m}, await local.readAsBytes());
    if (ok) await _patch(id, {'sent': true, 'pubAt': DateTime.now().millisecondsSinceEpoch});
    return null; // if it could not go now, it is re-sent automatically
  }

  Future<void> react(String id, String emoji) async {
    final x = msgs.where((e) => e['id'] == id).firstOrNull;
    if (x == null) return;
    final r = Map<String, dynamic>.from((x['reacts'] ?? {}) as Map);
    final e = r[me] == emoji ? '' : emoji;
    if (e.isEmpty) {
      r.remove(me);
    } else {
      r[me] = e;
    }
    await _patch(id, {'reacts': r});
    await _publish({'t': 'react', 'ref': id, 'e': e, 'name': myName});
  }

  bool deliveredAll(Map<String, dynamic> m) {
    final got = ((m['gotBy'] as List?) ?? []).toSet();
    final stale = DateTime.now().millisecondsSinceEpoch - 3 * 86400000;
    final others = members.entries
        .where((e) => ((e.value['joined'] as num?) ?? 0) <= (m['at'] as num) + 600000 && ((e.value['seen'] as num?) ?? 0) > stale)
        .map((e) => e.key);
    if (others.isEmpty) return m['got'] == true;
    return others.every(got.contains);
  }

  int deliveredCount(Map<String, dynamic> m) => ((m['gotBy'] as List?) ?? []).where((d) => members.containsKey(d)).length;

  /// Re-send what members haven't confirmed (the relay forgets text after ~12 h, files after ~3 h).
  Future<void> _resend() async {
    if (!paired || !isOnline) return;
    unawaited(_shareRecords());
    final now = DateTime.now().millisecondsSinceEpoch;
    var budget = 8;
    for (final x in msgs) {
      if (budget <= 0) break;
      if (x['from'] != me || x['kind'] == 'sys') continue;
      if (now - (x['at'] as num) > 7 * 86400000) continue;
      final isFile = x['path'] != null && x['kind'] != 'text' && x['kind'] != 'status' && x['kind'] != 'join';
      final pub = (x['pubAt'] as num?)?.toInt() ?? 0;
      final due = x['sent'] != true || (!deliveredAll(x) && now - pub > (isFile ? 150 : 480) * 60000);
      if (!due) continue;
      budget--;
      final meta = {for (final k in ['id', 'name', 'text', 'at', 'kind', 'fname', 'size', 'clip', 'room', 'video', 'reply', 'dur']) if (x[k] != null) k: x[k]};
      bool ok;
      if (isFile) {
        final f = File(x['path'].toString());
        if (!f.existsSync()) continue;
        ok = await _publishFile({'t': 'file', ...meta}, await f.readAsBytes());
      } else {
        ok = await _publish({'t': 'msg', ...meta});
      }
      if (ok) await _patch(x['id'].toString(), {'sent': true, 'pubAt': now});
    }
    // shared memories: re-upload until every family phone has them (up to 7 days)
    final mo = memOut;
    var changed = false;
    for (var i = 0; i < mo.length && budget > 0; i++) {
      final x = mo[i];
      if (now - ((x['at'] as num?)?.toInt() ?? 0) > 7 * 86400000) continue;
      final pub = (x['pubAt'] as num?)?.toInt() ?? 0;
      if (x['sent'] == true && (deliveredAll(x) || now - pub < 150 * 60000)) continue;
      final f = File(x['path'].toString());
      if (!f.existsSync()) continue;
      budget--;
      final ok = await _publishMem(Map<String, dynamic>.from(x['meta'] as Map), await f.readAsBytes());
      if (ok) {
        mo[i] = {...x, 'sent': true, 'pubAt': now};
        changed = true;
      }
    }
    if (changed) await _saveMemOut(mo);
    // finish any memory downloads that were waiting
    for (final m in Store.i.list('memories')) {
      if (m['path'] == null && (m['url'] != null || m['urls'] != null)) unawaited(downloadMemory(m['id'].toString()));
    }
  }
}

// ───────────────────────── quick messages + emojis ─────────────────────────
const quickMsgs = [
  '🍼 పాలు పట్టాను',
  '😴 పాప పడుకుంది',
  '😊 పాప లేచింది',
  '🧷 డైపర్ మార్చాను',
  '😢 పాప ఏడుస్తోంది, రా',
  '📞 కాల్ చెయ్',
  '🛒 డైపర్లు తెచ్చేయ్',
  '🏠 బయలుదేరాను',
  '❤️ Love you',
];

const reactEmojis = ['❤️', '😂', '😍', '👍', '🙏', '😢'];

const emojiSets = <String, String>{
  '😊': '😀 😃 😄 😁 😆 😅 🤣 😂 🙂 😉 😊 😇 🥰 😍 🤩 😘 😗 😚 😙 🥲 😋 😛 😜 🤪 😝 🤗 🤭 🤫 🤔 🤐 🤨 😐 😑 😶 😏 😒 🙄 😬 😌 😔 😪 🤤 😴 😷 🤒 🤕 🤢 🥵 🥶 🥴 😵 🤯 🥳 😎 🤓 😕 😟 🙁 😮 😯 😲 😳 🥺 😦 😧 😨 😰 😥 😢 😭 😱 😖 😣 😞 😓 😩 😫 🥱 😤 😡 😠',
  '❤️': '❤️ 🧡 💛 💚 💙 💜 🤎 🖤 🤍 💖 💗 💓 💞 💕 💘 💝 💟 ❣️ 💌 💋 🫶 😻 💐 🌹 🌸 🌺 🌷 🌼 🌻',
  '👶': '👶 🍼 🧸 🧷 🛁 🛏️ 🍭 🎀 🎁 🎈 🎉 🎊 🎂 🍰 👧 👦 👩 👨 👪 👨‍👩‍👧 👩‍🍼 👨‍🍼 🤱 👵 👴 🤰 👣 🌙 ⭐ 🌟 ✨ ☀️ 🌈 🦋 🐣 🐥 🐰 🐻 🐼 🐶 🐱 🦄',
  '🙏': '🙏 👍 👎 👏 🙌 👐 🤲 🤝 ✌️ 🤞 🤟 👌 🤌 👋 🤚 ✋ 🖐️ 💪 ☝️ 👆 👇 👈 👉 🫡 🫂 💯 ✅ ❌ ⚠️ ❓ ❗ 🔔 📞 📷 📍 🕉️ 🪔 🛕 🙇',
  '🍛': '🍛 🍚 🥘 🍲 🥗 🍞 🥛 ☕ 🍵 🧃 🥤 🍉 🍌 🍎 🍇 🥭 🍊 🥥 🍪 🍫 🍬 🍦 🧁 🍕 🍔 🍟 🌶️ 🧄 🥚 🍯',
  '🚗': '🏠 🏥 🏫 🛒 🚗 🛵 🚌 🚕 ✈️ 🚆 💊 🌡️ 💉 🩺 🩹 🧴 🧼 🪥 🧺 👕 👗 🧦 🧢 ☂️ 💰 📅 ⏰ 🎵 🎶 📖',
};

String babyStatus() {
  final s = Store.i;
  String t(DateTime? d) => d == null ? '–' : hm(d);
  return '👶 ${s.babyName} now:\n🍼 Last feed ${t(s.last('feeds'))} (${s.countToday('feeds')} today)\n🧷 Last nappy ${t(s.last('nappies'))} (${s.countToday('nappies')} today)\n🌤️ Woke at ${t(s.last('sleeps'))}\n😢 Cries today: ${s.countCries()}';
}

String _size(num b) => b >= 1048576 ? '${(b / 1048576).toStringAsFixed(1)} MB' : '${(b / 1024).ceil()} KB';

// ───────────────────────── UI ─────────────────────────
class ChatPage extends StatefulWidget {
  const ChatPage({super.key});
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool emojis = false;
  String emojiTab = emojiSets.keys.first;
  bool sending = false;
  Map<String, dynamic>? replyTo; // swipe a message to answer it
  final AudioRecorder _rec = AudioRecorder();
  bool recording = false, _watchWasOn = false;
  DateTime? recStart;
  Timer? recTick;
  String? _recPath;

  @override
  void initState() {
    super.initState();
    Chat.i.setPageOpen(true);
    _focus.addListener(() {
      if (_focus.hasFocus && emojis) setState(() => emojis = false);
    });
    _text.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    Chat.i.setPageOpen(false);
    recTick?.cancel();
    if (recording) unawaited(_rec.cancel());
    _rec.dispose();
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  static String snippet(Map<String, dynamic> m) {
    final t = (m['text'] ?? '').toString();
    switch (m['kind']) {
      case 'image':
        return '📷 Photo${t.isEmpty ? '' : ': $t'}';
      case 'video':
        return '🎬 Video${t.isEmpty ? '' : ': $t'}';
      case 'voice':
        return '🎤 Voice message';
      case 'doc':
        return '📄 ${m['fname'] ?? 'File'}';
      default:
        return t.length > 90 ? '${t.substring(0, 90)}…' : t;
    }
  }

  Map<String, dynamic>? _replyExtra() {
    final r = replyTo;
    if (r == null) return null;
    return {'reply': {'id': r['id'], 'name': r['from'] == Chat.i.me ? 'You' : r['name'], 'text': snippet(r)}};
  }

  // ───── voice messages ─────
  Future<void> _startRec() async {
    if (!await _rec.hasPermission()) {
      _snack('Allow the microphone to send voice messages');
      return;
    }
    // the cry listener uses the microphone too – pause it while recording
    _watchWasOn = SleepWatch.i.on;
    if (_watchWasOn) await SleepWatch.i.stop(remember: false);
    final dir = await getTemporaryDirectory();
    _recPath = '${dir.path}/voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
    try {
      await _rec.start(const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 64000, sampleRate: 44100, numChannels: 1), path: _recPath!);
    } catch (e) {
      _snack('Could not start recording');
      if (_watchWasOn) unawaited(SleepWatch.i.start());
      return;
    }
    HapticFeedback.mediumImpact();
    setState(() {
      recording = true;
      recStart = DateTime.now();
    });
    recTick = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted) return;
      setState(() {});
      if (DateTime.now().difference(recStart!).inMinutes >= 5) _stopRec(send: true); // 5 minutes max
    });
  }

  Future<void> _stopRec({required bool send}) async {
    recTick?.cancel();
    final secs = recStart == null ? 0 : DateTime.now().difference(recStart!).inSeconds;
    String? path;
    try {
      path = send ? await _rec.stop() : null;
      if (!send) await _rec.cancel();
    } catch (_) {}
    if (_watchWasOn) unawaited(SleepWatch.i.start());
    if (!mounted) return;
    setState(() => recording = false);
    if (!send || path == null || secs < 1) {
      if (send && secs < 1) _snack('Hold on a little longer to record');
      return;
    }
    HapticFeedback.selectionClick();
    final extra = {'dur': secs, ...?_replyExtra()};
    setState(() => replyTo = null);
    final err = await Chat.i.sendFile(path, extra: extra);
    if (err != null && mounted) _snack(err);
  }

  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Chat.i,
      builder: (context, _) => Chat.i.paired ? _chat(context) : const _PairView(),
    );
  }

  void _insertEmoji(String e) {
    final t = _text.text, sel = _text.selection;
    final at = sel.isValid ? sel.start : t.length;
    final end = sel.isValid ? sel.end : t.length;
    _text.value = TextEditingValue(text: t.replaceRange(at, end, e), selection: TextSelection.collapsed(offset: at + e.length));
  }

  Future<void> _sendPaths(List<String> paths) async {
    setState(() => sending = true);
    for (final p in paths) {
      final err = await Chat.i.sendFile(p);
      if (err != null && mounted) _snack(err);
    }
    if (mounted) setState(() => sending = false);
  }

  void _attach() {
    showModalBottomSheet(
      context: context,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Text('🖼️', style: TextStyle(fontSize: 26)),
            title: const Text('Photos & videos'),
            onTap: () async {
              Navigator.pop(c);
              final l = await ImagePicker().pickMultipleMedia();
              if (l.isNotEmpty) await _sendPaths(l.map((x) => x.path).toList());
            },
          ),
          ListTile(
            leading: const Text('📷', style: TextStyle(fontSize: 26)),
            title: const Text('Take a photo'),
            onTap: () async {
              Navigator.pop(c);
              final x = await ImagePicker().pickImage(source: ImageSource.camera);
              if (x != null) await _sendPaths([x.path]);
            },
          ),
          ListTile(
            leading: const Text('🎥', style: TextStyle(fontSize: 26)),
            title: const Text('Record a video (up to 1 min)'),
            onTap: () async {
              Navigator.pop(c);
              final x = await ImagePicker().pickVideo(source: ImageSource.camera, maxDuration: const Duration(minutes: 1));
              if (x != null) await _sendPaths([x.path]);
            },
          ),
          ListTile(
            leading: const Text('📄', style: TextStyle(fontSize: 26)),
            title: const Text('Document (PDF, report, prescription…)'),
            onTap: () async {
              Navigator.pop(c);
              final l = await openFiles();
              if (l.isNotEmpty) await _sendPaths(l.map((x) => x.path).toList());
            },
          ),
        ]),
      ),
    );
  }

  Widget _chat(BuildContext context) {
    final c = Chat.i, cs = Theme.of(context).colorScheme;
    final l = c.msgs.reversed.toList();
    final n = c.members.length + 1;
    return Scaffold(
      appBar: AppBar(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('మన కుటుంబం · Family chat'),
          Text(c.isOnline ? '🔒 $n member${n == 1 ? '' : 's'} · end-to-end encrypted${c.online ? '' : ' · backup relay'}' : '⚠️ Connecting${c.lastErr != null ? ' (${c.lastErr})' : '…'} – messages send by themselves', style: TextStyle(fontSize: 12, color: c.isOnline ? cs.outline : cs.error)),
        ]),
        actions: [
          if (c.paired) IconButton(tooltip: 'Voice call', onPressed: () => Calls.start(context, video: false), icon: const Icon(Icons.call)),
          if (c.paired) IconButton(tooltip: 'Video call', onPressed: () => Calls.start(context, video: true), icon: const Icon(Icons.videocam)),
          IconButton(tooltip: 'Members & settings', onPressed: () => _settings(context), icon: const Icon(Icons.group)),
        ],
      ),
      body: Column(children: [
        Expanded(
          child: l.isEmpty
              ? const Center(child: Padding(padding: EdgeInsets.all(24), child: Text('No messages yet. Say hi! 👋', textAlign: TextAlign.center)))
              : ListView.builder(
                  reverse: true,
                  padding: const EdgeInsets.all(12),
                  itemCount: l.length,
                  itemBuilder: (_, i) {
                    final m = l[i];
                    final at = DateTime.fromMillisecondsSinceEpoch((m['at'] as num).toInt());
                    final prev = i + 1 < l.length ? DateTime.fromMillisecondsSinceEpoch((l[i + 1]['at'] as num).toInt()) : null;
                    final newDay = prev == null || ymd(prev) != ymd(at);
                    return Column(children: [
                      if (newDay) Padding(padding: const EdgeInsets.symmetric(vertical: 10), child: Chip(label: Text(ymd(at) == ymd(DateTime.now()) ? 'Today' : dmy(at)))),
                      m['kind'] == 'sys' || m['kind'] == 'join'
                          ? _bubble(context, m, m['from'] == c.me, at)
                          : _SwipeReply(
                              onReply: () {
                                HapticFeedback.selectionClick();
                                setState(() => replyTo = m);
                                _focus.requestFocus();
                              },
                              child: _bubble(context, m, m['from'] == c.me, at),
                            ),
                    ]);
                  },
                ),
        ),
        if (sending) const LinearProgressIndicator(minHeight: 2),
        SizedBox(
          height: 46,
          child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 8), children: [
            Padding(padding: const EdgeInsets.symmetric(horizontal: 3), child: ActionChip(avatar: const Icon(Icons.child_care, size: 18), label: const Text('Send baby status'), onPressed: () => c.send(babyStatus(), kind: 'status'))),
            ...quickMsgs.map((q) => Padding(padding: const EdgeInsets.symmetric(horizontal: 3), child: ActionChip(label: Text(q), onPressed: () => c.send(q)))),
          ]),
        ),
        if (replyTo != null)
          Container(
            margin: const EdgeInsets.fromLTRB(10, 4, 10, 0),
            padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
            decoration: BoxDecoration(color: cs.surfaceContainerHighest, borderRadius: BorderRadius.circular(14), border: Border(left: BorderSide(color: cs.primary, width: 4))),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Replying to ${replyTo!['from'] == c.me ? 'yourself' : replyTo!['name']}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: cs.primary)),
                  Text(snippet(replyTo!), maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
                ]),
              ),
              IconButton(onPressed: () => setState(() => replyTo = null), icon: const Icon(Icons.close, size: 20)),
            ]),
          ),
        if (recording)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 8, 8),
              child: Row(children: [
                IconButton(tooltip: 'Cancel', onPressed: () => _stopRec(send: false), icon: Icon(Icons.delete_outline, color: cs.error, size: 28)),
                const SizedBox(width: 6),
                const Icon(Icons.fiber_manual_record, color: Colors.red, size: 16),
                const SizedBox(width: 6),
                Expanded(child: Text('Recording…  ${_mmss(DateTime.now().difference(recStart ?? DateTime.now()).inSeconds)}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
                IconButton.filled(iconSize: 26, onPressed: () => _stopRec(send: true), icon: const Icon(Icons.send)),
              ]),
            ),
          )
        else
        SafeArea(
          top: false,
          bottom: !emojis,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 8, 6),
            child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              IconButton(
                tooltip: 'Emojis',
                onPressed: () {
                  if (!emojis) _focus.unfocus();
                  setState(() => emojis = !emojis);
                  if (!emojis) _focus.requestFocus();
                },
                icon: Icon(emojis ? Icons.keyboard : Icons.emoji_emotions_outlined),
              ),
              if (c.isMaster)
                IconButton(
                  tooltip: 'Baby says… (spoken on the other phones)',
                  onPressed: () async {
                    final pick = await pickBabySay(context);
                    if (pick == null) return;
                    await c.send(pick.$1, kind: 'say', extra: {if (pick.$2 != null) 'clip': pick.$2});
                  },
                  icon: const Text('🔊', style: TextStyle(fontSize: 22)),
                ),
              IconButton(tooltip: 'Photo, video, document', onPressed: sending ? null : _attach, icon: const Icon(Icons.attach_file)),
              Expanded(
                child: TextField(
                  controller: _text,
                  focusNode: _focus,
                  minLines: 1,
                  maxLines: 5,
                  maxLength: 1500,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(counterText: '', hintText: 'Message…', filled: true, border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none), contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12)),
                ),
              ),
              const SizedBox(width: 6),
              if (_text.text.trim().isEmpty)
                IconButton.filled(tooltip: 'Voice message', iconSize: 24, onPressed: sending ? null : _startRec, icon: const Icon(Icons.mic))
              else
                IconButton.filled(
                  iconSize: 24,
                  onPressed: () {
                    final t = _text.text;
                    final extra = _replyExtra();
                    _text.clear();
                    setState(() => replyTo = null);
                    c.send(t, extra: extra);
                  },
                  icon: const Icon(Icons.send),
                ),
            ]),
          ),
        ),
        if (emojis) _emojiPanel(context),
      ]),
    );
  }

  Widget _emojiPanel(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final list = emojiSets[emojiTab]!.split(' ');
    return SafeArea(
      top: false,
      child: Container(
        height: 270,
        color: cs.surfaceContainerLow,
        child: Column(children: [
          Row(children: [
            ...emojiSets.keys.map((k) => Expanded(
                  child: InkWell(
                    onTap: () => setState(() => emojiTab = k),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(border: Border(bottom: BorderSide(width: 3, color: k == emojiTab ? cs.primary : Colors.transparent))),
                      child: Text(k, textAlign: TextAlign.center, style: const TextStyle(fontSize: 22)),
                    ),
                  ),
                )),
            IconButton(
              onPressed: () {
                final t = _text.text;
                if (t.isEmpty) return;
                final chars = t.characters;
                _text.text = chars.take(chars.length - 1).toString();
              },
              icon: const Icon(Icons.backspace_outlined),
            ),
          ]),
          Expanded(
            child: GridView.count(
              crossAxisCount: 8,
              padding: const EdgeInsets.all(6),
              children: list.map((e) => InkWell(onTap: () => _insertEmoji(e), child: Center(child: Text(e, style: const TextStyle(fontSize: 28))))).toList(),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _media(BuildContext context, Map<String, dynamic> m) {
    final cs = Theme.of(context).colorScheme;
    final path = m['path']?.toString();
    final kind = m['kind'];
    final have = path != null && File(path).existsSync();
    if (!have) {
      final st = m['st'];
      final label = st == 'dl'
          ? 'Downloading…'
          : st == 'old'
              ? 'Shared before you joined'
              : m['url'] != null
                  ? 'Tap to download'
                  : 'Waiting for the sender\'s phone to send it…';
      return InkWell(
        onTap: () => Chat.i.download(m['id'].toString()),
        child: Container(
          width: 220,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: cs.surface.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(12)),
          child: Row(children: [
            Text(kind == 'image' ? '🖼️' : kind == 'video' ? '🎬' : kind == 'voice' ? '🎤' : '📄', style: const TextStyle(fontSize: 26)),
            const SizedBox(width: 10),
            Expanded(child: Text('${m['fname'] ?? ''}\n${m['size'] != null ? _size(m['size'] as num) : ''} · $label', style: const TextStyle(fontSize: 12))),
          ]),
        ),
      );
    }
    if (kind == 'image') {
      return GestureDetector(
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => MediaView(path: path, video: false))),
        child: ClipRRect(borderRadius: BorderRadius.circular(12), child: Image.file(File(path), width: 230, fit: BoxFit.cover, cacheWidth: 600)),
      );
    }
    if (kind == 'voice') return _VoiceBubble(path: path, secs: (m['dur'] as num?)?.toInt() ?? 0);
    if (kind == 'video') {
      return GestureDetector(
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => MediaView(path: path, video: true))),
        child: Container(
          width: 230,
          height: 140,
          decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(12)),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            const Icon(Icons.play_circle_fill, color: Colors.white, size: 54),
            Text('Video · ${_size((m['size'] ?? 0) as num)}', style: const TextStyle(color: Colors.white70, fontSize: 12)),
          ]),
        ),
      );
    }
    return InkWell(
      onTap: () => Share.shareXFiles([XFile(path)], text: m['fname']?.toString()),
      child: Container(
        width: 230,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: cs.surface.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(12)),
        child: Row(children: [
          const Text('📄', style: TextStyle(fontSize: 28)),
          const SizedBox(width: 10),
          Expanded(child: Text('${m['fname']}\n${_size((m['size'] ?? 0) as num)} · tap to open', style: const TextStyle(fontSize: 13))),
        ]),
      ),
    );
  }

  Widget _bubble(BuildContext context, Map<String, dynamic> m, bool mine, DateTime at) {
    final cs = Theme.of(context).colorScheme, c = Chat.i;
    if (m['kind'] == 'sys' || m['kind'] == 'join') {
      return Padding(padding: const EdgeInsets.all(6), child: Text(m['text'].toString(), textAlign: TextAlign.center, style: TextStyle(color: cs.outline, fontSize: 13)));
    }
    final tick = !mine ? '' : c.deliveredAll(m) && (m['gotBy'] != null || m['got'] == true) ? ' ✓✓' : m['sent'] == true ? ' ✓' : ' 🕓';
    final isMedia = ['image', 'video', 'doc', 'voice'].contains(m['kind']);
    final reacts = Map<String, dynamic>.from((m['reacts'] ?? {}) as Map);
    final rc = <String, int>{};
    for (final e in reacts.values) {
      rc[e.toString()] = (rc[e.toString()] ?? 0) + 1;
    }
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: () => _msgMenu(context, m),
        child: Column(crossAxisAlignment: mine ? CrossAxisAlignment.end : CrossAxisAlignment.start, children: [
          Container(
            constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.8),
            margin: const EdgeInsets.only(top: 3),
            padding: EdgeInsets.fromLTRB(isMedia ? 6 : 14, isMedia ? 6 : 9, isMedia ? 6 : 14, 7),
            decoration: BoxDecoration(
              color: mine ? cs.primaryContainer : cs.surfaceContainerHighest,
              borderRadius: BorderRadius.only(topLeft: const Radius.circular(18), topRight: const Radius.circular(18), bottomLeft: Radius.circular(mine ? 18 : 4), bottomRight: Radius.circular(mine ? 4 : 18)),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (!mine) Padding(padding: EdgeInsets.only(left: isMedia ? 6 : 0, bottom: 2), child: Text(m['name'].toString(), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: cs.primary))),
              if (m['reply'] is Map)
                Container(
                  margin: EdgeInsets.only(bottom: 5, left: isMedia ? 2 : 0, right: isMedia ? 2 : 0),
                  padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                  decoration: BoxDecoration(color: cs.surface.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(10), border: Border(left: BorderSide(color: cs.primary, width: 3))),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(((m['reply'] as Map)['name'] ?? '').toString(), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: cs.primary)),
                    Text(((m['reply'] as Map)['text'] ?? '').toString(), maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: cs.onSurface.withValues(alpha: 0.75))),
                  ]),
                ),
              if (isMedia) _media(context, m),
              if (m['kind'] == 'call')
                InkWell(
                  onTap: () => Calls.join(context, m),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text(m['video'] == true ? '📹 ' : '📞 ', style: const TextStyle(fontSize: 22)),
                    Flexible(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(m['video'] == true ? 'Video call' : 'Voice call', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                        Text('Tap to join', style: TextStyle(fontSize: 12, color: cs.primary)),
                      ]),
                    ),
                  ]),
                )
              else if (m['kind'] == 'say')
                InkWell(
                  onTap: () => BabySay.play(m['text'].toString(), m['clip']?.toString()),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Text('🔊👶 ', style: TextStyle(fontSize: 20)),
                    Flexible(child: Text(m['text'].toString(), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
                    const Icon(Icons.replay, size: 18),
                  ]),
                )
              else if ((m['text'] ?? '').toString().isNotEmpty) Padding(padding: EdgeInsets.only(left: isMedia ? 6 : 0, top: isMedia ? 4 : 0), child: Text(m['text'].toString(), style: TextStyle(fontSize: _onlyEmoji(m['text'].toString()) ? 34 : 16))),
              Padding(padding: EdgeInsets.only(right: isMedia ? 6 : 0), child: Align(alignment: Alignment.bottomRight, child: Text('${hm(at)}$tick', style: TextStyle(fontSize: 11, color: cs.outline)))),
            ]),
          ),
          if (rc.isNotEmpty)
            Transform.translate(
              offset: const Offset(0, -4),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(color: cs.surface, borderRadius: BorderRadius.circular(12), border: Border.all(color: cs.outlineVariant)),
                child: Text(rc.entries.map((e) => e.value > 1 ? '${e.key}${e.value}' : e.key).join(' '), style: const TextStyle(fontSize: 14)),
              ),
            ),
          const SizedBox(height: 3),
        ]),
      ),
    );
  }

  static bool _onlyEmoji(String t) {
    final s = t.replaceAll(' ', '');
    return s.isNotEmpty && s.characters.length <= 3 && !RegExp(r'[A-Za-z0-9ఀ-౿ऀ-ॿ]').hasMatch(s);
  }

  void _msgMenu(BuildContext context, Map<String, dynamic> m) {
    final c = Chat.i;
    final path = m['path']?.toString();
    final hasFile = path != null && File(path).existsSync();
    final mine = m['from'] == c.me;
    showModalBottomSheet(
      context: context,
      builder: (s) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: reactEmojis
                  .map((e) => InkWell(
                        onTap: () {
                          Navigator.pop(s);
                          c.react(m['id'].toString(), e);
                        },
                        child: Padding(padding: const EdgeInsets.all(6), child: Text(e, style: const TextStyle(fontSize: 32))),
                      ))
                  .toList(),
            ),
          ),
          if ((m['text'] ?? '').toString().isNotEmpty)
            ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('Copy text'),
              onTap: () {
                Clipboard.setData(ClipboardData(text: m['text'].toString()));
                Navigator.pop(s);
              },
            ),
          if (hasFile && (m['kind'] == 'image' || m['kind'] == 'video'))
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Save to Memories'),
              onTap: () async {
                Navigator.pop(s);
                final p = await Store.keepFile(path, 'memories');
                await Store.i.addItem('memories', {'id': Store.newId(), 'path': p, 'video': m['kind'] == 'video', 'caption': (m['text'] ?? '').toString(), 'tag': 'Family chat', 'date': ymd(DateTime.fromMillisecondsSinceEpoch((m['at'] as num).toInt()))});
                if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Saved to Memories 💖')));
              },
            ),
          if (hasFile)
            ListTile(
              leading: const Icon(Icons.share),
              title: const Text('Share / open in another app'),
              onTap: () {
                Navigator.pop(s);
                Share.shareXFiles([XFile(path)]);
              },
            ),
          if (mine)
            ListTile(
              leading: const Icon(Icons.done_all),
              title: Text('Received by ${c.deliveredCount(m)} of ${c.members.length}'),
              subtitle: Text(c.members.entries.map((e) => '${((m['gotBy'] as List?) ?? []).contains(e.key) ? '✓' : '…'} ${e.value['name']}').join('   ')),
            ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('Delete on this phone'),
            onTap: () {
              Navigator.pop(s);
              c.deleteLocal(m['id'].toString());
            },
          ),
        ]),
      ),
    );
  }

  void _settings(BuildContext context) {
    final c = Chat.i;
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (s) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Members (${c.members.length + 1} of ${Chat.maxMembers})', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
              ListTile(contentPadding: EdgeInsets.zero, leading: CircleAvatar(child: Text(c.isMaster ? '👑' : '🙂')), title: Text('${c.myName} (you)'), subtitle: c.isMaster ? const Text('Master phone – you control who has the family code') : null),
              ...c.members.entries.map((e) {
                final seen = (e.value['seen'] as num?)?.toInt();
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: CircleAvatar(child: Text(e.value['name'].toString().isEmpty ? '?' : e.value['name'].toString().characters.first.toUpperCase())),
                  title: Text(e.value['name'].toString()),
                  subtitle: seen == null ? null : Text('last active ${dmy(DateTime.fromMillisecondsSinceEpoch(seen))} ${hm(DateTime.fromMillisecondsSinceEpoch(seen))}'),
                );
              }),
              const Divider(),
              const Text('Group code', style: TextStyle(fontWeight: FontWeight.w700)),
              SelectableText(c.cfg['code'].toString(), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 1.5)),
              const Text('Send this code only to family (up to 10 people). Anyone with the code can read the chat and see shared memories. For friends who just want to play, use a game room code in Games instead.', style: TextStyle(fontSize: 12)),
              ListTile(contentPadding: EdgeInsets.zero, leading: const Icon(Icons.person_add_alt), title: const Text('Invite family (share code)'), onTap: () => Share.share('Join our Little One family chat 👶💬\nCode: ${c.cfg['code']}\nOpen Little One → Chat → "Join with code".')),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.badge_outlined),
                title: Text('My name: ${c.myName}'),
                onTap: () async {
                  final n = await _ask(context, 'Your name', c.myName);
                  if (n != null && n.isNotEmpty) await c.setName(n);
                },
              ),
              if (c.isMaster)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.key_off_outlined),
                  title: const Text('👑 Change family code (remove someone)'),
                  subtitle: const Text('Makes a new code. Only people you send it to keep getting new messages and memories.'),
                  onTap: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (d) => AlertDialog(
                        title: const Text('Change the family code?'),
                        content: const Text('Everyone will stop receiving new messages and memories until you send them the new code. Old messages stay on every phone.\n\nGame room codes are separate – friends can still play games with you.'),
                        actions: [TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Make new code'))],
                      ),
                    );
                    if (ok != true) return;
                    final code = Chat.newCode();
                    await c.pair(code, c.myName, master: true);
                    if (s.mounted) Navigator.pop(s);
                    await Share.share('Our new Little One family code 👶💬\nCode: $code\nOpen Little One → Chat → Leave group → "Join with code".');
                  },
                ),
              StatefulBuilder(
                builder: (_, set) => SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  secondary: const Text('👑', style: TextStyle(fontSize: 24)),
                  title: const Text('This is the master phone'),
                  subtitle: const Text('Shows the 🔊 "Baby says" button and the change-code option. Turn on only on one phone (Nanna\'s Motorola).'),
                  value: c.isMaster,
                  onChanged: (v) async {
                    await c.setMaster(v);
                    set(() {});
                  },
                ),
              ),
              ListTile(contentPadding: EdgeInsets.zero, leading: const Icon(Icons.sync), title: const Text('Reconnect'), onTap: () => c.reconnectNow()),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.logout),
                title: const Text('Leave group (keeps old messages on this phone)'),
                onTap: () async {
                  Navigator.pop(s);
                  await c.leave();
                },
              ),
              const SizedBox(height: 6),
              const Text('Messages, photos and documents are saved on this phone forever and are in Profile → Backup (text). Photos/videos up to 14 MB each.', style: TextStyle(fontSize: 12)),
            ]),
          ),
        ),
      ),
    );
  }
}

Future<String?> _ask(BuildContext context, String title, String init) {
  final t = TextEditingController(text: init);
  return showDialog<String>(
    context: context,
    builder: (d) => AlertDialog(
      title: Text(title),
      content: TextField(controller: t, autofocus: true),
      actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(d, t.text.trim()), child: const Text('OK'))],
    ),
  );
}

class MediaView extends StatefulWidget {
  final String path;
  final bool video;
  const MediaView({super.key, required this.path, required this.video});
  @override
  State<MediaView> createState() => _MediaViewState();
}

class _MediaViewState extends State<MediaView> {
  VideoPlayerController? v;
  @override
  void initState() {
    super.initState();
    if (widget.video) {
      v = VideoPlayerController.file(File(widget.path))
        ..initialize().then((_) {
          if (mounted) setState(() {});
          v!.play();
        });
    }
  }

  @override
  void dispose() {
    v?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(backgroundColor: Colors.black, foregroundColor: Colors.white, actions: [IconButton(onPressed: () => Share.shareXFiles([XFile(widget.path)]), icon: const Icon(Icons.share))]),
      body: Center(
        child: widget.video
            ? (v != null && v!.value.isInitialized
                ? GestureDetector(
                    onTap: () => setState(() => v!.value.isPlaying ? v!.pause() : v!.play()),
                    child: AspectRatio(aspectRatio: v!.value.aspectRatio, child: VideoPlayer(v!)),
                  )
                : const CircularProgressIndicator())
            : InteractiveViewer(maxScale: 5, child: Image.file(File(widget.path))),
      ),
    );
  }
}

class _PairView extends StatefulWidget {
  const _PairView();
  @override
  State<_PairView> createState() => _PairViewState();
}

class _PairViewState extends State<_PairView> {
  late final _name = TextEditingController(text: Chat.i.myName);
  final _code = TextEditingController();
  String? newCode;
  bool busy = false;

  List<String> get _names {
    final p = Store.i.profile;
    return [
      for (final k in ['father', 'mother'])
        if ((p[k] ?? '').toString().isNotEmpty) p[k].toString(),
      'Amma',
      'Nanna',
      'Ammamma',
      'Thatayya',
      'Nanamma',
    ];
  }

  Future<void> _go(String code, {bool master = false}) async {
    if (_name.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Type your name first')));
      return;
    }
    if (Chat.normalise(code).length != 16) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('The code has 16 letters/numbers, like ABCD-EFGH-JKLM-NPQR')));
      return;
    }
    setState(() => busy = true);
    await Chat.i.pair(code.trim().toUpperCase(), _name.text.trim(), master: master);
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('మన కుటుంబం · Family chat')),
      body: ListView(padding: const EdgeInsets.all(18), children: [
        const Text('💬👨‍👩‍👧', style: TextStyle(fontSize: 50), textAlign: TextAlign.center),
        const Text('A private chat for your family', textAlign: TextAlign.center, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
        const SizedBox(height: 6),
        Text('Up to 10 people. Text, emojis, photos, videos and documents — all locked with your secret group code (end-to-end encrypted). Saved on every phone. Free, no sign-up.', textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
        if (Chat.i.notice != null) ClayCard(color: cs.errorContainer, child: Padding(padding: const EdgeInsets.all(12), child: Text(Chat.i.notice!))),
        const SizedBox(height: 20),
        TextField(controller: _name, decoration: const InputDecoration(labelText: 'Your name', border: OutlineInputBorder())),
        Wrap(spacing: 6, children: _names.map((n) => ActionChip(label: Text(n), onPressed: () => setState(() => _name.text = n))).toList()),
        const SizedBox(height: 18),
        ClayCard(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('① Start the group (only one person does this)', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
              const Text('Make a code and send it to your family.'),
              const SizedBox(height: 10),
              if (newCode == null)
                FilledButton.icon(onPressed: () => setState(() => newCode = Chat.newCode()), icon: const Icon(Icons.key), label: const Text('Make a group code'))
              else ...[
                SelectableText(newCode!, style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900, letterSpacing: 1.5, color: cs.primary)),
                const SizedBox(height: 8),
                Wrap(spacing: 8, children: [
                  OutlinedButton.icon(onPressed: () => Share.share('Join our Little One family chat 👶💬\nCode: $newCode\nOpen Little One → Chat → "Join with code".'), icon: const Icon(Icons.share), label: const Text('Send code')),
                  FilledButton(onPressed: busy ? null : () => _go(newCode!, master: true), child: const Text('Start chat')),
                ]),
              ],
            ]),
          ),
        ),
        ClayCard(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('② Everyone else', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
              const Text('Type the group code you received.'),
              const SizedBox(height: 10),
              TextField(controller: _code, textCapitalization: TextCapitalization.characters, decoration: const InputDecoration(hintText: 'ABCD-EFGH-JKLM-NPQR', border: OutlineInputBorder())),
              const SizedBox(height: 10),
              FilledButton(onPressed: busy ? null : () => _go(_code.text), child: const Text('Join with code')),
            ]),
          ),
        ),
        if (busy) const Padding(padding: EdgeInsets.all(12), child: Center(child: CircularProgressIndicator())),
      ]),
    );
  }
}


String _mmss(int secs) => '${secs ~/ 60}:${(secs % 60).toString().padLeft(2, '0')}';

/// Swipe a message to the right (like WhatsApp) to reply to it.
class _SwipeReply extends StatefulWidget {
  final Widget child;
  final VoidCallback onReply;
  const _SwipeReply({required this.child, required this.onReply});
  @override
  State<_SwipeReply> createState() => _SwipeReplyState();
}

class _SwipeReplyState extends State<_SwipeReply> {
  double dx = 0;
  bool fired = false;
  @override
  Widget build(BuildContext context) {
    final k = (dx / 64).clamp(0.0, 1.0);
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragUpdate: (d) {
        setState(() => dx = (dx + d.delta.dx).clamp(0.0, 90.0));
        if (dx >= 64 && !fired) {
          fired = true;
          HapticFeedback.lightImpact();
        }
      },
      onHorizontalDragEnd: (_) {
        if (fired) widget.onReply();
        setState(() {
          dx = 0;
          fired = false;
        });
      },
      onHorizontalDragCancel: () => setState(() {
        dx = 0;
        fired = false;
      }),
      child: Stack(alignment: Alignment.centerLeft, children: [
        Opacity(opacity: k, child: Padding(padding: const EdgeInsets.only(left: 4), child: CircleAvatar(radius: 16, backgroundColor: Theme.of(context).colorScheme.primaryContainer, child: Icon(Icons.reply, size: 18, color: Theme.of(context).colorScheme.primary)))),
        AnimatedContainer(duration: Duration(milliseconds: dx == 0 ? 180 : 0), transform: Matrix4.translationValues(dx, 0, 0), child: widget.child),
      ]),
    );
  }
}

/// Voice message: play / pause with a progress bar.
class _VoiceBubble extends StatefulWidget {
  final String path;
  final int secs;
  const _VoiceBubble({required this.path, required this.secs});
  @override
  State<_VoiceBubble> createState() => _VoiceBubbleState();
}

class _VoiceBubbleState extends State<_VoiceBubble> {
  final p = AudioPlayer();
  Duration pos = Duration.zero, total = Duration.zero;
  bool playing = false;
  final List<StreamSubscription> subs = [];

  @override
  void initState() {
    super.initState();
    total = Duration(seconds: widget.secs);
    subs.add(p.onPositionChanged.listen((d) => mounted ? setState(() => pos = d) : null));
    subs.add(p.onDurationChanged.listen((d) => mounted ? setState(() => total = d) : null));
    subs.add(p.onPlayerComplete.listen((_) => mounted ? setState(() {
          playing = false;
          pos = Duration.zero;
        }) : null));
  }

  @override
  void dispose() {
    for (final s in subs) {
      s.cancel();
    }
    p.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (playing) {
      await p.pause();
      setState(() => playing = false);
    } else {
      if (pos == Duration.zero) {
        await p.play(DeviceFileSource(widget.path));
      } else {
        await p.resume();
      }
      setState(() => playing = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = total.inMilliseconds == 0 ? 0.0 : (pos.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
    return SizedBox(
      width: 230,
      child: Row(children: [
        IconButton.filled(onPressed: _toggle, icon: Icon(playing ? Icons.pause : Icons.play_arrow)),
        const SizedBox(width: 6),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ClipRRect(borderRadius: BorderRadius.circular(4), child: LinearProgressIndicator(value: t, minHeight: 5, backgroundColor: cs.outlineVariant)),
            const SizedBox(height: 4),
            Text('🎤 ${_mmss((playing || pos > Duration.zero ? pos : total).inSeconds)}', style: TextStyle(fontSize: 12, color: cs.outline)),
          ]),
        ),
      ]),
    );
  }
}
