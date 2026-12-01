import 'dart:async';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:share_plus/share_plus.dart';

import '../drive_backup.dart';
import '../vault.dart';

void openVault(BuildContext context) => Navigator.push(
      context,
      MaterialPageRoute(settings: const RouteSettings(name: '/vault'), builder: (_) => const VaultPage()),
    );

void _snack(BuildContext context, String m) {
  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
}

/// Copy, and wipe the clipboard again after 30 seconds.
Future<void> _copy(BuildContext context, String v) async {
  await Clipboard.setData(ClipboardData(text: v));
  _snack(context, 'Copied – clears in 30 seconds');
  Timer(const Duration(seconds: 30), () async {
    final c = await Clipboard.getData('text/plain');
    if (c?.text == v) await Clipboard.setData(const ClipboardData(text: ''));
  });
}

String _itemText(Map<String, dynamic> it, {required bool secrets}) {
  final b = StringBuffer('🔐 ${it['title']}\n');
  for (final x in (it['fields'] as List? ?? [])) {
    final m = x as Map;
    if (m['v'].toString().trim().isEmpty) continue;
    if (m['s'] == true && !secrets) continue; // passwords / PINs only when asked
    b.writeln('${m['l']}: ${m['v']}');
  }
  final n = (it['note'] ?? '').toString().trim();
  if (n.isNotEmpty) b.writeln('Notes: $n');
  return b.toString().trimRight();
}

/// Share one item or a whole folder (mail, WhatsApp…). Passwords and files only if switched on.
Future<void> _shareItems(BuildContext context, String title, List<Map<String, dynamic>> items) async {
  if (items.isEmpty) return _snack(context, 'Nothing to share here yet');
  var secrets = false, withFiles = false;
  final hasFiles = items.any((i) => (i['files'] as List? ?? []).isNotEmpty);
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, set) => AlertDialog(
        title: const Text('Share'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(items.length == 1 ? items.first['title'].toString() : '$title · ${items.length} items', style: const TextStyle(fontWeight: FontWeight.w800)),
          const SizedBox(height: 8),
          SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('Include passwords & PINs'), value: secrets, onChanged: (v) => set(() => secrets = v)),
          if (hasFiles) SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('Include attached files'), value: withFiles, onChanged: (v) => set(() => withFiles = v)),
          const SizedBox(height: 4),
          Text('Shared messages are not encrypted: anyone who gets them can read them. Share only with people you trust.', style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.error)),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Share')),
        ],
      ),
    ),
  );
  if (ok != true) return;
  final text = items.map((i) => _itemText(i, secrets: secrets)).join('\n\n');
  Vault.i.markExternal(); // leaving for the mail / WhatsApp app must not lock the folder
  try {
    final xs = <XFile>[];
    if (withFiles) {
      for (final it in items) {
        for (final f in (it['files'] as List? ?? [])) {
          final m = f as Map;
          xs.add(XFile((await Vault.i.tempFile(m['id'].toString(), m['name'].toString())).path));
        }
      }
    }
    if (xs.isEmpty) {
      await Share.share(text, subject: title);
    } else {
      await Share.shareXFiles(xs, text: text, subject: title);
    }
  } catch (e) {
    if (context.mounted) _snack(context, 'Could not share: $e');
  }
}

class VaultPage extends StatefulWidget {
  const VaultPage({super.key});
  @override
  State<VaultPage> createState() => _VaultPageState();
}

class _VaultPageState extends State<VaultPage> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Vault.i.addListener(_onChange);
    Vault.i.load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    Vault.i.removeListener(_onChange);
    Future.microtask(Vault.i.lock); // after this page is gone, so nothing rebuilds while it unmounts
    super.dispose();
  }

  void _onChange() {
    // locked (by hand, idle or leaving the app): close any open folder/item pages
    if (!Vault.i.unlocked && mounted) Navigator.of(context).popUntil((r) => r.settings.name == '/vault' || r.isFirst);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) {
      Vault.i.clearExternal();
    } else if (s == AppLifecycleState.paused && !Vault.i.external) {
      Vault.i.lock();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Vault.i,
      builder: (context, _) {
        final v = Vault.i;
        if (!v.loaded) return const Scaffold(body: Center(child: CircularProgressIndicator()));
        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) => v.touch(),
          child: v.unlocked ? const _Home() : _Gate(exists: v.exists),
        );
      },
    );
  }
}

