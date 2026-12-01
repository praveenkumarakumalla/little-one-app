import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:path_provider/path_provider.dart';

import 'vault.dart';

import 'store.dart';

/// Automatic backup to the baby's own Google Drive (original quality).
///  • Every photo/video in Memories → "Little One – <name>/Photos" or "/Videos"
///  • Notes, events, growth, vaccines, feeds… → "Little One – <name>/Records/little_one_records.json"
/// Only files this app creates are visible to it (drive.file scope) – it can't read anything else in the Drive.
/// Phone-only state: this phone's family-chat setup, pending sends, file paths and Drive ids.
const _phoneOnly = {'chatCfg', 'memOut', 'memories', 'songFiles', 'driveDone', 'driveRecFile', 'driveIndexed', 'driveOn', 'driveEmail', 'driveLast', 'nameFix1', 'settings', 'driveHash', 'driveSum'};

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
  String _lastRecHash = '';

  bool get enabled => Store.i.settings['driveOn'] == true;
  String? get email => account?.email ?? Store.i.settings['driveEmail']?.toString();
  Set<String> get _done => ((Store.i.d['driveDone'] as List?) ?? []).map((e) => e.toString()).toSet();
  int get uploaded => Store.i.list('memories').where((m) => _done.contains(m['id'].toString())).length;
  int get pending => Store.i.list('memories').where((m) => m['path'] != null && !_done.contains(m['id'].toString()) && File(m['path'].toString()).existsSync()).length;

  Future<void> init() async {
    // new memories and record changes trigger an upload
    final prev = Store.onAdd;
    Store.onAdd = (k, item) {
      prev?.call(k, item);
      if (k == 'memories') _soon();
    };
    Store.i.addListener(_recordsChanged);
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
      await Store.i.setSetting('driveIndexed', false); // look at what this Drive already has before uploading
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
    await Store.i.setSetting(key, id);
    return id;
  }

  Future<(String, String, String, String)> _folders() async {
    final root = await _folder('Little One – ${Store.i.babyName}', null, 'driveRoot');
    final photos = await _folder('Photos', root, 'drivePhotos');
    final videos = await _folder('Videos', root, 'driveVideos');
    final docs = await _folder('Documents', root, 'driveDocs');
    return (root, photos, videos, docs);
  }

  /// Upload everything not in Drive yet (memories first, then the records file if it changed).
  /// Is a file with this checksum already in Drive (uploaded by this phone or the other one)?
  Future<bool> _inDrive(String sum) async {
    try {
      final r = await _api!.files.list(q: "appProperties has { key='sha' and value='$sum' } and trashed=false", $fields: 'files(id)', pageSize: 1, spaces: 'drive');
      return r.files?.isNotEmpty == true;
    } catch (_) {
      return false;
    }
  }

  /// Older uploads have no checksum in Drive. For every one whose file is on this phone, add it.
  Future<void> _backfillShas() async {
    final api = _api;
    if (api == null) return;
    final local = {for (final m in Store.i.list('memories')) if (m['path'] != null) m['id'].toString(): File(m['path'].toString())};
    String? page;
    do {
      final r = await api.files.list(q: "trashed=false and mimeType!='application/vnd.google-apps.folder'", $fields: 'nextPageToken, files(id, appProperties)', pageSize: 1000, pageToken: page, spaces: 'drive');
      for (final f in r.files ?? <drive.File>[]) {
        final id = f.appProperties?['memId'];
        if (id == null || f.appProperties?['sha'] != null) continue;
        final file = local[id];
        if (file == null || !file.existsSync()) continue;
        final sum = await _shaOf(id, file);
        if (sum.startsWith('big-')) continue;
        await api.files.update(drive.File()..appProperties = {'memId': id, 'sha': sum}, f.id!);
        _rememberSums({sum});
      }
      page = r.nextPageToken;
    } while (page != null);
  }

  /// Keep one copy of every identical photo/video in Drive; the extra copies go to the Drive trash.
  Future<String> trashDuplicates() async {
    if (_api == null || busy) return 'Connect Drive first (or wait for the current sync to finish)';
    busy = true;
    status = 'Looking for duplicates…';
    notifyListeners();
    try {
      await _backfillShas();
      final by = <String, List<drive.File>>{};
      String? page;
      do {
        final r = await _api!.files.list(q: "trashed=false and mimeType!='application/vnd.google-apps.folder'", $fields: 'nextPageToken, files(id, createdTime, appProperties)', pageSize: 1000, pageToken: page, spaces: 'drive');
        for (final f in r.files ?? <drive.File>[]) {
          final sh = f.appProperties?['sha'];
          if (sh != null) by.putIfAbsent(sh, () => []).add(f);
        }
        page = r.nextPageToken;
      } while (page != null);
      var n = 0;
      for (final g in by.values) {
        if (g.length < 2) continue;
        g.sort((a, b) => (a.createdTime ?? DateTime(2100)).compareTo(b.createdTime ?? DateTime(2100)));
        for (final f in g.skip(1)) {
          await _api!.files.update(drive.File()..trashed = true, f.id!);
          n++;
        }
      }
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

  Future<void> _sweep(bool records) async {
    {
      account ??= await _gsi.signInSilently();
      if (account == null) throw 'Signed out – tap Connect again';
      if (_api == null || DateTime.now().difference(_connectedAt).inMinutes > 40) await _connect(fresh: _api != null);
      final (root, photos, videos, docs) = await _folders();
      if (Store.i.settings['driveIndexed'] != true) await _indexDrive([photos, videos, docs]);
      // two-way sync: bring in whatever the other phone added to this Drive (new photos, videos, notes, chat)
      if (DateTime.now().difference(_pulledAt).inMinutes >= 8) {
        final e = await restoreFromDrive();
        if (e == null) {
          _pulledAt = DateTime.now();
          try {
            await _backfillShas(); // tag older Drive files with their checksum so copies are recognised
          } catch (_) {}
          try {
            await syncVault();
          } catch (_) {}
        } else {
          lastError = e;
        }
      }
      final todo = Store.i.list('memories').where((m) => m['path'] != null && !_done.contains(m['id'].toString())).toList();
      var n = 0;
      for (final m in todo) {
        final f = File(m['path'].toString());
        if (!f.existsSync()) continue;
        if (DateTime.now().difference(_connectedAt).inMinutes > 40) await _connect(fresh: true);
        final sum = await _shaOf(m['id'].toString(), f);
        if (!_knownSums().contains(sum) && !sum.startsWith('big-') && await _inDrive(sum)) _rememberSums({sum});
        if (_knownSums().contains(sum)) {
          // same photo/video is already in Drive (even under another memory): don't upload it again
          final done = _done..add(m['id'].toString());
          Store.i.d['driveDone'] = done.toList();
          await Store.i.saveQuiet();
          continue;
        }
        status = 'Uploading ${++n} of ${todo.length}…';
        notifyListeners();
        final fn = f.path.split('/').last.replaceFirst(RegExp(r'^[a-z0-9]+_'), ''); // drop our internal id prefix
        final name = m['doc'] == true && (m['caption'] ?? '').toString().trim().isNotEmpty
            ? '${m['caption'].toString().trim()}.${fn.split('.').last}'
            : '${m['date'] ?? ''} ${(m['caption'] ?? '').toString().trim()} $fn'.trim();
        final meta = drive.File()
          ..appProperties = {'memId': m['id'].toString(), 'sha': sum}
          ..name = name.length > 120 ? name.substring(name.length - 120) : name
          ..parents = [m['doc'] == true ? docs : m['video'] == true ? videos : photos]
          ..description = [if ((m['caption'] ?? '').toString().isNotEmpty) m['caption'], if ((m['tag'] ?? '').toString().isNotEmpty) m['tag'], if (m['from'] != null) 'by ${m['from']}'].join(' · ');
        final len = await f.length();
        await _api!.files.create(meta, uploadMedia: drive.Media(f.openRead(), len), uploadOptions: drive.ResumableUploadOptions());
        _rememberSums({sum});
        final done = _done..add(m['id'].toString());
        Store.i.d['driveDone'] = done.toList();
        await Store.i.saveQuiet(); // no full-app redraw after every upload
      }
      if (records || todo.isNotEmpty) await _uploadRecords(_api!, root);
      status = 'All backed up ✓';
      lastError = null;
      await Store.i.setSetting('driveLast', DateTime.now().millisecondsSinceEpoch);
    }
  }

  /// Base file name without our id prefixes ("k3x9_abc12_IMG_2026.jpg" → "IMG_2026.jpg").
  static String _base(String path) {
    var b = path.split('/').last;
    while (RegExp(r'^[a-z0-9]{5,}_').hasMatch(b) && b.indexOf('_') < b.length - 1) {
      b = b.replaceFirst(RegExp(r'^[a-z0-9]{5,}_'), '');
    }
    return b.toLowerCase();
  }

  /// After a reinstall the phone forgets what is already in Drive. Look once at what's there and mark
  /// those memories as done, so nothing is uploaded twice.
  Future<void> _indexDrive(List<String> folders) async {
    status = 'Checking what is already in Drive…';
    notifyListeners();
    final ids = <String>{}, names = <String>{}, sums = <String>{};
    for (final folder in folders) {
      String? page;
      do {
        final r = await _api!.files.list(q: "'$folder' in parents and trashed=false", $fields: 'nextPageToken, files(name, appProperties)', pageSize: 1000, pageToken: page, spaces: 'drive');
        for (final f in r.files ?? <drive.File>[]) {
          final id = f.appProperties?['memId'];
          if (id != null) ids.add(id);
          final sh = f.appProperties?['sha'];
          if (sh != null) sums.add(sh);
          final n = (f.name ?? '').toLowerCase();
          names.add(n);
        }
        page = r.nextPageToken;
      } while (page != null);
    }
    _rememberSums(sums);
    final done = _done;
    for (final m in Store.i.list('memories')) {
      final id = m['id'].toString();
      if (done.contains(id)) continue;
      if (ids.contains(id)) {
        done.add(id);
        continue;
      }
      final p = (m['path'] ?? m['fname'] ?? '').toString();
      if (p.isEmpty) continue;
      final base = _base(p), date = (m['date'] ?? '').toString();
      final cap = (m['caption'] ?? '').toString().trim().toLowerCase();
      if (names.any((n) => n.endsWith(base) && (date.isEmpty || n.startsWith(date))) || (m['doc'] == true && cap.isNotEmpty && names.any((n) => n.startsWith('$cap.')))) {
        done.add(id);
      }
    }
    Store.i.d['driveDone'] = done.toList();
    await Store.i.saveQuiet();
    await Store.i.setSetting('driveIndexed', true);
  }

  /// Checksums of photos/videos already in Drive (stored on each upload as appProperties 'sha').
  Set<String> _knownSums() => ((Store.i.d['driveSum'] as List?) ?? []).map((e) => e.toString()).toSet();

  void _rememberSums(Set<String> more) {
    if (more.isEmpty) return;
    Store.i.d['driveSum'] = {..._knownSums(), ...more}.toList();
  }

  /// SHA-256 of a photo/video, computed once per memory and cached.
  Future<String> _shaOf(String id, File f) async {
    if (f.lengthSync() > 300 * 1024 * 1024) return 'big-$id'; // too big to hash in memory: only de-duplicated by memory id
    final cache = Map<String, dynamic>.from((Store.i.d['driveHash'] as Map?) ?? {});
    final c = cache[id];
    if (c is String) return c;
    final h = await Sha256().hash(await f.readAsBytes());
    final sum = h.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    cache[id] = sum;
    Store.i.d['driveHash'] = cache;
    return sum;
  }

  /// After a reinstall: bring the records (profile, notes, feeds, growth, vaccines…) and every
  /// memory file back from this baby's Drive. Only adds what the phone doesn't have yet.
  Future<String?> restoreFromDrive() async {
    final api = _api;
    if (api == null) return 'Not connected to Drive';
    try {
      status = 'Restoring from Google Drive…';
      notifyListeners();
      final rf = await api.files.list(q: "name='little_one_records.json' and trashed=false", $fields: 'files(id, modifiedTime)', orderBy: 'modifiedTime desc', pageSize: 1, spaces: 'drive');
      final recId = rf.files?.isNotEmpty == true ? rf.files!.first.id : null;
      var recs = <String, dynamic>{};
      if (recId != null) {
        final media = await api.files.get(recId, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
        final bytes = <int>[];
        await for (final c in media.stream) {
          bytes.addAll(c);
        }
        recs = Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map);
        await Store.i.setSetting('driveRecFile', recId);
      }
      mergeRecords(recs);
      final meta = <String, Map<String, dynamic>>{
        for (final m in (recs['memories'] as List? ?? []))
          if (m is Map) m['id'].toString(): Map<String, dynamic>.from(m),
      };

      final folders = <String, String>{};
      String? page;
      do {
        final r = await api.files.list(q: "mimeType='application/vnd.google-apps.folder' and trashed=false", $fields: 'nextPageToken, files(id, name)', pageSize: 1000, pageToken: page, spaces: 'drive');
        for (final f in r.files ?? <drive.File>[]) {
          if (f.id != null) folders[f.id!] = f.name ?? '';
        }
        page = r.nextPageToken;
      } while (page != null);

      // placeholders that never downloaded (no file yet) count as missing, so Drive fills them in
      final have = Store.i.list('memories').where((m) => m['path'] != null).map((m) => m['id'].toString()).toSet();
      final gone = ((Store.i.d['memGone'] as List?) ?? []).map((e) => e.toString()).toSet();
      final todo = <(drive.File, String)>[];
      page = null;
      do {
        final r = await api.files.list(q: "trashed=false and mimeType!='application/vnd.google-apps.folder'", $fields: 'nextPageToken, files(id, name, createdTime, parents, appProperties)', pageSize: 1000, pageToken: page, spaces: 'drive');
        for (final f in r.files ?? <drive.File>[]) {
          final id = f.appProperties?['memId'];
          if (id != null && !have.contains(id) && !gone.contains(id)) todo.add((f, id));
        }
        page = r.nextPageToken;
      } while (page != null);

      final dir = Directory('${(await getApplicationDocumentsDirectory()).path}/memories');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final list = Store.i.list('memories');
      final restoredIds = <String>[];
      var n = 0;
      for (final (f, id) in todo) {
        n++;
        status = 'Restoring memory $n of ${todo.length}…';
        notifyListeners();
        final parent = (f.parents?.isNotEmpty == true) ? (folders[f.parents!.first] ?? '') : '';
        final m = meta[id] ?? <String, dynamic>{};
        final name = f.name ?? '$id.jpg';
        final file = File('${dir.path}/${id}_${name.replaceAll(RegExp(r'[^\w.\- ]'), '_')}');
        try {
          final media = await api.files.get(f.id!, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
          await media.stream.pipe(file.openWrite());
        } catch (_) {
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
        final at = list.indexWhere((x) => x['id'].toString() == id);
        if (at >= 0) {
          list[at] = {...list[at], ...item, 'url': null, 'urls': null};
        } else {
          list.add(item);
        }
        restoredIds.add(id);
      }
      Store.i.d['memories'] = list;
      Store.i.d['driveDone'] = {..._done, ...restoredIds}.toList();
      await Store.i.setSetting('driveIndexed', true);
      await Store.i.save();
      status = recs.isEmpty && restoredIds.isEmpty ? 'Nothing to restore' : 'Restored ${restoredIds.length} memories ✓';
      notifyListeners();
      return null;
    } catch (e) {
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
      if (id != null) await Store.i.setSetting('driveRecFile', id);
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
      await Store.i.setSetting('driveRecFile', f.id);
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
      for (final x in src) {
        if (x is Map && tomb.contains(x['id']?.toString())) continue; // deleted on a phone: keep it deleted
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
