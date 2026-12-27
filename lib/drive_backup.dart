import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:path_provider/path_provider.dart';

import 'chat.dart';
import 'store.dart';
import 'thumbs.dart';
import 'vault.dart';

/// Automatic backup to the baby's own Google Drive (original quality).
///  • Every photo/video in Memories → "Little One – <name>/Photos" or "/Videos"
///  • Notes, events, growth, vaccines, feeds… → "Little One – <name>/Records/little_one_records.json"
/// Only files this app creates are visible to it (drive.file scope) – it can't read anything else in the Drive.
/// Phone-only state: this phone's family-chat setup, pending sends, file paths and Drive ids.
const _phoneOnly = {'chatCfg', 'memOut', 'memories', 'songFiles', 'driveDone', 'driveRecFile', 'driveIndexed', 'driveOn', 'driveEmail', 'driveLast', 'nameFix1', 'settings', 'driveHash', 'driveSum', 'driveMd5', 'datesOff'};

/// Fingerprint of a file, read piece by piece in the background so the screen never freezes.
Future<String> _fileMd5(String path) => Isolate.run(() async => (await crypto.md5.bind(File(path).openRead()).first).toString());

/// What is in Drive right now. Drive itself reports the MD5 of every file.
class _Index {
  final byMd5 = <String, drive.File>{};
  final byMem = <String, List<drive.File>>{};
  final all = <drive.File>[];
  final folders = <String, String>{};
  final at = DateTime.now();

  void add(drive.File f) {
    all.add(f);
    if (f.md5Checksum != null) byMd5.putIfAbsent(f.md5Checksum!, () => f);
    final id = f.appProperties?['memId'];
    if (id != null) byMem.putIfAbsent(id, () => []).add(f);
  }

  drive.File? biggest(String memId) {
    drive.File? best;
    for (final f in byMem[memId] ?? const <drive.File>[]) {
      if (best == null || _size(f) > _size(best)) best = f;
    }
    return best;
  }

  static int _size(drive.File f) => int.tryParse(f.size ?? '') ?? 0;
}

class DriveBackup extends ChangeNotifier {
  DriveBackup._() {
    Vault.onChanged = _vaultSoon; // private folder changed: sync it to Drive shortly
  }
  static final DriveBackup i = DriveBackup._();

  final _gsi = GoogleSignIn(scopes: [drive.DriveApi.driveFileScope]);
  GoogleSignInAccount? account;
  drive.DriveApi? _api;
  bool busy = false;
  String status = '';
  String? lastError;
  Timer? _recTimer, _sweepTimer;
  DateTime _pulledAt = DateTime(2000);
  String _lastRecHash = '', _recSeen = '';

  bool get enabled => Store.i.settings['driveOn'] == true;
  String? get email => account?.email ?? Store.i.settings['driveEmail']?.toString();
  Set<String> _doneSet = {};
  Object? _doneSrc;

  /// Memories that are safely in Drive (the blue tick).
  Set<String> get backedUp {
    final src = Store.i.d['driveDone'];
    if (!identical(src, _doneSrc)) {
      _doneSrc = src;
      _doneSet = ((src as List?) ?? []).map((e) => e.toString()).toSet();
    }
    return _doneSet;
  }

  void _setDone(Set<String> s) => Store.i.d['driveDone'] = s.toList();
  void _markDone(String id) => _setDone({...backedUp, id});

  int get uploaded => Store.i.list('memories').where((m) => backedUp.contains(m['id'].toString())).length;
  int get pending => Store.i.list('memories').where((m) => m['path'] != null && !backedUp.contains(m['id'].toString())).length;

  /// Saves a setting without redrawing the app (a normal save here made the sync start itself again and again).
  Future<void> _setQuiet(String k, dynamic v) {
    Store.i.d['settings'] = Store.i.settings..[k] = v;
    return Store.i.saveQuiet();
  }

  Future<void> init() async {
    // new memories and record changes trigger an upload
    final prev = Store.onAdd;
    Store.onAdd = (k, item) {
      prev?.call(k, item);
      if (k == 'memories') _soon();
    };
    Store.i.addListener(_recordsChanged);
    Store.i.d.remove('driveHash'); // old fingerprints, no longer used
    Store.i.d.remove('driveSum');
    if (!enabled) return;
    try {
      account = await _gsi.signInSilently();
      if (account != null) await _connect();
    } catch (e) {
      lastError = '$e';
    }
    _sweepTimer = Timer.periodic(const Duration(minutes: 20), (_) => sweep());
    unawaited(sweep());
  }