// ---------------------------------------------------------------- lock screen

class _Gate extends StatefulWidget {
  final bool exists;
  const _Gate({required this.exists});
  @override
  State<_Gate> createState() => _GateState();
}

class _GateState extends State<_Gate> {
  final code = TextEditingController(), again = TextEditingController();
  String? err;
  bool busy = false, show = false;
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (_) {
      if (Vault.i.lockedOut && mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    code.dispose();
    again.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    final c = code.text.trim();
    if (!widget.exists) {
      if (c.length < 4) return setState(() => err = 'Use at least 4 characters');
      if (c != again.text.trim()) return setState(() => err = 'The two codes are not the same');
      setState(() {
        busy = true;
        err = null;
      });
      if (await DriveBackup.i.adoptVaultFromDrive()) {
        if (mounted) {
          setState(() {
            busy = false;
            code.clear();
            again.clear();
            err = 'Your private folder was found in Google Drive. Enter its code to open it.';
          });
        }
        return;
      }
      await Vault.i.setup(c);
    } else {
      setState(() {
        busy = true;
        err = null;
      });
      final ok = await Vault.i.unlock(c);
      if (!ok && mounted) {
        setState(() {
          busy = false;
          code.clear();
          err = Vault.i.lockedOut ? null : 'Wrong code (${Vault.i.fails} wrong ${Vault.i.fails == 1 ? 'try' : 'tries'})';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final locked = Vault.i.lockedOut;
    return Scaffold(
      appBar: AppBar(title: const Text('Private folder')),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Container(
                width: 84,
                height: 84,
                decoration: BoxDecoration(color: cs.primaryContainer, shape: BoxShape.circle),
                child: Icon(Icons.lock_rounded, size: 40, color: cs.onPrimaryContainer),
              ),
              const SizedBox(height: 18),
              Text(widget.exists ? 'Enter your code' : 'Create your private lock', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
              const SizedBox(height: 8),
              Text(
                widget.exists
                    ? 'Passwords, insurance, banking and documents are kept safe in here.'
                    : 'This folder keeps your logins, insurance, bank details and documents. Everything is encrypted on this phone. Choose the code that opens it – for example your mobile number.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 18),
              TextField(
                controller: code,
                obscureText: !show,
                autofocus: true,
                keyboardType: TextInputType.visiblePassword,
                onSubmitted: (_) => widget.exists && !locked ? _go() : null,
                decoration: InputDecoration(
                  labelText: 'Code',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(icon: Icon(show ? Icons.visibility_off : Icons.visibility), onPressed: () => setState(() => show = !show)),
                ),
              ),
              if (!widget.exists) ...[
                const SizedBox(height: 12),
                TextField(controller: again, obscureText: !show, keyboardType: TextInputType.visiblePassword, decoration: const InputDecoration(labelText: 'Repeat the code', border: OutlineInputBorder())),
                const SizedBox(height: 10),
                Text('There is no way to recover this code. If you forget it, this folder cannot be opened.', textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: cs.error)),
              ],
              if (err != null) Padding(padding: const EdgeInsets.only(top: 10), child: Text(err!, style: TextStyle(color: cs.error, fontWeight: FontWeight.w700))),
              if (locked) Padding(padding: const EdgeInsets.only(top: 10), child: Text('Too many wrong tries. Try again in ${Vault.i.secondsLeft} s.', style: TextStyle(color: cs.error, fontWeight: FontWeight.w700), textAlign: TextAlign.center)),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: busy || locked ? null : _go,
                  child: busy ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)) : Text(widget.exists ? 'Unlock' : 'Create private folder'),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- folders

const _kinds = {
  'email': 'Email accounts',
  'system': 'Computers & systems',
  'insurance': 'Insurance',
  'bank': 'Net banking',
  'card': 'Cards & IDs',
  'custom': 'Other (logins)',
};
const _emojis = ['📁', '📧', '💻', '🛡️', '🏦', '🪪', '💳', '🏠', '🚗', '📱', '🔑', '📄', '🧾', '💼', '🎓', '✈️'];

class _Home extends StatefulWidget {
  const _Home();
  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  final q = TextEditingController();

  Future<void> _newFolder() async {
    final name = TextEditingController();
    var emoji = '📁', kind = 'custom';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: const Text('New folder'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              TextField(controller: name, autofocus: true, textCapitalization: TextCapitalization.sentences, decoration: const InputDecoration(labelText: 'Folder name')),
              const SizedBox(height: 14),
              const Text('Icon', style: TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final e in _emojis)
                  InkWell(
                    onTap: () => set(() => emoji = e),
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(borderRadius: BorderRadius.circular(10), border: Border.all(color: e == emoji ? Theme.of(ctx).colorScheme.primary : Colors.transparent, width: 2)),
                      child: Text(e, style: const TextStyle(fontSize: 24)),
                    ),
                  ),
              ]),
              const SizedBox(height: 14),
              const Text('What goes inside', style: TextStyle(fontWeight: FontWeight.w700)),
              DropdownButton<String>(
                isExpanded: true,
                value: kind,
                items: [for (final e in _kinds.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) => set(() => kind = v ?? 'custom'),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Create')),
          ],
        ),
      ),
    );
    if (ok == true && name.text.trim().isNotEmpty) {
      Vault.i.addFolder(name.text.trim(), emoji, kind);
      await Vault.i.save();
      if (mounted) setState(() {});
    }
  }

  Future<void> _folderMenu(Map<String, dynamic> f) async {
    final act = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.edit_outlined), title: const Text('Rename'), onTap: () => Navigator.pop(c, 'rename')),
          ListTile(leading: const Icon(Icons.delete_outline), title: const Text('Delete folder and everything in it'), onTap: () => Navigator.pop(c, 'delete')),
        ]),
      ),
    );
    if (act == 'rename') {
      final c = TextEditingController(text: f['name'].toString());
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Rename folder'),
          content: TextField(controller: c, autofocus: true),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save'))],
        ),
      );
      if (ok == true && c.text.trim().isNotEmpty) {
        f['name'] = c.text.trim();
        await Vault.i.save();
        if (mounted) setState(() {});
      }
    } else if (act == 'delete') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Delete "${f['name']}"?'),
          content: const Text('All items and files inside it are deleted for good.'),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete'))],
        ),
      );
      if (ok == true) {
        await Vault.i.removeFolder(f['id'].toString());
        if (mounted) setState(() {});
      }
    }
  }

  Future<void> _changeCode() async {
    final o = TextEditingController(), n = TextEditingController();
    String? err;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: const Text('Change code'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: o, obscureText: true, decoration: const InputDecoration(labelText: 'Current code')),
            TextField(controller: n, obscureText: true, decoration: const InputDecoration(labelText: 'New code (4+ characters)')),
            if (err != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(err!, style: TextStyle(color: Theme.of(ctx).colorScheme.error))),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(
              onPressed: () async {
                if (n.text.trim().length < 4) return set(() => err = 'Use at least 4 characters');
                final e = await Vault.i.changeCode(o.text.trim(), n.text.trim());
                if (e != null) return set(() => err = e);
                if (ctx.mounted) Navigator.pop(ctx);
                _snack(context, 'Code changed');
              },
              child: const Text('Change'),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _results(String query) {
    final low = query.toLowerCase();
    final out = <Widget>[];
    for (final f in Vault.i.folders) {
      for (final it in Vault.i.itemsOf(f)) {
        final hay = [it['title'], it['note'], for (final x in (it['fields'] as List? ?? [])) if ((x as Map)['s'] != true) '${x['l']} ${x['v']}'].join(' ').toLowerCase();
        if (hay.contains(low)) {
          out.add(ListTile(
            leading: Text(f['emoji'].toString(), style: const TextStyle(fontSize: 26)),
            title: Text(it['title'].toString()),
            subtitle: Text(f['name'].toString()),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => ItemPage(folderId: f['id'].toString(), itemId: it['id'].toString()))).then((_) => setState(() {})),
          ));
        }
      }
    }
    if (out.isEmpty) out.add(const Padding(padding: EdgeInsets.all(24), child: Center(child: Text('Nothing found'))));
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final folders = Vault.i.folders;
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('🔐 Private folder'),
        actions: [
          IconButton(tooltip: 'Lock now', icon: const Icon(Icons.lock_outline), onPressed: Vault.i.lock),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'gen') showDialog<void>(context: context, builder: (_) => const _GenDialog());
              if (v == 'code') _changeCode();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'gen', child: Text('Password generator')),
              PopupMenuItem(value: 'code', child: Text('Change code')),
            ],
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 32), children: [
        TextField(
          controller: q,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            hintText: 'Search everything',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: q.text.isEmpty ? null : IconButton(icon: const Icon(Icons.close), onPressed: () => setState(q.clear)),
            filled: true,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
          ),
        ),
        const SizedBox(height: 14),
        if (q.text.trim().isNotEmpty)
          ..._results(q.text.trim())
        else
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 12,
            crossAxisSpacing: 12,
            childAspectRatio: 1.15,
            children: [
              for (final f in folders)
                Card(
                  elevation: 0,
                  color: cs.surfaceContainerHighest,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => FolderPage(folderId: f['id'].toString()))).then((_) => setState(() {})),
                    onLongPress: () => _folderMenu(f),
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                        Text(f['emoji'].toString(), style: const TextStyle(fontSize: 36)),
                        Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(f['name'].toString(), maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                          Text('${Vault.i.itemsOf(f).length} ${Vault.i.itemsOf(f).length == 1 ? 'item' : 'items'}', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                        ]),
                      ]),
                    ),
                  ),
                ),
              Card(
                elevation: 0,
                color: Colors.transparent,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20), side: BorderSide(color: cs.outlineVariant, width: 1.5)),
                child: InkWell(
                  borderRadius: BorderRadius.circular(20),
                  onTap: _newFolder,
                  child: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.add_rounded, size: 34, color: cs.primary), const SizedBox(height: 4), Text('New folder', style: TextStyle(fontWeight: FontWeight.w700, color: cs.primary))])),
                ),
              ),
            ],
          ),
        const SizedBox(height: 18),
        Text(
          '${DriveBackup.i.enabled ? '☁️ Kept in sync on your other phones through Google Drive (always encrypted).' : 'Connect Google Drive in Profile to keep this folder safe and in sync on your other phones.'}\nLocks by itself after 3 idle minutes or when you leave the app. Long-press a folder to rename or delete it.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
        ),
      ]),
    );
  }
}

