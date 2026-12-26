import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

/// Small grid pictures (480 px), made once per photo and only for photos that are really on screen.
/// They stay on the phone even when the original is only in Google Drive.
class Thumbs {
  static Directory? _dir;
  static Future<void>? _initing;
  static final _have = <String>{}, _checked = <String>{}, _failed = <String>{}, _queued = <String>{};
  static final _queue = <(String, String)>[];
  static bool _running = false;
  static final ready = ValueNotifier<int>(0);

  static File _file(String id) => File('${_dir!.path}/${id}_480.png');
  static bool failed(String id) => _failed.contains(id);

  static File? get(String id, String? path) {
    if (_dir == null) {
      _init().then((_) => ready.value++);
      return null;
    }
    if (_checked.add(id) && _file(id).existsSync()) _have.add(id);
    if (_have.contains(id)) return _file(id);
    if (path != null && !_failed.contains(id) && _queued.add(id)) {
      _queue.add((id, path));
      _run();
    }
    return null;
  }

  /// Makes sure the small picture exists (used before the original is removed from the phone).
  static Future<bool> ensure(String id, String path) async {
    await _init();
    if (_file(id).existsSync()) return true;
    return _make(id, path);
  }

  static Future<void> _init() => _initing ??= () async {
        final d = Directory('${(await getApplicationSupportDirectory()).path}/thumbs');
        if (!d.existsSync()) d.createSync(recursive: true);
        _dir = d;
      }();

  static Future<bool> _make(String id, String path) async {
    try {
      final buf = await ui.ImmutableBuffer.fromFilePath(path);
      final codec = await ui.instantiateImageCodecFromBuffer(buf, targetWidth: 480);
      final frame = await codec.getNextFrame();
      final png = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      frame.image.dispose();
      codec.dispose();
      if (png == null) throw 'no picture';
      final tmp = File('${_file(id).path}.part');
      await tmp.writeAsBytes(png.buffer.asUint8List());
      await tmp.rename(_file(id).path);
      _have.add(id);
      return true;
    } catch (_) {
      _failed.add(id); // cannot be decoded: never try it again in a loop
      return false;
    }
  }

  static Future<void> _run() async {
    if (_running) return;
    _running = true;
    while (_queue.isNotEmpty) {
      final (id, path) = _queue.removeLast(); // newest request = what is on screen now
      await _make(id, path);
      _queued.remove(id);
      ready.value++;
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    _running = false;
  }
}

class ThumbImage extends StatelessWidget {
  final String id;
  final String? path;
  final BoxFit fit;
  const ThumbImage({super.key, required this.id, this.path, this.fit = BoxFit.cover});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: Thumbs.ready,
        builder: (_, __, ___) {
          final f = Thumbs.get(id, path);
          if (f != null) return Image.file(f, fit: fit, gaplessPlayback: true, errorBuilder: (_, __, ___) => const Icon(Icons.broken_image));
          if (path != null && Thumbs.failed(id)) return Image.file(File(path!), fit: fit, cacheWidth: 480, gaplessPlayback: true, errorBuilder: (_, __, ___) => const Icon(Icons.broken_image));
          return const ColoredBox(color: Color(0xFFFFE3EE));
        },
      );
}
