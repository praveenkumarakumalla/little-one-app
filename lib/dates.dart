import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:alarm/alarm.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart' hide NotificationSettings;
import 'package:path_provider/path_provider.dart';
import 'package:timezone/timezone.dart' as tz;

import 'moments.dart';
import 'store.dart';
import 'voice.dart';

/// One reminder moment: several special days on the same date are spoken together.
class DateSlot {
  final DateTime at, day;
  final int n; // 0 = day before 8 AM, 1 = day before 8 PM, 2 = the day itself 7 AM
  final List<Map<String, dynamic>> items;
  DateSlot(this.at, this.day, this.n, this.items);
  int get id => ((day.year % 100) * 10000 + day.month * 100 + day.day) * 10 + n; // 2.6–9.9 million: used by nothing else
}

/// Birthdays, anniversaries and other special days, with spoken reminders
/// the day before at 8 AM and 8 PM, and on the day at 7 AM. They ring with the app closed too.
class Dates {
  static const _noteBase = 10000000;
  static const _max = 120; // the nearest reminders; planned again every time the app opens
  static const kinds = {'birthday': ('🎂', 'Birthday'), 'anniversary': ('💍', 'Anniversary'), 'special': ('⭐', 'Special day')};

  static String emoji(Map m) => (kinds[m['kind']] ?? kinds['special']!).$1;
  static bool get on => Store.i.d['datesOff'] != true;

  /// The day it falls on in [year] (29 Feb becomes 28 Feb in other years).
  static DateTime _inYear(DateTime d, int year) {
    final last = DateTime(year, d.month + 1, 0).day;
    return DateTime(year, d.month, d.day > last ? last : d.day);
  }

  static bool isOn(Map m, DateTime day) {
    final d = DateTime.tryParse('${m['date']}');
    if (d == null) return false;
    final o = m['yearly'] == true ? _inYear(d, day.year) : d;
    return o.year == day.year && o.month == day.month && o.day == day.day;
  }

  /// Next time it happens (today counts); null when a one-time date is over.
  static DateTime? next(Map m, [DateTime? from]) {
    final d = DateTime.tryParse('${m['date']}');
    if (d == null) return null;
    final now = from ?? DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    if (m['yearly'] != true) return d.isBefore(today) ? null : DateTime(d.year, d.month, d.day);
    final o = _inYear(d, today.year);
    return o.isBefore(today) ? _inYear(d, today.year + 1) : o;
  }

  static List<DateTime> _times(DateTime day) => [
        DateTime(day.year, day.month, day.day - 1, 8),
        DateTime(day.year, day.month, day.day - 1, 20),
        DateTime(day.year, day.month, day.day, 7),
      ];

  static List<DateSlot> slots() {
    if (!on) return [];
    final soon = DateTime.now().add(const Duration(seconds: 30));
    final days = <DateTime, List<Map<String, dynamic>>>{};
    for (final m in Store.i.list('dates')) {
      final a = next(m);
      if (a == null) continue;
      days.putIfAbsent(a, () => []).add(m);
      if (m['yearly'] == true) days.putIfAbsent(next(m, DateTime(a.year, a.month, a.day + 1))!, () => []).add(m);
    }
    final out = <DateSlot>[];
    for (final e in days.entries) {
      final t = _times(e.key);
      for (var n = 0; n < 3; n++) {
        if (t[n].isAfter(soon)) out.add(DateSlot(t[n], e.key, n, e.value));
      }
    }
    out.sort((a, b) => a.at.compareTo(b.at));
    return out.length > _max ? out.sublist(0, _max) : out;
  }

  /// The hourly talking baby stays quiet at this moment, so the reminder is heard.
  static bool busyAt(DateTime t) => slots().any((s) => s.at == t);

  static DateTime? firstReminder(Map m) {
    final a = next(m);
    if (a == null) return null;
    final now = DateTime.now();
    for (final t in [..._times(a), if (m['yearly'] == true) ..._times(next(m, DateTime(a.year, a.month, a.day + 1))!)]) {
      if (t.isAfter(now)) return t;
    }
    return null;
  }

  // ---------- words ----------

  /// (Telugu, same words in Devanagari, English) – which one is spoken depends on the phone's voices.
  static (String, String, String) _words(List<Map<String, dynamic>> items, bool today) {
    final te = StringBuffer(), dev = StringBuffer(), en = StringBuffer();
    for (final m in items) {
      final t = m['title'].toString();
      switch (m['kind']) {
        case 'birthday':
          te.write('${today ? 'ఈ రోజు' : 'రేపు'} $t పుట్టినరోజు! విష్ చేయడం మర్చిపోకండి. ');
          dev.write('${today ? 'ई रोजु' : 'रेपु'} $t पुट्टिनरोजु! विश चेयडम मर्चिपोकंडि. ');
          en.write("${today ? 'Today' : 'Tomorrow'} is $t's birthday! Don't forget to wish. ");
        case 'anniversary':
          te.write('${today ? 'ఈ రోజు' : 'రేపు'} $t పెళ్లిరోజు! విష్ చేయడం మర్చిపోకండి. ');
          dev.write('${today ? 'ई रोजु' : 'रेपु'} $t पेल्लिरोजु! विश चेयडम मर्चिपोकंडि. ');
          en.write("${today ? 'Today' : 'Tomorrow'} is $t's anniversary! Don't forget to wish. ");
        default:
          te.write('${today ? 'ఈ రోజు' : 'రేపు'} $t. మర్చిపోకండి! ');
          dev.write('${today ? 'ई रोजु' : 'रेपु'} $t. मर्चिपोकंडि! ');
          en.write("${today ? 'Today' : 'Tomorrow'}: $t. Don't forget! ");
      }
    }
    return (te.toString().trim(), dev.toString().trim(), en.toString().trim());
  }