// ---------------------------------------------------------------- items in a folder

class FolderPage extends StatefulWidget {
  final String folderId;
  const FolderPage({super.key, required this.folderId});
  @override
  State<FolderPage> createState() => _FolderPageState();
}

class _FolderPageState extends State<FolderPage> {
  @override
  Widget build(BuildContext context) {
    final f = Vault.i.folder(widget.folderId);
    if (f == null) return const Scaffold(body: Center(child: Text('Folder not found')));
    final items = Vault.i.itemsOf(f);
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text('${f['emoji']}  ${f['name']}'), actions: [IconButton(tooltip: 'Share this whole folder', icon: const Icon(Icons.share_outlined), onPressed: () => _shareItems(context, f['name'].toString(), items))]),
      floatingActionButton: FloatingActionButton.extended(
        icon: const Icon(Icons.add),
        label: const Text('Add'),
        onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => ItemPage(folderId: widget.folderId))).then((_) => setState(() {})),
      ),
      body: items.isEmpty
          ? Center(child: Padding(padding: const EdgeInsets.all(32), child: Text('Nothing here yet.\nTap Add to save your first item.', textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant, fontSize: 16))))
          : ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 90), children: [
              for (final it in items)
                Card(
                  elevation: 0,
                  color: cs.surfaceContainerHighest,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    title: Text(it['title'].toString(), style: const TextStyle(fontWeight: FontWeight.w800)),
                    subtitle: Text(_sub(it)),
                    trailing: (it['files'] as List? ?? []).isEmpty ? const Icon(Icons.chevron_right) : Row(mainAxisSize: MainAxisSize.min, children: [const Icon(Icons.attach_file, size: 18), Text('${(it['files'] as List).length}'), const Icon(Icons.chevron_right)]),
                    onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => ItemPage(folderId: widget.folderId, itemId: it['id'].toString()))).then((_) => setState(() {})),
                  ),
                ),
            ]),
    );
  }

  String _sub(Map<String, dynamic> it) {
    for (final x in (it['fields'] as List? ?? [])) {
      final m = x as Map;
      if (m['s'] != true && m['v'].toString().trim().isNotEmpty) return m['v'].toString();
    }
    return 'Tap to open';
  }
}