  /// "Connect Google Drive" button.
  Future<String?> connect() async {
    if (busy) return null;
    busy = true;
    status = 'Signing in to Google…';
    notifyListeners();
    try {
      account = await _gsi.signIn();
      if (account == null) {
        busy = false;
        status = '';
        notifyListeners();
        return 'Sign-in was cancelled (or Google did not show the account picker). Tap Connect again and choose the account.';
      }
      status = 'Asking Google for Drive access…';
      notifyListeners();
      final ok = await _gsi.requestScopes([drive.DriveApi.driveFileScope]);
      if (!ok) {
        busy = false;
        status = '';
        notifyListeners();
        return 'Please allow Google Drive access on the Google screen, then tap Connect again.';
      }
      await _connect();
      await Store.i.setSetting('driveOn', true);
      _idx = null; // look at what this Drive already has before uploading
      await Store.i.setSetting('driveEmail', account!.email);
      _sweepTimer ??= Timer.periodic(const Duration(minutes: 20), (_) => sweep());
      busy = false;
      status = 'Connected ✓ – bringing your data from Drive…';
      notifyListeners();
      unawaited(_firstSync());
      return null;
    } catch (e) {
      busy = false;
      status = '';
      lastError = '$e';
      notifyListeners();
      return _friendly(e);
    }
  }

  /// First thing after connecting: restore from Drive (a reinstalled phone is empty, and uploading
  /// that first would overwrite the backup), then back up whatever is new on this phone.
  Future<void> _firstSync() async {
    busy = true;
    notifyListeners();
    try {
      final err = await restoreFromDrive();
      if (err != null) {
        lastError = err;
      } else {
        _pulledAt = DateTime.now();
      }
    } catch (e) {
      lastError = '$e';
    }
    try {
      await syncVault();
    } catch (_) {}
    busy = false;
    notifyListeners();
    await sweep(records: true);
  }

  static String _friendly(Object e) {
    final t = '$e';
    if (t.contains('ApiException: 10') || t.contains('DEVELOPER_ERROR')) return 'Google blocked the sign-in for this app (error 10): this app version\'s fingerprint is not registered in the Google Cloud project. ($t)';
    if (t.contains('access_denied') || t.contains('403')) return 'This Google account is not allowed yet: add it as a test user in the Google Cloud project. ($t)';
    if (t.contains('network_error') || t.contains('ApiException: 7') || t.contains('SocketException')) return 'No internet connection. Check the connection and try again.';
    if (t.contains('12500') || t.contains('sign_in_failed')) return 'Google sign-in failed (12500/sign_in_failed). Update Google Play services and try again. ($t)';
    return 'Could not connect: $t';
  }

  Future<void> disconnect() async {
    try {
      await _gsi.disconnect();
    } catch (_) {}
    account = null;
    _api = null;
    await Store.i.setSetting('driveOn', false);
    notifyListeners();
  }

  DateTime _connectedAt = DateTime(2000);

  /// Google access tokens expire after ~1 hour – [fresh] throws the old one away and asks Google for a new one.
  Future<void> _connect({bool fresh = false}) async {
    if (fresh) {
      try {
        await account?.clearAuthCache();
      } catch (_) {}
      account = await _gsi.signInSilently(reAuthenticate: true) ?? account;
    }
    final client = await _gsi.authenticatedClient();
    if (client == null) throw 'No Google access';
    _api = drive.DriveApi(client);
    _connectedAt = DateTime.now();
  }

  static bool _authErr(Object e) {
    final t = '$e';
    return t.contains('invalid_token') || t.contains('Access was denied') || t.contains('401') || t.contains('Invalid Credentials');
  }

  void _soon() {
    if (!enabled) return;
    Timer(const Duration(seconds: 5), () => sweep());
  }

  void _recordsChanged() {
    if (!enabled) return;
    _recTimer?.cancel();
    _recTimer = Timer(const Duration(seconds: 40), () => sweep(records: true));
  }

  // ───── folders ─────
  Future<String> _folder(String name, String? parent, String key) async {
    final saved = Store.i.settings[key]?.toString();
    final api = _api!;
    if (saved != null) {
      try {
        final f = await api.files.get(saved, $fields: 'id, trashed') as drive.File;
        if (f.trashed != true) return saved;
      } catch (_) {}
    }
    final q = "mimeType='application/vnd.google-apps.folder' and name='${name.replaceAll("'", "\\'")}' and trashed=false${parent != null ? " and '$parent' in parents" : ''}";
    final found = await api.files.list(q: q, $fields: 'files(id)', spaces: 'drive');
    String id;
    if (found.files != null && found.files!.isNotEmpty) {
      id = found.files!.first.id!;
    } else {
      final f = await api.files.create(drive.File()
        ..name = name
        ..mimeType = 'application/vnd.google-apps.folder'
        ..parents = parent == null ? null : [parent]);
      id = f.id!;
    }
    await _setQuiet(key, id);
    return id;
  }

  Future<(String, String, String, String)> _folders() async {
    final root = await _folder('Little One – ${Store.i.babyName}', null, 'driveRoot');
    final photos = await _folder('Photos', root, 'drivePhotos');
    final videos = await _folder('Videos', root, 'driveVideos');
    final docs = await _folder('Documents', root, 'driveDocs');
    return (root, photos, videos, docs);
  }

  _Index? _idx;
  bool _ticked = false;

