import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Private folder: logins, bank/insurance details, documents and photos.
/// Everything is encrypted (AES-256-GCM) with a random master key; the master key is itself locked
/// with a key made from the owner's code (PBKDF2). Nothing is stored in the normal app data, so it
/// never goes into the Drive backup or the family sync. Without the code it cannot be opened.
class Vault extends ChangeNotifier {
  Vault._();
  static final Vault i = Vault._();

  static const _iter = 120000;
  static const idleLock = Duration(minutes: 3);

  bool loaded = false, exists = false, unlocked = false;
  Map<String, dynamic> data = {'folders': <dynamic>[]};
  List<int>? _master;
  Map<String, dynamic> _hdr = {};
  int fails = 0;
  DateTime? _until, _extUntil;
  Timer? _idle;

  bool get lockedOut => _until != null && DateTime.now().isBefore(_until!);
  int get secondsLeft => lockedOut ? _until!.difference(DateTime.now()).inSeconds + 1 : 0;

  /// true for a short while after we hand the user to another app (file picker, PDF viewer),
  /// so leaving the app for that does not lock the vault
  bool get external => _extUntil != null && DateTime.now().isBefore(_extUntil!);
  void markExternal() => _extUntil = DateTime.now().add(const Duration(minutes: 2));
  void clearExternal() => _extUntil = null;

  static String newId() => '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}${Random.secure().nextInt(1 << 20).toRadixString(36)}';

  Future<Directory> _dir() async {
    final d = Directory('${(await getApplicationDocumentsDirectory()).path}/vault');
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  Future<File> _file() async => File('${(await _dir()).path}/vault.json');
  Future<File> _metaFile() async => File('${(await _dir()).path}/meta.json');

  Future<void> load() async {
    if (loaded) return;
    exists = (await _file()).existsSync();
    try {
      final m = jsonDecode(await (await _metaFile()).readAsString()) as Map;
      fails = (m['fails'] as num?)?.toInt() ?? 0;
      final u = (m['until'] as num?)?.toInt();
      _until = u == null ? null : DateTime.fromMillisecondsSinceEpoch(u);
    } catch (_) {}
    loaded = true;
    notifyListeners();
  }

  Future<void> _saveMeta() async {
    try {
      await (await _metaFile()).writeAsString(jsonEncode({'fails': fails, 'until': _until?.millisecondsSinceEpoch}));
    } catch (_) {}
  }

  // ---------- set up / unlock / lock ----------

  Future<void> setup(String code) async {
    final r = Random.secure();
    final salt = List<int>.generate(16, (_) => r.nextInt(256));
    final master = List<int>.generate(32, (_) => r.nextInt(256));
    final kek = await _kdf(code, salt, _iter);
    _hdr = {'v': 1, 'salt': base64Encode(salt), 'iter': _iter, 'wrap': await _seal(kek, master)};
    _master = master;
    data = {'folders': _defaults()};
    exists = true;
    unlocked = true;
    await save();
    touch();
    notifyListeners();
  }

  /// true = opened. A wrong code is counted; after 5 wrong tries the vault makes you wait.
  Future<bool> unlock(String code) async {
    if (lockedOut) return false;
    try {
      final j = jsonDecode(await (await _file()).readAsString()) as Map<String, dynamic>;
      final kek = await _kdf(code, base64Decode(j['salt'] as String), (j['iter'] as num).toInt());
      final master = await _open(kek, Map<String, dynamic>.from(j['wrap'] as Map));
      final plain = await _open(master, Map<String, dynamic>.from(j['data'] as Map));
      data = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
      _master = master;
      _hdr = {'v': j['v'], 'salt': j['salt'], 'iter': j['iter'], 'wrap': j['wrap']};
      unlocked = true;
      fails = 0;
      _until = null;
      await _saveMeta();
      touch();
      notifyListeners();
      return true;
    } catch (_) {
      fails++;
      if (fails >= 5) {
        final secs = min(30 * (1 << min(fails - 5, 7)), 3600);
        _until = DateTime.now().add(Duration(seconds: secs));
      }
      await _saveMeta();
      notifyListeners();
      return false;
    }
  }

  void lock() {
    _idle?.cancel();
    _master = null;
    data = {'folders': <dynamic>[]};
    unlocked = false;
    unawaited(_clearTemp());
    notifyListeners();
  }

  /// call on every touch: locks itself after a few idle minutes
  void touch() {
    if (!unlocked) return;
    _idle?.cancel();
    _idle = Timer(idleLock, lock);
  }

  Future<String?> changeCode(String oldCode, String newCode) async {
    try {
      final j = jsonDecode(await (await _file()).readAsString()) as Map<String, dynamic>;
      final kek = await _kdf(oldCode, base64Decode(j['salt'] as String), (j['iter'] as num).toInt());
      await _open(kek, Map<String, dynamic>.from(j['wrap'] as Map)); // proves the old code is right
    } catch (_) {
      return 'The current code is not right';
    }
    final r = Random.secure();
    final salt = List<int>.generate(16, (_) => r.nextInt(256));
    final kek = await _kdf(newCode, salt, _iter);
    _hdr = {'v': 1, 'salt': base64Encode(salt), 'iter': _iter, 'wrap': await _seal(kek, _master!)};
    await save();
    return null;
  }

  Future<void> save() async {
    final sealed = await _seal(_master!, utf8.encode(jsonEncode(data)));
    final f = await _file();
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode({..._hdr, 'data': sealed}), flush: true);
    await tmp.rename(f.path);
  }