// ---------------------------------------------------------------- one item (view / edit)

class _F {
  final TextEditingController l, v;
  bool s;
  _F(String label, String value, this.s)
      : l = TextEditingController(text: label),
        v = TextEditingController(text: value);
}

class ItemPage extends StatefulWidget {
  final String folderId;
  final String? itemId;
  const ItemPage({super.key, required this.folderId, this.itemId});
  @override
  State<ItemPage> createState() => _ItemPageState();
}

class _ItemPageState extends State<ItemPage> {
  late final Map<String, dynamic> folder;
  Map<String, dynamic>? item;
  bool editing = false, busy = false;
  final title = TextEditingController(), note = TextEditingController();
  final fs = <_F>[];
  List<Map<String, dynamic>> files = [];
  final added = <String>[]; // files added during this edit (removed again if the edit is dropped)
  final removed = <String>[]; // files removed during this edit (deleted for real on save)
  final shown = <int>{};

  @override
  void initState() {
    super.initState();
    folder = Vault.i.folder(widget.folderId)!;
    if (widget.itemId != null) {
      item = Vault.i.itemsOf(folder).where((x) => x['id'] == widget.itemId).firstOrNull;
    }
    _load();
    editing = item == null;
  }

  void _load() {
    fs.clear();
    files = [for (final f in (item?['files'] as List? ?? [])) Map<String, dynamic>.from(f as Map)];
    if (item == null) {
      for (final t in Vault.template(folder['kind'].toString())) {
        fs.add(_F(t[0] as String, '', t[1] as bool));
      }
    } else {
      title.text = item!['title'].toString();
      note.text = (item!['note'] ?? '').toString();
      for (final x in (item!['fields'] as List? ?? [])) {
        final m = x as Map;
        fs.add(_F(m['l'].toString(), m['v'].toString(), m['s'] == true));
      }
    }
  }

