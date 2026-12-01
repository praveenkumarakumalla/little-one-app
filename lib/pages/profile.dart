import 'package:file_selector/file_selector.dart' show openFile, XTypeGroup;
import 'package:flutter/material.dart';

import '../drive_backup.dart';
import '../lan_sync.dart';
import '../updater.dart';
import 'package:share_plus/share_plus.dart';

import '../data.dart';
import '../store.dart';

class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});
  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  late final TextEditingController name, father, mother;
  DateTime? date;
  TimeOfDay? time;
  String place = 'Nellore';

  @override
  void initState() {
    super.initState();
    final p = Store.i.profile;
    name = TextEditingController(text: (p['name'] ?? '').toString());
    father = TextEditingController(text: (p['father'] ?? '').toString());
    mother = TextEditingController(text: (p['mother'] ?? '').toString());
    date = DateTime.tryParse((p['birthDate'] ?? '').toString());
    final t = (p['birthTime'] ?? '').toString().split(':');
    if (t.length == 2) time = TimeOfDay(hour: int.tryParse(t[0]) ?? 0, minute: int.tryParse(t[1]) ?? 0);
    if (places.containsKey(p['place'])) place = p['place'].toString();
  }

  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Her details')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        TextField(controller: name, decoration: const InputDecoration(labelText: "Baby's name", border: OutlineInputBorder())),
        const SizedBox(height: 12),
        ListTile(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: Theme.of(context).colorScheme.outline)),
          title: Text(date == null ? 'Date of birth' : 'Born ${dmy(date!)}'),
          trailing: const Icon(Icons.calendar_month),
          onTap: () async {
            final d = await showDatePicker(context: context, firstDate: DateTime(2020), lastDate: DateTime(2035), initialDate: date ?? DateTime.now());
            if (d != null) setState(() => date = d);
          },
        ),
        const SizedBox(height: 12),
        ListTile(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: Theme.of(context).colorScheme.outline)),
          title: Text(time == null ? 'Time of birth' : 'Time ${time!.format(context)}'),
          trailing: const Icon(Icons.schedule),
          onTap: () async {
            final t = await showTimePicker(context: context, initialTime: time ?? const TimeOfDay(hour: 18, minute: 18));
            if (t != null) setState(() => time = t);
          },
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          initialValue: place,
          decoration: const InputDecoration(labelText: 'Place of birth', border: OutlineInputBorder()),
          items: places.keys.map((p) => DropdownMenuItem(value: p, child: Text(p))).toList(),
          onChanged: (v) => setState(() => place = v ?? 'Nellore'),
        ),
        const SizedBox(height: 12),
        TextField(controller: father, decoration: const InputDecoration(labelText: 'Father (optional)', border: OutlineInputBorder())),
        const SizedBox(height: 12),
        TextField(controller: mother, decoration: const InputDecoration(labelText: 'Mother (optional)', border: OutlineInputBorder())),
        const SizedBox(height: 16),
        FilledButton(
          style: FilledButton.styleFrom(padding: const EdgeInsets.all(16)),
          onPressed: () async {
            if (name.text.trim().isEmpty || date == null) {
              _snack('Add her name and date of birth.');
              return;
            }
            await Store.i.setProfile({
              'name': name.text.trim(),
              'birthDate': ymd(date!),
              'birthTime': time == null ? '' : '${time!.hour.toString().padLeft(2, '0')}:${time!.minute.toString().padLeft(2, '0')}',
              'place': place,
              'father': father.text.trim(),
              'mother': mother.text.trim(),
            });
            if (context.mounted) Navigator.pop(context);
          },
          child: const Text('Save'),
        ),
        const Divider(height: 40),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Text('🎁', style: TextStyle(fontSize: 26)),
          title: const Text('Check for app updates'),
          subtitle: const Text('The app also checks by itself and asks you to update'),
          onTap: () => Updater.check(context, manual: true),
        ),
        const SizedBox(height: 8),
        ListenableBuilder(
          listenable: DriveBackup.i,
          builder: (context, _) {
            final b = DriveBackup.i;
            final last = Store.i.settings['driveLast'];
            final when = last is int ? DateTime.fromMillisecondsSinceEpoch(last) : null;
            return Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('☁️ Google Drive auto-backup', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 4),
                  Text(b.enabled
                      ? 'Connected: ${b.email ?? ''}\nEvery photo & video (original quality) and all notes/records go to the "Little One – ${Store.i.babyName}" folder automatically.'
                      : 'Connect ${Store.i.babyName}\'s Google account. Every new photo & video is saved to Drive in original quality, plus notes, events, growth and vaccines.'),
                  if (!b.enabled && b.status.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 6), child: Text(b.status, style: const TextStyle(fontWeight: FontWeight.w700))),
                  if (b.enabled) ...[
                    const SizedBox(height: 6),
                    Text('✅ ${b.uploaded} saved · ⏳ ${b.pending} waiting${when == null ? '' : ' · last ${when.day}/${when.month} ${when.hour.toString().padLeft(2, '0')}:${when.minute.toString().padLeft(2, '0')}'}'),
                    if (b.status.isNotEmpty) Text(b.status, style: const TextStyle(fontWeight: FontWeight.w700)),
                    if (b.lastError != null) Text(b.lastError!, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Colors.redAccent)),
                  ],
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, children: [
                    if (!b.enabled)
                      FilledButton.icon(
                        icon: b.busy ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.add_to_drive),
                        label: Text(b.busy ? 'Connecting…' : 'Connect Google Drive'),
                        onPressed: b.busy ? null : () async {
                          final err = await b.connect();
                          if (err != null && context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
                        },
                      )
                    else ...[
                      FilledButton.icon(
                        icon: b.busy ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.cloud_upload),
                        label: const Text('Sync now'),
                        onPressed: b.busy ? null : b.syncNow,
                      ),
                      TextButton(onPressed: b.busy ? null : () => _dedupe(context, b), child: const Text('Remove duplicates')),
                      TextButton(onPressed: b.disconnect, child: const Text('Disconnect')),
                    ],
                  ]),
                ]),
              ),
            );
          },
        ),
        const SizedBox(height: 8),
        ListenableBuilder(
          listenable: LanSync.i,
          builder: (context, _) {
            final l = LanSync.i;
            return Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('📲 Sync with the other phone (same Wi‑Fi)', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 4),
                  const Text('Photos, videos, notes and chat go straight from one phone to the other: no Google account, original quality. Open Little One on the other phone, then tap the button here. Works both ways.'),
                  if (l.myAddress.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text('This phone: ${l.myAddress}', style: const TextStyle(fontSize: 12))),
                  if (l.status.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 6), child: Text(l.status, style: const TextStyle(fontWeight: FontWeight.w700))),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, children: [
                    FilledButton.icon(
                      icon: l.busy ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.sync),
                      label: const Text('Get from other phone'),
                      onPressed: l.busy ? null : () => _lanPull(context),
                    ),
                    TextButton(onPressed: l.busy ? null : () => _lanPull(context, ask: true), child: const Text('Type address')),
                  ]),
                ]),
              ),
            );
          },
        ),
        const SizedBox(height: 16),
        const Text('Backup', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
        const Text('Save feeds, notes, vaccines and events to Google Drive or WhatsApp, so nothing is lost if the phone changes. Photos stay in the phone gallery.'),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
            child: OutlinedButton.icon(
              icon: const Icon(Icons.backup),
              label: const Text('Save backup'),
              onPressed: () async {
                final path = await Store.i.exportBackup();
                await Share.shareXFiles([XFile(path)], text: 'Little One diary backup');
              },
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: OutlinedButton.icon(
              icon: const Icon(Icons.restore),
              label: const Text('Restore'),
              onPressed: () async {
                final f = await openFile(acceptedTypeGroups: [const XTypeGroup(label: 'Backup', extensions: ['json'])]);
                if (f == null) return;
                try {
                  await Store.i.importBackup(f.path);
                  _snack('Backup restored');
                } catch (_) {
                  _snack('That file is not a Little One backup.');
                }
              },
            ),
          ),
        ]),
      ]),
    );
  }
}


/// Wi-Fi sync: automatic search, or ask for the other phone's address first.
Future<void> _lanPull(BuildContext context, {bool ask = false}) async {
  String? manual;
  if (ask) {
    final c = TextEditingController();
    manual = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Other phone\'s address'),
        content: TextField(controller: c, autofocus: true, keyboardType: TextInputType.url, decoration: const InputDecoration(hintText: 'e.g. 192.168.1.12:47653')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Connect')),
        ],
      ),
    );
    if (manual == null) return;
  }
  final err = await LanSync.i.pull(manual: manual);
  if (err != null && context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
}


/// Drive: move identical copies of the same photo/video to the Drive trash (asks first).
Future<void> _dedupe(BuildContext context, DriveBackup b) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Remove duplicate photos?'),
      content: const Text('If the same photo or video is in Drive more than once, one copy is kept and the extra copies are moved to the Google Drive trash (you can still restore them from there for 30 days).'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Remove duplicates')),
      ],
    ),
  );
  if (ok != true) return;
  final msg = await b.trashDuplicates();
  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
}