  // ---------- folders / items ----------

  List<Map<String, dynamic>> get folders => (data['folders'] as List).cast<Map<String, dynamic>>();
  Map<String, dynamic>? folder(String id) => folders.where((f) => f['id'] == id).firstOrNull;
  List<Map<String, dynamic>> itemsOf(Map<String, dynamic> f) => (f['items'] as List).cast<Map<String, dynamic>>();

  Map<String, dynamic> addFolder(String name, String emoji, String kind) {
    final f = <String, dynamic>{'id': newId(), 'name': name, 'emoji': emoji, 'kind': kind, 'items': <dynamic>[]};
    (data['folders'] as List).add(f);
    return f;
  }

  Future<void> removeFolder(String id) async {
    final f = folder(id);
    if (f == null) return;
    for (final it in itemsOf(f)) {
      for (final file in (it['files'] as List? ?? [])) {
        await deleteFile((file as Map)['id'].toString());
      }
    }
    (data['folders'] as List).removeWhere((x) => (x as Map)['id'] == id);
    await save();
  }

  List<Map<String, dynamic>> _defaults() => [
        {'id': newId(), 'name': 'Emails', 'emoji': '📧', 'kind': 'email', 'items': <dynamic>[]},
        {'id': newId(), 'name': 'Computers & systems', 'emoji': '💻', 'kind': 'system', 'items': <dynamic>[]},
        {'id': newId(), 'name': 'Insurance', 'emoji': '🛡️', 'kind': 'insurance', 'items': <dynamic>[]},
        {'id': newId(), 'name': 'Net banking', 'emoji': '🏦', 'kind': 'bank', 'items': <dynamic>[]},
        {'id': newId(), 'name': 'Cards & IDs', 'emoji': '🪪', 'kind': 'card', 'items': <dynamic>[]},
      ];

  /// label, is-secret for a new item in a folder of this kind
  static List<List<dynamic>> template(String kind) {
    switch (kind) {
      case 'email':
        return [['Email address', false], ['Password', true], ['Recovery email', false], ['Recovery phone', false]];
      case 'system':
        return [['Device / system', false], ['Username', false], ['Password', true], ['IP / hostname', false]];
      case 'insurance':
        return [['Company', false], ['Policy number', false], ['Plan', false], ['Premium', false], ['Due date', false], ['Agent name', false], ['Agent phone', false], ['Nominee', false]];
      case 'bank':
        return [['Bank', false], ['Customer ID', false], ['Username', false], ['Login password', true], ['Transaction password', true], ['Registered mobile', false], ['Branch', false]];
      case 'card':
        return [['Card / ID name', false], ['Number', false], ['Expiry', false], ['CVV', true], ['PIN', true]];
      default:
        return [['Username', false], ['Password', true]];
    }
  }