  Future<void> _save() async {
    final t = title.text.trim();
    if (t.isEmpty) return _snack(context, 'Give it a name first');
    final fields = [
      for (final f in fs)
        if (f.l.text.trim().isNotEmpty || f.v.text.trim().isNotEmpty) {'l': f.l.text.trim(), 'v': f.v.text, 's': f.s},
    ];
    final now = DateTime.now().toIso8601String();
    if (item == null) {
      item = <String, dynamic>{'id': Vault.newId(), 'created': now};
      (folder['items'] as List).add(item);
    }
    item!['title'] = t;
    item!['fields'] = fields;
    item!['note'] = note.text;
    item!['files'] = files;
    item!['at'] = now;
    await Vault.i.save();
    for (final id in removed) {
      await Vault.i.deleteFile(id);
    }
    added.clear();
    removed.clear();
    if (mounted) setState(() => editing = false);
  }

  Future<void> _discard() async {
    for (final id in added) {
      await Vault.i.deleteFile(id);
    }
    added.clear();
    removed.clear();
    if (item == null) {
      if (mounted) Navigator.pop(context);
      return;
    }
    _load();
    if (mounted) setState(() => editing = false);
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete this item?'),
        content: const Text('Its details and files are deleted for good.'),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete'))],
      ),
    );
    if (ok != true || item == null) return;
    for (final f in (item!['files'] as List? ?? [])) {
      await Vault.i.deleteFile((f as Map)['id'].toString());
    }
    Vault.i.markGone(item!['id'].toString());
    (folder['items'] as List).remove(item);
    await Vault.i.save();
    if (mounted) Navigator.pop(context);
  }

  Future<void> _addFiles() async {
    Vault.i.markExternal();
    final picked = await openFiles();
    if (picked.isEmpty) return;
    setState(() => busy = true);
    var skipped = 0;
    for (final x in picked) {
      final Uint8List bytes = await x.readAsBytes();
      if (bytes.length > 25 * 1024 * 1024) {
        skipped++;
        continue;
      }
      final id = await Vault.i.addFile(bytes);
      added.add(id);
      files.add({'id': id, 'name': x.name, 'size': bytes.length});
    }
    if (mounted) setState(() => busy = false);
    if (skipped > 0) _snack(context, '$skipped file(s) over 25 MB were skipped');
  }

  Future<void> _openFile(Map<String, dynamic> f) async {
    final name = f['name'].toString();
    final low = name.toLowerCase();
    try {
      if (['.jpg', '.jpeg', '.png', '.webp', '.gif'].any(low.endsWith)) {
        final b = await Vault.i.readFile(f['id'].toString());
        if (!mounted) return;
        await Navigator.push(context, MaterialPageRoute(builder: (_) => _ImageView(name: name, bytes: b)));
      } else {
        Vault.i.markExternal();
        final file = await Vault.i.tempFile(f['id'].toString(), name);
        final r = await OpenFilex.open(file.path);
        if (r.type != ResultType.done) _snack(context, r.message);
      }
    } catch (e) {
      _snack(context, 'Could not open: $e');
    }
  }

  String _size(int b) => b > 1048576 ? '${(b / 1048576).toStringAsFixed(1)} MB' : '${(b / 1024).ceil()} KB';

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return PopScope(
      canPop: !editing,
      onPopInvokedWithResult: (didPop, _) async {
        if (!didPop && editing) {
          final drop = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('Discard changes?'),
              actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep editing')), FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Discard'))],
            ),
          );
          if (drop == true) await _discard();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(editing ? (item == null ? 'New item' : 'Edit') : title.text),
          actions: [
            if (editing) TextButton(onPressed: busy ? null : _save, child: const Text('Save')),
            if (!editing) IconButton(tooltip: 'Share', icon: const Icon(Icons.share_outlined), onPressed: () => _shareItems(context, title.text, [item!])),
            if (!editing) IconButton(icon: const Icon(Icons.edit_outlined), onPressed: () => setState(() => editing = true)),
            if (!editing) IconButton(icon: const Icon(Icons.delete_outline), onPressed: _delete),
          ],
        ),
        body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 40), children: editing ? _editBody(cs) : _viewBody(cs)),
      ),
    );
  }

  List<Widget> _viewBody(ColorScheme cs) {
    final w = <Widget>[];
    for (var i = 0; i < fs.length; i++) {
      final f = fs[i];
      if (f.v.text.isEmpty) continue;
      final hide = f.s && !shown.contains(i);
      w.add(Card(
        elevation: 0,
        color: cs.surfaceContainerHighest,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: ListTile(
          title: Text(f.l.text, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          subtitle: Text(hide ? '••••••••••' : f.v.text, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            if (f.s) IconButton(icon: Icon(hide ? Icons.visibility : Icons.visibility_off), onPressed: () => setState(() => hide ? shown.add(i) : shown.remove(i))),
            IconButton(icon: const Icon(Icons.copy_rounded), onPressed: () => _copy(context, f.v.text)),
          ]),
        ),
      ));
    }
    if (note.text.trim().isNotEmpty) {
      w.add(Card(
        elevation: 0,
        color: cs.surfaceContainerHighest,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text('Notes', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)), const SizedBox(height: 4), SelectableText(note.text)])),
      ));
    }
    if (files.isNotEmpty) {
      w.add(const Padding(padding: EdgeInsets.fromLTRB(4, 12, 4, 6), child: Text('Documents & photos', style: TextStyle(fontWeight: FontWeight.w800))));
      for (final f in files) {
        w.add(Card(
          elevation: 0,
          color: cs.surfaceContainerHighest,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          child: ListTile(
            leading: Icon(f['name'].toString().toLowerCase().endsWith('.pdf') ? Icons.picture_as_pdf_outlined : Icons.insert_drive_file_outlined),
            title: Text(f['name'].toString(), maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(_size((f['size'] as num).toInt())),
            onTap: () => _openFile(f),
          ),
        ));
      }
    }
    if (w.isEmpty) w.add(const Padding(padding: EdgeInsets.all(32), child: Center(child: Text('Nothing saved in this item yet. Tap the pencil to add details.'))));
    return w;
  }

  List<Widget> _editBody(ColorScheme cs) {
    return [
      TextField(controller: title, textCapitalization: TextCapitalization.sentences, decoration: const InputDecoration(labelText: 'Name (e.g. Gmail – personal)', border: OutlineInputBorder())),
      const SizedBox(height: 14),
      for (var i = 0; i < fs.length; i++)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Card(
            elevation: 0,
            color: cs.surfaceContainerHighest,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 6, 10),
              child: Column(children: [
                Row(children: [
                  Expanded(child: TextField(controller: fs[i].l, style: const TextStyle(fontSize: 13), decoration: const InputDecoration(hintText: 'Label', border: InputBorder.none, isDense: true))),
                  IconButton(visualDensity: VisualDensity.compact, tooltip: fs[i].s ? 'Hidden field' : 'Make hidden', icon: Icon(fs[i].s ? Icons.lock : Icons.lock_open, size: 20), onPressed: () => setState(() => fs[i].s = !fs[i].s)),
                  IconButton(visualDensity: VisualDensity.compact, tooltip: 'Remove field', icon: const Icon(Icons.close, size: 20), onPressed: () => setState(() => fs.removeAt(i))),
                ]),
                TextField(
                  controller: fs[i].v,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  decoration: InputDecoration(
                    hintText: 'Value',
                    border: InputBorder.none,
                    isDense: true,
                    suffixIcon: fs[i].s ? IconButton(tooltip: 'Generate a strong password', icon: const Icon(Icons.auto_fix_high, size: 20), onPressed: () => setState(() => fs[i].v.text = genPassword(16))) : null,
                  ),
                ),
              ]),
            ),
          ),
        ),
      Align(alignment: Alignment.centerLeft, child: TextButton.icon(icon: const Icon(Icons.add), label: const Text('Add field'), onPressed: () => setState(() => fs.add(_F('', '', false))))),
      const SizedBox(height: 6),
      TextField(controller: note, minLines: 3, maxLines: 8, decoration: const InputDecoration(labelText: 'Notes', border: OutlineInputBorder(), alignLabelWithHint: true)),
      const SizedBox(height: 16),
      const Text('Documents & photos', style: TextStyle(fontWeight: FontWeight.w800)),
      for (final f in files)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(f['name'].toString().toLowerCase().endsWith('.pdf') ? Icons.picture_as_pdf_outlined : Icons.insert_drive_file_outlined),
          title: Text(f['name'].toString(), maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(_size((f['size'] as num).toInt())),
          trailing: IconButton(
            icon: const Icon(Icons.delete_outline),
            onPressed: () => setState(() {
              files.remove(f);
              final id = f['id'].toString();
              if (added.contains(id)) {
                added.remove(id);
                Vault.i.deleteFile(id);
              } else {
                removed.add(id);
              }
            }),
          ),
        ),
      const SizedBox(height: 6),
      OutlinedButton.icon(
        icon: busy ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.attach_file),
        label: Text(busy ? 'Locking the files…' : 'Add PDF / photo / document'),
        onPressed: busy ? null : _addFiles,
      ),
    ];
  }
}