  /// One quick listing of the photos, videos and documents in Drive (no downloads, no hashing).
  Future<_Index> _index({int maxAgeSec = 0}) async {
    final old = _idx;
    if (old != null && DateTime.now().difference(old.at).inSeconds < maxAgeSec) return old;
    final ix = _Index();
    String? page;
    do {
      final r = await _api!.files.list(q: "mimeType='application/vnd.google-apps.folder' and trashed=false", $fields: 'nextPageToken, files(id, name)', pageSize: 1000, pageToken: page, spaces: 'drive');
      for (final f in r.files ?? <drive.File>[]) {
        if (f.id != null) ix.folders[f.id!] = f.name ?? '';
      }
      page = r.nextPageToken;
    } while (page != null);
    do {
      final r = await _api!.files.list(q: "trashed=false and mimeType!='application/vnd.google-apps.folder'", $fields: 'nextPageToken, files(id, name, createdTime, parents, appProperties, md5Checksum, size)', pageSize: 1000, pageToken: page, spaces: 'drive');
      for (final f in r.files ?? <drive.File>[]) {
        final parent = f.parents?.isNotEmpty == true ? ix.folders[f.parents!.first] : null;
        if (f.appProperties?['memId'] != null || const ['Photos', 'Videos', 'Documents'].contains(parent)) ix.add(f);
      }
      page = r.nextPageToken;
    } while (page != null);
    return _idx = ix;
  }

  String? _md5Known(String id) => (Store.i.d['driveMd5'] as Map?)?[id]?.toString();

  Future<String> _md5Of(String id, String path) async {
    final c = _md5Known(id);
    if (c != null) return c;
    final sum = await _fileMd5(path);
    _rememberMd5(id, sum);
    return sum;
  }

  void _rememberMd5(String id, String sum) {
    final m = (Store.i.d['driveMd5'] as Map?) ?? <String, dynamic>{};
    m[id] = sum;
    Store.i.d['driveMd5'] = m;
  }

  /// Is this memory really in Drive? null = its fingerprint is needed to be sure.
  bool? _isIn(_Index ix, Map<String, dynamic> m) {
    final id = m['id'].toString();
    if (m['cloud'] == true) return true;
    final big = ix.biggest(id);
    if (big != null) {
      if (m['remote'] == true) return true; // family copy here, the sender's file is in Drive
      try {
        if (_Index._size(big) == File(m['path'].toString()).lengthSync()) {
          if (big.md5Checksum != null && _md5Known(id) == null) _rememberMd5(id, big.md5Checksum!);
          return true;
        }
      } catch (_) {
        return true;
      }
    }
    final sum = _md5Known(id);
    return sum == null ? null : ix.byMd5.containsKey(sum);
  }

