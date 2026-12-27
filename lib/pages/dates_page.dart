import 'package:flutter/material.dart';

import '../data.dart';
import '../dates.dart';
import '../store.dart';

const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const _wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
String _nice(DateTime d) => '${_wd[d.weekday - 1]}, ${d.day} ${_mon[d.month - 1]} ${d.year}';

/// Calendar of birthdays, anniversaries and other special days.
class DatesPage extends StatefulWidget {
  const DatesPage({super.key});
  @override
  State<DatesPage> createState() => _DatesPageState();
}

class _DatesPageState extends State<DatesPage> {
  late DateTime month, day;

  @override
  void initState() {
    super.initState();
    final n = DateTime.now();
    day = DateTime(n.year, n.month, n.day);
    month = DateTime(n.year, n.month);
  }

  void _move(int by) => setState(() {
        month = DateTime(month.year, month.month + by);
        final n = DateTime.now();
        day = n.year == month.year && n.month == month.month ? DateTime(n.year, n.month, n.day) : month;
      });

  Future<void> _edit({Map<String, dynamic>? old}) async {
    final saved = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _EditSheet(old: old, day: day),
    );
    if (saved == null) return;
    // an edited entry gets a new id, so the change also reaches the other family phones
    if (old != null) await Store.i.removeItem('dates', old['id'].toString());
    await Store.i.addItem('dates', saved);
    if (!mounted) return;
    final r = Dates.firstReminder(saved);
    final text = !Dates.on
        ? 'Saved. Voice reminders are switched off on this phone.'
        : r == null
            ? 'Saved. This date is already over, so there is no reminder.'
            : 'Saved ✓ First reminder: ${_nice(r)}, ${r.hour > 12 ? r.hour - 12 : r.hour} ${r.hour < 12 ? 'AM' : 'PM'}';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _delete(Map<String, dynamic> m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Delete "${m['title']}"?'),
        content: const Text('Its reminders stop on every family phone.'),
        actions: [TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Delete'))],
      ),
    );
    if (ok == true) await Store.i.removeItem('dates', m['id'].toString());
  }

  Widget _row(Map<String, dynamic> m, DateTime on) {
    final n = DateTime.now();
    final left = DateTime.utc(on.year, on.month, on.day).difference(DateTime.utc(n.year, n.month, n.day)).inDays;
    final when = left == 0 ? 'Today' : left == 1 ? 'Tomorrow' : left > 1 ? 'In $left days' : '';
    final y = Dates.years(m, on);
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ListTile(
        leading: Text(Dates.emoji(m), style: const TextStyle(fontSize: 28)),
        title: Text(m['title'].toString(), style: const TextStyle(fontWeight: FontWeight.w800)),
        subtitle: Text([_nice(on), if (y != null) y, if ((m['note'] ?? '').toString().isNotEmpty) m['note']].join(' · ')),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (when.isNotEmpty) Text(when, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: left <= 1 ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.primary)),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'edit') _edit(old: m);
              if (v == 'hear') Dates.hear(m);
              if (v == 'del') _delete(m);
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'hear', child: Text('🔊 Hear reminder')),
              PopupMenuItem(value: 'edit', child: Text('✏️ Edit')),
              PopupMenuItem(value: 'del', child: Text('🗑️ Delete')),
            ],
          ),
        ]),
        onTap: () => _edit(old: m),
      ),
    );
  }

  Widget _calendar(List<Map<String, dynamic>> all) {
    final cs = Theme.of(context).colorScheme;
    final n = DateTime.now(), days = DateTime(month.year, month.month + 1, 0).day, pad = month.weekday - 1;
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 4, 10, 12),
        child: Column(children: [
          Row(children: [
            IconButton(tooltip: 'Previous month', onPressed: () => _move(-1), icon: const Icon(Icons.chevron_left)),
            Expanded(child: Text('${_mon[month.month - 1]} ${month.year}', textAlign: TextAlign.center, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
            IconButton(tooltip: 'Next month', onPressed: () => _move(1), icon: const Icon(Icons.chevron_right)),
          ]),
          Row(children: [for (final w in _wd) Expanded(child: Text(w, textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)))]),
          const SizedBox(height: 4),
          for (var r = 0; r * 7 < pad + days; r++)
            Row(children: [
              for (var c = 0; c < 7; c++)
                Expanded(
                  child: Builder(builder: (_) {
                    final k = r * 7 + c - pad + 1;
                    if (k < 1 || k > days) return const SizedBox(height: 48);
                    final d = DateTime(month.year, month.month, k);
                    final here = all.where((m) => Dates.isOn(m, d)).toList();
                    final sel = d == day, today = d.year == n.year && d.month == n.month && d.day == n.day;
                    return InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () => setState(() => day = d),
                      child: Container(
                        height: 48,
                        margin: const EdgeInsets.all(1),
                        decoration: BoxDecoration(
                          color: sel ? cs.primary : here.isNotEmpty ? cs.primaryContainer : null,
                          borderRadius: BorderRadius.circular(14),
                          border: today ? Border.all(color: cs.primary, width: 1.5) : null,
                        ),
                        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                          Text('$k', style: TextStyle(fontWeight: FontWeight.w700, color: sel ? cs.onPrimary : cs.onSurface)),
                          if (here.isNotEmpty) Text(Dates.emoji(here.first), style: const TextStyle(fontSize: 12, height: 1.1)),
                        ]),
                      ),
                    );
                  }),
                ),
            ]),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Store.i,
      builder: (context, _) {
        final all = Store.i.list('dates');
        final here = all.where((m) => Dates.isOn(m, day)).toList();
        final soon = [for (final m in all) if (Dates.next(m) != null) (Dates.next(m)!, m)]..sort((a, b) => a.$1.compareTo(b.$1));
        const head = TextStyle(fontSize: 17, fontWeight: FontWeight.w800);
        return Scaffold(
          appBar: AppBar(title: const Text('Special days')),
          floatingActionButton: FloatingActionButton.extended(onPressed: _edit, icon: const Icon(Icons.add), label: const Text('Add')),
          body: ListView(padding: const EdgeInsets.fromLTRB(12, 4, 12, 100), children: [
            _calendar(all),
            const SizedBox(height: 10),
            Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: Text(_nice(day), style: head)),
            if (here.isEmpty)
              Align(alignment: Alignment.centerLeft, child: TextButton.icon(onPressed: _edit, icon: const Icon(Icons.add), label: const Text('Add something on this day')))
            else
              for (final m in here) _row(m, day),
            const SizedBox(height: 14),
            const Padding(padding: EdgeInsets.symmetric(horizontal: 6), child: Text('Coming up', style: head)),
            if (soon.isEmpty) const Padding(padding: EdgeInsets.all(12), child: Text('No dates saved yet. Pick a day above and tap Add.')),
            for (final (d, m) in soon) _row(m, d),
            const SizedBox(height: 10),
            SwitchListTile(
              title: const Text('Voice reminders on this phone', style: TextStyle(fontWeight: FontWeight.w700)),
              subtitle: const Text('The day before at 8 AM and 8 PM, and on the day at 7 AM'),
              value: Dates.on,
              onChanged: (v) {
                Store.i.d['datesOff'] = !v;
                Store.i.save();
              },
            ),
          ]),
        );
      },
    );
  }
}