  // ---------- attached files (documents, photos) ----------

  Future<String> addFile(Uint8List bytes) async {
    final key = List<int>.from(_master!);
    final id = newId();
    final packed = await Isolate.run(() => _sealBytes(key, bytes));
    await File('${(await _dir()).path}/f_$id.enc').writeAsBytes(packed, flush: true);
    return id;
  }

  Future<Uint8List> readFile(String id) async {
    final key = List<int>.from(_master!);
    final packed = await File('${(await _dir()).path}/f_$id.enc').readAsBytes();
    return Isolate.run(() => _openBytes(key, packed));
  }

  Future<void> deleteFile(String id) async {
    try {
      final f = File('${(await _dir()).path}/f_$id.enc');
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  /// decrypted copy for another app to open; removed again when the vault locks
  Future<File> tempFile(String id, String name) async {
    final bytes = await readFile(id);
    final d = Directory('${(await getTemporaryDirectory()).path}/vault_tmp');
    if (!d.existsSync()) d.createSync(recursive: true);
    final f = File('${d.path}/${name.replaceAll(RegExp(r'[^\w.\- ]'), '_')}');
    await f.writeAsBytes(bytes, flush: true);
    return f;
  }

  Future<void> _clearTemp() async {
    try {
      final d = Directory('${(await getTemporaryDirectory()).path}/vault_tmp');
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {}
  }
}

String genPassword(int len, {bool symbols = true}) {
  const letters = 'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ';
  const digits = '23456789';
  const syms = '!@#\$%^&*?-_+=';
  final pool = letters + digits + (symbols ? syms : '');
  final r = Random.secure();
  final out = [letters[r.nextInt(letters.length)], digits[r.nextInt(digits.length)], if (symbols) syms[r.nextInt(syms.length)]];
  while (out.length < len) {
    out.add(pool[r.nextInt(pool.length)]);
  }
  out.shuffle(r);
  return out.join();
}

// ---------- crypto helpers (top level so they can run in a background isolate) ----------

Future<List<int>> _kdf(String code, List<int> salt, int iter) => Isolate.run(() async {
      final k = await Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: iter, bits: 256).deriveKeyFromPassword(password: code, nonce: salt);
      return await k.extractBytes();
    });

Future<Map<String, String>> _seal(List<int> key, List<int> plain) async {
  final box = await AesGcm.with256bits().encrypt(plain, secretKey: SecretKey(key));
  return {'n': base64Encode(box.nonce), 'c': base64Encode(box.cipherText), 'm': base64Encode(box.mac.bytes)};
}

Future<List<int>> _open(List<int> key, Map<String, dynamic> m) {
  final box = SecretBox(base64Decode(m['c'] as String), nonce: base64Decode(m['n'] as String), mac: Mac(base64Decode(m['m'] as String)));
  return AesGcm.with256bits().decrypt(box, secretKey: SecretKey(key));
}

Future<Uint8List> _sealBytes(List<int> key, Uint8List plain) async {
  final box = await AesGcm.with256bits().encrypt(plain, secretKey: SecretKey(key));
  return Uint8List.fromList([...box.nonce, ...box.mac.bytes, ...box.cipherText]); // 12 + 16 + data
}

Future<Uint8List> _openBytes(List<int> key, Uint8List packed) async {
  final box = SecretBox(packed.sublist(28), nonce: packed.sublist(0, 12), mac: Mac(packed.sublist(12, 28)));
  return Uint8List.fromList(await AesGcm.with256bits().decrypt(box, secretKey: SecretKey(key)));
}