  /// Keep one copy of every identical photo/video in Drive; the extra copies go to the Drive trash.
  Future<String> trashDuplicates() async {
    if (!enabled || busy) return 'Connect Drive first (or wait for the current sync to finish)';
    busy = true;
    status = 'Looking for duplicates…';
    notifyListeners();
    try {
      await _ready();
      final ix = await _index();
      final by = <String, List<drive.File>>{};
      for (final f in ix.all) {
        if (f.md5Checksum != null) by.putIfAbsent(f.md5Checksum!, () => []).add(f);
      }
      var n = 0;
      for (final g in by.values) {
        if (g.length < 2) continue;
        g.sort((a, b) => (a.createdTime ?? DateTime(2100)).compareTo(b.createdTime ?? DateTime(2100)));
        for (final f in g.skip(1)) {
          await _api!.files.update(drive.File()..trashed = true, f.id!);
          n++;
        }
      }
      _idx = null;
      status = n == 0 ? 'No duplicates ✓' : 'Moved $n duplicates to the Drive trash ✓';
      return n == 0 ? 'No duplicate photos or videos found' : 'Moved $n duplicate copies to the Drive trash. Empty the trash in Google Drive to free the space.';
    } catch (e) {
      status = '';
      return 'Could not finish: $e';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  // ---------- free up space: originals only in Drive, small pictures stay on the phone ----------

  /// Photos and videos that have the blue tick and are still taking space on this phone.
  List<Map<String, dynamic>> freeable({int keepDays = 0, Set<String>? only}) {
    final limit = DateTime.now().subtract(Duration(days: keepDays));
    return Store.i.list('memories').where((m) {
      final id = m['id'].toString();
      if (m['path'] == null || m['doc'] == true || !backedUp.contains(id)) return false;
      if (only != null) return only.contains(id);
      final d = DateTime.tryParse((m['date'] ?? '').toString());
      return keepDays == 0 || (d != null && d.isBefore(limit));
    }).toList();
  }

  /// Still on its way to a family phone? Then the file is needed here.
  Set<String> _familyWaiting() {
    if (!Chat.i.paired) return {};
    final now = DateTime.now();
    final out = Chat.i.memOut;
    final known = out.map((x) => x['id'].toString()).toSet();
    return {
      for (final x in out)
        if (now.millisecondsSinceEpoch - ((x['at'] as num?)?.toInt() ?? 0) < 7 * 86400000 && !Chat.i.deliveredAll(x)) x['id'].toString(),
      for (final m in Store.i.list('memories'))
        if (m['remote'] != true && !known.contains(m['id'].toString()) && now.microsecondsSinceEpoch - (int.tryParse(m['id'].toString()) ?? 0) < 86400000000) m['id'].toString(),
    };
  }

  /// Removes originals from this phone, each one only after Drive confirms it holds the identical file.
  Future<String> freeUp({int keepDays = 0, Set<String>? only}) async {
    if (!enabled) return 'Connect Google Drive first (Profile)';
    if (busy) return 'Drive is syncing right now. Try again when it is finished.';
    busy = true;
    status = 'Checking Google Drive…';
    notifyListeners();
    var freed = 0, bytes = 0, waiting = 0, unsure = 0;
    try {
      await _ready();
      final ix = await _index(); // always a fresh look
      final docs = (await getApplicationDocumentsDirectory()).path;
      final wait = _familyWaiting();
      final todo = freeable(keepDays: keepDays, only: only);
      final batch = <String, (drive.File, String, int)>{};

      Future<void> flush() async {
        if (batch.isEmpty) return;
        Store.i.d['memories'] = Store.i.list('memories').map((m) {
          final b = batch[m['id'].toString()];
          if (b == null || m['path'] != b.$2) return m;
          return {...m, 'path': null, 'url': null, 'urls': null, 'cloud': true, 'driveId': b.$1.id, 'md5': b.$1.md5Checksum, 'fname': m['fname'] ?? b.$2.split('/').last};
        }).toList();
        await Store.i.save(); // first remember where it is, only then remove the file
        for (final b in batch.values) {
          try {
            File(b.$2).deleteSync();
            freed++;
            bytes += b.$3;
          } catch (_) {}
        }
        batch.clear();
      }

      var n = 0;
      for (final m in todo) {
        n++;
        if (n % 5 == 1) {
          status = 'Checking $n of ${todo.length}…';
          notifyListeners();
        }
        final id = m['id'].toString(), path = m['path'].toString();
        final f = File(path);
        if (!path.startsWith(docs) || !f.existsSync()) continue;
        if (wait.contains(id)) {
          waiting++;
          continue;
        }
        final size = f.lengthSync();
        var hit = ix.byMd5[await _fileMd5(path)]; // read the real file again, never trust a remembered value here
        if (hit == null && m['remote'] == true) {
          final big = ix.biggest(id); // this phone has the smaller family copy, Drive has the original
          if (big != null && _Index._size(big) >= size) hit = big;
        }
        if (hit == null || (m['video'] != true && !await Thumbs.ensure(id, path))) {
          unsure++;
          continue;
        }
        if (hit.appProperties?['memId'] == null) {
          // older upload without our label: add it, so a reinstall can bring this photo back
          await _api!.files.update(drive.File()..appProperties = {'memId': id}, hit.id!);
        }
        batch[id] = (hit, path, size);
        if (batch.length >= 20) await flush();
      }
      await flush();
      bytes += await _cleanFamilyCopies();
      final extra = [if (waiting > 0) '$waiting kept: still being sent to family', if (unsure > 0) '$unsure kept: not confirmed in Drive'].join(' · ');
      status = 'Freed ${_mb(bytes)} ✓';
      return '${freed == 0 ? 'Nothing to free right now' : 'Freed ${_mb(bytes)} from $freed photos/videos. Tap one any time to open it from Drive.'}${extra.isEmpty ? '' : ' ($extra)'}';
    } catch (e) {
      status = '';
      return 'Stopped: $e. Nothing is lost, try again.';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  static String _mb(int b) => b >= 1073741824 ? '${(b / 1073741824).toStringAsFixed(2)} GB' : '${(b / 1048576).toStringAsFixed(0)} MB';

  /// The smaller copies made for sending to family are not needed after a week.
  Future<int> _cleanFamilyCopies() async {
    var n = 0;
    try {
      final d = Directory('${(await getApplicationSupportDirectory()).path}/family');
      if (!d.existsSync()) return 0;
      for (final e in d.listSync()) {
        if (e is! File) continue;
        final st = e.statSync();
        if (DateTime.now().difference(st.modified).inDays < 8) continue;
        e.deleteSync();
        n += st.size;
      }
    } catch (_) {}
    return n;
  }

  final _fetching = <String, Future<File>>{};

  /// The file of a memory: from the phone, or downloaded from Drive into a temporary cache.
  Future<File?> fileOf(Map<String, dynamic> m) async {
    final p = m['path'];
    if (p != null) return File(p.toString()).existsSync() ? File(p.toString()) : null;
    if (m['cloud'] != true) return null;
    final id = m['id'].toString();
    return _fetching[id] ??= _fetch(m).whenComplete(() => _fetching.remove(id));
  }

  Future<File> _fetch(Map<String, dynamic> m) async {
    final id = m['id'].toString();
    final dir = Directory('${(await getTemporaryDirectory()).path}/cloud');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final out = File('${dir.path}/${id}_${(m['fname'] ?? 'memory').toString().replaceAll(RegExp(r'[^\w.\- ]'), '_')}');
    if (out.existsSync()) return out;
    if (!enabled) throw 'Connect Google Drive in Profile to open this';
    Future<void> get(String driveId) async {
      final media = await _api!.files.get(driveId, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
      final tmp = File('${out.path}.part');
      await media.stream.pipe(tmp.openWrite());
      final len = media.length;
      if (len != null && len != tmp.lengthSync()) throw 'The download was cut off';
      await tmp.rename(out.path);
    }

    await _ready();
    try {
      await get(m['driveId'].toString());
    } catch (e) {
      if (_authErr(e)) await _connect(fresh: true);
      // the copy may have been replaced (duplicates removed): find the same photo again
      final ix = await _index();
      final hit = ix.byMd5[m['md5']?.toString()] ?? ix.biggest(id);
      if (hit?.id == null) rethrow;
      await get(hit!.id!);
    }
    _pruneCache(dir, out.path);
    return out;
  }

  void _pruneCache(Directory d, String keep) {
    try {
      final l = d.listSync().whereType<File>().where((f) => f.path != keep && !f.path.endsWith('.part')).map((f) => (f, f.statSync())).toList()..sort((a, b) => b.$2.modified.compareTo(a.$2.modified));
      var sum = 0;
      for (final (f, st) in l) {
        sum += st.size;
        if (sum > 400 * 1048576) f.deleteSync();
      }
    } catch (_) {}
  }

  // ---------- private folder (always encrypted before it reaches Drive) ----------

  bool _vaultBusy = false;
  Timer? _vaultTimer;
  String vaultNote = '';

  void _vaultSoon() {
    if (!enabled) return;
    _vaultTimer?.cancel();
    _vaultTimer = Timer(const Duration(seconds: 15), () => unawaited(vaultSyncNow()));
  }

  Future<void> vaultSyncNow() async {
    if (!enabled || _vaultBusy) return;
    try {
      if (_api == null) {
        account ??= await _gsi.signInSilently();
        await _connect();
      }
      await syncVault();
    } catch (_) {}
  }

  /// Before creating a new private folder: is there already one in Drive (from another phone)?
  Future<bool> adoptVaultFromDrive() async {
    if (!enabled) return false;
    await vaultSyncNow();
    return Vault.i.exists;
  }

  Future<List<int>> _bytesOf(drive.DriveApi api, String id) async {
    final media = await api.files.get(id, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
    final bytes = <int>[];
    await for (final c in media.stream) {
      bytes.addAll(c);
    }
    return bytes;
  }

  Future<String> _put(drive.DriveApi api, String folder, String name, List<int> bytes, String? id, {bool resumable = false}) async {
    final media = drive.Media(Stream.value(bytes), bytes.length, contentType: 'application/octet-stream');
    if (id != null) {
      await api.files.update(drive.File(), id, uploadMedia: media);
      return id;
    }
    final f = await api.files.create(drive.File()
      ..name = name
      ..parents = [folder], uploadMedia: media, uploadOptions: resumable ? drive.ResumableUploadOptions() : drive.UploadOptions.defaultOptions);
    return f.id!;
  }

  /// Keeps the encrypted private folder identical on every phone that uses this Drive.
  /// Drive only ever sees the locked file; the code stays on the phones.
  Future<void> syncVault() async {
    final api = _api;
    if (api == null || _vaultBusy) return;
    _vaultBusy = true;
    try {
      final v = Vault.i;
      await v.load();
      final (root, _, _, _) = await _folders();
      final folder = await _folder('Vault', root, 'driveVault');
      final remoteFiles = <String, String>{}; // name -> Drive id
      String? page;
      do {
        final r = await api.files.list(q: "'$folder' in parents and trashed=false", $fields: 'nextPageToken, files(id, name)', pageSize: 1000, pageToken: page, spaces: 'drive');
        for (final f in r.files ?? <drive.File>[]) {
          if (f.id != null && f.name != null) remoteFiles[f.name!] = f.id!;
        }
        page = r.nextPageToken;
      } while (page != null);
      final remoteId = remoteFiles['vault.json'];
      final remoteStr = remoteId == null ? null : utf8.decode(await _bytesOf(api, remoteId));
      final remote = remoteStr == null ? null : jsonDecode(remoteStr) as Map<String, dynamic>;
      final localStr = await v.readLocalString();

      Future<void> push() async {
        final str = (await v.readLocalString())!;
        final r = v.rev;
        remoteFiles['vault.json'] = await _put(api, folder, 'vault.json', utf8.encode(str), remoteFiles['vault.json']);
        await v.markSynced(r);
      }

      Future<void> files() async {
        final have = (await v.localFileIds()).toSet();
        for (final id in have) {
          final n = 'f_$id.enc';
          if (!remoteFiles.containsKey(n)) remoteFiles[n] = await _put(api, folder, n, await v.readRaw(id), null, resumable: true);
        }
        for (final e in remoteFiles.entries.toList()) {
          if (!e.key.startsWith('f_') || !e.key.endsWith('.enc')) continue;
          final id = e.key.substring(2, e.key.length - 4);
          if (v.delFiles.contains(id)) {
            try {
              await api.files.delete(e.value);
            } catch (_) {}
            remoteFiles.remove(e.key);
          } else if (!have.contains(id)) {
            await v.writeRaw(id, await _bytesOf(api, e.value));
          }
        }
        if (v.delFiles.isNotEmpty) await v.clearDeleted();
      }

      if (localStr == null && remote == null) return;
      if (localStr == null) {
        await v.adoptBlob(remoteStr!); // new phone / reinstall: the private folder comes back (needs the code)
        await files();
        return;
      }
      if (v.vid.isEmpty) {
        if (!v.unlocked) return; // an older folder gets its identity the next time it is opened
        await v.save();
      }
      if (remote == null) {
        await push();
        await files();
        return;
      }
      if (remote['vid'] != v.vid) {
        vaultNote = 'Drive already holds a different private folder – nothing was changed';
        return;
      }
      final rr = (remote['rev'] as num?)?.toInt() ?? 0;
      if (rr > v.rev) {
        if (!v.dirty) {
          await v.adoptBlob(remoteStr!);
        } else if (v.unlocked) {
          final rd = await v.decryptBlobData(remoteStr!);
          if (rd == null) {
            await files();
            return;
          }
          v.mergeData(rd); // both phones changed it: keep both
          v.bumpTo(rr);
          await v.save();
          await push();
        } else {
          await files();
          return; // both changed: merged as soon as it is unlocked
        }
      } else if (v.dirty || v.rev > rr) {
        await push();
      }
      await files();
    } finally {
      _vaultBusy = false;
    }
  }

  /// Sync now: pull what the other phone added, then push ours.
  Future<void> syncNow() {
    _pulledAt = DateTime(2000);
    return sweep(records: true);
  }

  Future<void> sweep({bool records = false}) async {
    if (!enabled || busy) return;
    busy = true;
    notifyListeners();
    try {
      await _sweep(records);
    } catch (e) {
      if (_authErr(e)) {
        // token ran out – get a fresh one and try once more
        try {
          await _connect(fresh: true);
          await _sweep(records);
        } catch (e2) {
          lastError = '$e2';
          status = 'Will retry automatically';
        }
      } else {
        lastError = '$e';
        status = 'Will retry automatically';
      }
    }
    busy = false;
    notifyListeners();
  }

  Future<void> _ready() async {
    account ??= await _gsi.signInSilently();
    if (account == null) throw 'Signed out – tap Connect again';
    if (_api == null || DateTime.now().difference(_connectedAt).inMinutes > 40) await _connect(fresh: _api != null);
  }

  Future<void> _sweep(bool records) async {
    await _ready();
    final (root, photos, videos, docs) = await _folders();
    // two-way sync: bring in whatever the other phone added to this Drive (new photos, videos, notes, chat)
    if (DateTime.now().difference(_pulledAt).inMinutes >= 8) {
      final e = await restoreFromDrive();
      if (e == null) {
        _pulledAt = DateTime.now();
        try {
          await syncVault();
        } catch (_) {}
      } else {
        lastError = e;
      }
    }
    final open = Store.i.list('memories').any((m) => m['path'] != null && !backedUp.contains(m['id'].toString()));
    if (open || !_ticked) {
      // the ticks always follow what is really in Drive
      final ix = await _index(maxAgeSec: 120);
      _setDone({for (final m in Store.i.list('memories')) if (_isIn(ix, m) == true) m['id'].toString()});
      _ticked = true;
      await Store.i.saveQuiet();
      notifyListeners();
    }
    final todo = Store.i.list('memories').where((m) => m['path'] != null && !backedUp.contains(m['id'].toString())).toList();
    var n = 0, k = 0;
    for (final m in todo) {
      final f = File(m['path'].toString());
      if (!f.existsSync()) continue;
      if (DateTime.now().difference(_connectedAt).inMinutes > 40) await _connect(fresh: true);
      final id = m['id'].toString();
      if (++k % 10 == 0) await Store.i.saveQuiet(); // keep progress if the app is closed
      final sum = await _md5Of(id, f.path);
      final ix = await _index(maxAgeSec: 180);
      if (ix.byMd5.containsKey(sum) || (m['remote'] == true && ix.byMem.containsKey(id))) {
        _markDone(id); // the same photo/video is already in Drive (from this phone or the other one)
        continue;
      }
      status = 'Uploading ${++n} of ${todo.length}…';
      notifyListeners();
      final fn = f.path.split('/').last.replaceFirst(RegExp(r'^[a-z0-9]+_'), ''); // drop our internal id prefix
      final name = m['doc'] == true && (m['caption'] ?? '').toString().trim().isNotEmpty
          ? '${m['caption'].toString().trim()}.${fn.split('.').last}'
          : '${m['date'] ?? ''} ${(m['caption'] ?? '').toString().trim()} $fn'.trim();
      final meta = drive.File()
        ..appProperties = {'memId': id}
        ..name = name.length > 120 ? name.substring(name.length - 120) : name
        ..parents = [m['doc'] == true ? docs : m['video'] == true ? videos : photos]
        ..description = [if ((m['caption'] ?? '').toString().isNotEmpty) m['caption'], if ((m['tag'] ?? '').toString().isNotEmpty) m['tag'], if (m['from'] != null) 'by ${m['from']}'].join(' · ');
      final up = await _api!.files.create(meta, uploadMedia: drive.Media(f.openRead(), await f.length()), uploadOptions: drive.ResumableUploadOptions(), $fields: 'id, name, createdTime, parents, appProperties, md5Checksum, size');
      if (up.md5Checksum != null && up.md5Checksum != sum) {
        await _api!.files.delete(up.id!);
        throw 'An upload was damaged on the way, trying again later';
      }
      ix.add(up);
      _markDone(id);
      await Store.i.saveQuiet(); // no full-app redraw after every upload
    }
    await Store.i.saveQuiet();
    if (records || todo.isNotEmpty) await _uploadRecords(_api!, root);
    status = 'All backed up ✓';
    lastError = null;
    await _setQuiet('driveLast', DateTime.now().millisecondsSinceEpoch);
  }

  /// After a reinstall: bring the records (profile, notes, feeds, growth, vaccines…) and every
  /// memory file back from this baby's Drive. Only adds what the phone doesn't have yet.
  Future<String?> restoreFromDrive() async {
    if (_api == null) return 'Not connected to Drive';
    try {
      status = 'Checking Google Drive…';
      notifyListeners();
      final rf = await _api!.files.list(q: "name='little_one_records.json' and trashed=false", $fields: 'files(id, modifiedTime)', orderBy: 'modifiedTime desc', pageSize: 1, spaces: 'drive');
      final rec = rf.files?.isNotEmpty == true ? rf.files!.first : null;
      final ix = await _index();

      // what this phone already has, by id and by content (the same photo is never shown twice)
      final mine = Store.i.list('memories');
      final have = {for (final m in mine) if (m['path'] != null || m['cloud'] == true) m['id'].toString()};
      final gone = ((Store.i.d['memGone'] as List?) ?? []).map((e) => e.toString()).toSet();
      final sums = <String?>{
        for (final m in mine) if (have.contains(m['id'].toString())) m['md5']?.toString() ?? _md5Known(m['id'].toString()),
        for (final id in gone) _md5Known(id), // a deleted photo must not come back through its twin
      }..remove(null);
      final todo = [
        for (final id in ix.byMem.keys)
          if (!have.contains(id) && !gone.contains(id) && sums.add(ix.biggest(id)!.md5Checksum)) (ix.biggest(id)!, id),
      ];

      // records only when they changed since the last look, or when photos need their captions
      var recs = <String, dynamic>{};
      final stamp = rec?.modifiedTime?.toIso8601String() ?? '';
      if (rec != null && (stamp != _recSeen || todo.isNotEmpty)) {
        recs = Map<String, dynamic>.from(jsonDecode(utf8.decode(await _bytesOf(_api!, rec.id!))) as Map);
        await _setQuiet('driveRecFile', rec.id);
        if (stamp != _recSeen) {
          final was = jsonEncode(Store.i.d);
          mergeRecords(recs);
          if (jsonEncode(Store.i.d) != was) await Store.i.save();
          _recSeen = stamp;
        }
      }
      final meta = <String, Map<String, dynamic>>{
        for (final m in (recs['memories'] as List? ?? []))
          if (m is Map) m['id'].toString(): Map<String, dynamic>.from(m),
      };

      final dir = Directory('${(await getApplicationDocumentsDirectory()).path}/memories');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      var n = 0, ok = 0;
      for (final (f, id) in todo) {
        n++;
        status = 'Restoring memory $n of ${todo.length}…';
        notifyListeners();
        if (DateTime.now().difference(_connectedAt).inMinutes > 40) await _connect(fresh: true);
        final parent = (f.parents?.isNotEmpty == true) ? (ix.folders[f.parents!.first] ?? '') : '';
        final m = meta[id] ?? <String, dynamic>{};
        final name = f.name ?? '$id.jpg';
        final file = File('${dir.path}/${id}_${name.replaceAll(RegExp(r'[^\w.\- ]'), '_')}');
        final part = File('${file.path}.part');
        try {
          final media = await _api!.files.get(f.id!, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
          await media.stream.pipe(part.openWrite());
          if (_Index._size(f) != part.lengthSync()) throw 'cut off';
          await part.rename(file.path);
        } catch (_) {
          try {
            if (part.existsSync()) part.deleteSync();
          } catch (_) {}
          continue;
        }
        final date = (m['date'] ?? f.createdTime?.toIso8601String() ?? '').toString();
        final item = <String, dynamic>{
          'id': id,
          'path': file.path,
          'fname': name,
          'date': date.length >= 10 ? date.substring(0, 10) : date,
          'caption': m['caption'] ?? '',
          'tag': m['tag'] ?? '',
          'video': parent == 'Videos' || m['video'] == true,
          if (parent == 'Documents' || m['doc'] == true) 'doc': true,
          if (m['from'] != null) 'from': m['from'],
          if (m['reacts'] != null) 'reacts': m['reacts'],
          'remote': true,
        };
        // read the list again: photos may have been added or deleted while this one was downloading
        final list = Store.i.list('memories');
        final at = list.indexWhere((x) => x['id'].toString() == id);
        if (at >= 0) {
          list[at] = {...list[at], ...item, 'url': null, 'urls': null};
        } else {
          list.add(item);
        }
        Store.i.d['memories'] = list;
        if (f.md5Checksum != null) _rememberMd5(id, f.md5Checksum!);
        _markDone(id);
        ok++;
        ok % 10 == 0 ? await Store.i.save() : await Store.i.saveQuiet();
      }
      if (ok > 0) await Store.i.save();
      status = ok == 0 ? 'Up to date ✓' : 'Restored $ok memories ✓';
      notifyListeners();
      return null;
    } catch (e) {
      if (_authErr(e)) rethrow; // the caller signs in again and retries
      status = 'Restore did not finish – will retry';
      notifyListeners();
      return 'Restore: $e';
    }
  }

  Future<void> _uploadRecords(drive.DriveApi api, String root) async {
    final recs = buildRecords();
    // never replace a backup with an empty phone (e.g. right after a reinstall)
    if (['memories', 'notes', 'feeds', 'nappies', 'sleeps', 'growth', 'vax', 'cries', 'voices', 'chat'].every((k) => (recs[k] as List?)?.isEmpty ?? true)) return;
    final body = const JsonEncoder.withIndent(' ').convert({...recs, 'savedAt': null});
    if (body == _lastRecHash) return;
    final bytes = utf8.encode(const JsonEncoder.withIndent(' ').convert(recs));
    final folder = await _folder('Records', root, 'driveRecords');
    var id = Store.i.settings['driveRecFile']?.toString();
    if (id == null) {
      // reinstall: reuse the existing records file instead of making a second one
      final r = await api.files.list(q: "name='little_one_records.json' and '$folder' in parents and trashed=false", $fields: 'files(id)', spaces: 'drive');
      id = r.files?.isNotEmpty == true ? r.files!.first.id : null;
      if (id != null) await _setQuiet('driveRecFile', id);
    }
    final media = drive.Media(Stream.value(bytes), bytes.length, contentType: 'application/json');
    try {
      if (id != null) {
        await api.files.update(drive.File(), id, uploadMedia: media);
      } else {
        throw 'new';
      }
    } catch (_) {
      final f = await api.files.create(drive.File()
        ..name = 'little_one_records.json'
        ..parents = [folder], uploadMedia: drive.Media(Stream.value(bytes), bytes.length, contentType: 'application/json'));
      await _setQuiet('driveRecFile', f.id);
    }
    _lastRecHash = body;
  }
}


/// Everything worth keeping, as one JSON-able map (used for the Drive backup and for Wi-Fi sync).
Map<String, dynamic> buildRecords() {
  return <String, dynamic>{
    'baby': Store.i.profile,
    for (final k in Store.i.d.keys)
      if (!_phoneOnly.contains(k) && Store.i.d[k] != null) k: Store.i.d[k],
    'settings': {for (final e in Store.i.settings.entries) if (!e.key.startsWith('drive')) e.key: e.value},
    'memories': Store.i.list('memories').map((m) => {for (final k in ['id', 'caption', 'tag', 'date', 'video', 'doc', 'from', 'reacts']) if (m[k] != null) k: m[k]}).toList(),
    'savedAt': DateTime.now().toIso8601String(),
    };
}

/// Add what this phone is missing from another phone's records. Never removes anything.
void mergeRecords(Map<String, dynamic> recs) {
  final bp = recs['baby'];
  if (bp is Map && bp.isNotEmpty) Store.i.d['profile'] = Map<String, dynamic>.from(bp);
  final entries = recs.entries.toList()..sort((a, b) => (b.key.startsWith('tomb_') ? 1 : 0).compareTo(a.key.startsWith('tomb_') ? 1 : 0));
  for (final e in entries) {
    final k = e.key, src = e.value;
    if (_phoneOnly.contains(k) || k == 'baby' || k == 'memories' || k == 'savedAt' || src == null) continue;
    if (src is List) {
      // lists (notes, feeds, chat, tombstones…): add what this phone doesn't have yet
      final local = (Store.i.d[k] as List? ?? []).toList();
      final seen = local.map((x) => jsonEncode(x)).toSet();
      final tomb = ((Store.i.d['tomb_$k'] as List?) ?? []).map((t) => t.toString()).toSet();
      final ids = {for (final x in local) if (x is Map && x['id'] != null) x['id'].toString()};
      for (final x in src) {
        if (x is Map && tomb.contains(x['id']?.toString())) continue; // deleted on a phone: keep it deleted
        if (x is Map && x['id'] != null && !ids.add(x['id'].toString())) continue; // already here, maybe with other details
        if (seen.add(jsonEncode(x))) local.add(x);
      }
      if (k == 'chat') local.sort((a, b) => ((a as Map)['at'] as num? ?? 0).compareTo((b as Map)['at'] as num? ?? 0));
      Store.i.d[k] = local;
    } else if (src is Map) {
      // maps (settings, mala…): fill in keys this phone doesn't have
      final local = Map<String, dynamic>.from((Store.i.d[k] as Map?) ?? {});
      for (final x in src.entries) {
        local.putIfAbsent(x.key.toString(), () => x.value);
      }
      Store.i.d[k] = local;
    }
  }
  if (recs['settings'] is Map) {
    final st = Map<String, dynamic>.from(Store.i.d['settings'] as Map);
    for (final x in (recs['settings'] as Map).entries) {
      st.putIfAbsent(x.key.toString(), () => x.value);
    }
    Store.i.d['settings'] = st;
  }
}