class _EditSheet extends StatefulWidget {
  final Map<String, dynamic>? old;
  final DateTime day;
  const _EditSheet({this.old, required this.day});
  @override
  State<_EditSheet> createState() => _EditSheetState();
}

class _EditSheetState extends State<_EditSheet> {
  late final title = TextEditingController(text: (widget.old?['title'] ?? '').toString());
  late final note = TextEditingController(text: (widget.old?['note'] ?? '').toString());
  late String kind = (widget.old?['kind'] ?? 'birthday').toString();
  late bool yearly = widget.old == null || widget.old!['yearly'] == true;
  late DateTime date = DateTime.tryParse('${widget.old?['date']}') ?? widget.day;
  String? err;

  @override
  void dispose() {
    title.dispose();
    note.dispose();
    super.dispose();
  }

  Map<String, dynamic> _item() => {'id': Store.newId(), 'title': title.text.trim(), 'kind': kind, 'date': ymd(date), 'yearly': yearly, 'note': note.text.trim()};

  bool _named() {
    if (title.text.trim().isNotEmpty) return true;
    setState(() => err = 'Type a name first');
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.old == null ? 'Add a special day' : 'Edit', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
          const SizedBox(height: 12),
          Wrap(spacing: 8, children: [
            for (final k in Dates.kinds.entries)
              ChoiceChip(
                label: Text('${k.value.$1} ${k.value.$2}'),
                selected: kind == k.key,
                onSelected: (_) => setState(() {
                  kind = k.key;
                  if (widget.old == null) yearly = kind != 'special';
                }),
              ),
          ]),
          const SizedBox(height: 12),
          TextField(
            controller: title,
            textCapitalization: TextCapitalization.sentences,
            onChanged: (_) => err == null ? null : setState(() => err = null),
            decoration: InputDecoration(labelText: kind == 'special' ? 'What is it?' : 'Whose ${kind == 'birthday' ? 'birthday' : 'anniversary'}?', errorText: err, border: const OutlineInputBorder()),
          ),
          const SizedBox(height: 8),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.event),
            title: Text(_nice(date), style: const TextStyle(fontWeight: FontWeight.w700)),
            subtitle: Text(kind == 'birthday' ? 'Choose the birth year to see the age' : 'Tap to change'),
            trailing: const Icon(Icons.edit_calendar),
            onTap: () async {
              final d = await showDatePicker(context: context, initialDate: date, firstDate: DateTime(1920), lastDate: DateTime(2099, 12, 31));
              if (d != null) setState(() => date = d);
            },
          ),
          SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('Every year'), value: yearly, onChanged: (v) => setState(() => yearly = v)),
          TextField(controller: note, textCapitalization: TextCapitalization.sentences, decoration: const InputDecoration(labelText: 'Note (gift idea, phone number…)', border: OutlineInputBorder())),
          const SizedBox(height: 16),
          Row(children: [
            OutlinedButton.icon(onPressed: () => _named() ? Dates.hear(_item()) : null, icon: const Icon(Icons.volume_up), label: const Text('Hear')),
            const SizedBox(width: 12),
            Expanded(child: FilledButton(onPressed: () => _named() ? Navigator.pop(context, _item()) : null, child: const Text('Save'))),
          ]),
        ]),
      ),
    );
  }
}