class _ImageView extends StatelessWidget {
  final String name;
  final Uint8List bytes;
  const _ImageView({required this.name, required this.bytes});
  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(title: Text(name, overflow: TextOverflow.ellipsis), backgroundColor: Colors.black, foregroundColor: Colors.white),
        body: Center(child: InteractiveViewer(maxScale: 6, child: Image.memory(bytes))),
      );
}

// ---------------------------------------------------------------- password generator

class _GenDialog extends StatefulWidget {
  const _GenDialog();
  @override
  State<_GenDialog> createState() => _GenDialogState();
}

class _GenDialogState extends State<_GenDialog> {
  double len = 16;
  bool sym = true;
  late String pw = genPassword(16);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Password generator'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        SelectableText(pw, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, letterSpacing: 0.5)),
        const SizedBox(height: 10),
        Row(children: [
          Text('Length ${len.round()}'),
          Expanded(child: Slider(min: 8, max: 32, divisions: 24, value: len, onChanged: (v) => setState(() { len = v; pw = genPassword(len.round(), symbols: sym); }))),
        ]),
        SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('Symbols'), value: sym, onChanged: (v) => setState(() { sym = v; pw = genPassword(len.round(), symbols: sym); })),
      ]),
      actions: [
        TextButton(onPressed: () => setState(() => pw = genPassword(len.round(), symbols: sym)), child: const Text('New')),
        FilledButton(onPressed: () => _copy(context, pw), child: const Text('Copy')),
      ],
    );
  }
}