  static String _title(DateSlot s) => '${emoji(s.items.first)} ${s.n == 2 ? 'Today' : 'Tomorrow'}: ${s.items.map((m) => m['title']).join(', ')}';

  static String _body(DateSlot s) => s.items.map((m) {
        final note = (m['note'] ?? '').toString();
        return ['${m['title']} – ${(kinds[m['kind']] ?? kinds['special']!).$2}', if (years(m, s.day) != null) years(m, s.day)!, if (note.isNotEmpty) note].join(' · ');
      }).join('\n');

  /// "turns 30" / "5 years", when the real year was entered.
  static String? years(Map m, DateTime day) {
    final d = DateTime.tryParse('${m['date']}');
    if (d == null || m['yearly'] != true || day.year <= d.year) return null;
    final n = day.year - d.year;
    return m['kind'] == 'birthday' ? 'turns $n' : '$n year${n == 1 ? '' : 's'}';
  }

  static Future<void> hear(Map<String, dynamic> m) {
    final w = _words([m], false);
    return Voice.i.say(w.$1, dev: w.$2, lat: w.$3);
  }

  // ---------- planning ----------

  static String _sig = '';
  static Timer? _t;
  static Future<void> _chain = Future.value();
  static String _now() => '${jsonEncode(Store.i.d['dates'])}|$on';

  /// Plans now, and again whenever the list changes (here, from the family or from Drive).
  static Future<void> init() async {
    _sig = _now();
    Store.i.addListener(() {
      final s = _now();
      if (s == _sig) return;
      _sig = s;
      _t?.cancel();
      _t = Timer(const Duration(seconds: 1), reschedule);
    });
    await reschedule();
  }

  static Future<void> reschedule() => _chain = _chain.then((_) => _plan()).catchError((_) {});

  static Future<void> _plan() async {
    final want = slots();
    final ids = want.map((s) => s.id).toSet();
    final dir = Directory('${(await getApplicationDocumentsDirectory()).path}/dates');
    if (!dir.existsSync()) dir.createSync(recursive: true);

    final old = {for (final a in await Alarm.getAlarms()) if (a.id >= 2000000 && a.id < _noteBase) a.id: a};
    for (final id in old.keys) {
      if (!ids.contains(id)) await Alarm.stop(id);
    }
    final n = Moments.plugin;
    final notes = {for (final p in await n.pendingNotificationRequests()) if (p.id >= _noteBase) p.id: p};
    for (final id in notes.keys) {
      if (!ids.contains(id - _noteBase)) await n.cancel(id);
    }

    final used = <String>{};
    for (final s in want) {
      final title = _title(s), body = _body(s);
      try {
        final w = _words(s.items, s.n == 2);
        final wav = '${dir.path}/${crypto.md5.convert(utf8.encode('${Voice.i.lang}|${w.$1}'))}.wav';
        used.add(wav);
        final f = File(wav);
        bool good() => f.existsSync() && f.lengthSync() > 2000;
        if (!good()) await Voice.i.synthToFile('${w.$1} ... ${w.$1} ... ${w.$1}', wav, dev: '${w.$2} ... ${w.$2} ... ${w.$2}', lat: '${w.$3} ... ${w.$3} ... ${w.$3}');
        final audio = good() ? wav : 'assets/audio/alarm.wav';
        final o = old[s.id];
        if (o == null || o.dateTime != s.at || o.assetAudioPath != audio || o.notificationSettings.title != title || o.notificationSettings.body != body) {
          await Alarm.set(
            alarmSettings: AlarmSettings(
              id: s.id,
              dateTime: s.at,
              assetAudioPath: audio,
              loopAudio: false,
              vibrate: true,
              androidFullScreenIntent: false,
              allowAlarmOverlap: true, // also heard when the feed alarm is ringing
              warningNotificationOnKill: false,
              volumeSettings: VolumeSettings.fade(volume: 0.9, fadeDuration: const Duration(milliseconds: 600), volumeEnforced: false),
              notificationSettings: NotificationSettings(title: title, body: body, stopButton: 'OK', iconColor: const Color(0xFFEE5D8E)),
            ),
          );
        }
      } catch (_) {}
      try {
        // the voice's own notification goes away when it stops talking; this silent one stays until it is seen
        final p = notes[_noteBase + s.id];
        if (p == null || p.title != title || p.body != body) {
          await n.zonedSchedule(
            _noteBase + s.id,
            title,
            body,
            tz.TZDateTime.from(s.at.add(const Duration(minutes: 1)), tz.local),
            NotificationDetails(
              android: AndroidNotificationDetails('dates', 'Birthdays & special days', channelDescription: 'Stays after the voice reminder', importance: Importance.high, priority: Priority.high, playSound: false, enableVibration: false, styleInformation: BigTextStyleInformation(body)),
            ),
            androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
            payload: 'dates',
          );
        }
      } catch (_) {}
    }
    for (final e in dir.listSync()) {
      if (e is File && !used.contains(e.path)) e.deleteSync();
    }
  }
}
