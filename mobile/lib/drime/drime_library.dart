import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:immich_mobile/drime/drime_api.dart';

/// Which kind of file a name stands for, and its type for Drime
abstract final class DrimeMedia {
  static const _videos = {
    'mov': 'video/quicktime',
    'mp4': 'video/mp4',
    'm4v': 'video/x-m4v',
    '3gp': 'video/3gpp',
    'avi': 'video/x-msvideo',
    'mkv': 'video/x-matroska',
    'webm': 'video/webm',
  };
  static const _images = {
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'png': 'image/png',
    'gif': 'image/gif',
    'webp': 'image/webp',
    'heic': 'image/heic',
    'heif': 'image/heif',
    'avif': 'image/avif',
    'bmp': 'image/bmp',
    'tif': 'image/tiff',
    'tiff': 'image/tiff',
    'dng': 'image/x-adobe-dng',
    'jxl': 'image/jxl',
  };

  static String mime(String name) {
    final extension = DrimeApi.extension(name);
    return _images[extension] ?? _videos[extension] ?? 'application/octet-stream';
  }

  static bool isVideo(DrimeEntry entry) =>
      entry.type == 'video' ||
      (entry.mime?.startsWith('video/') ?? false) ||
      _videos.containsKey(DrimeApi.extension(entry.name));

  static bool isMedia(DrimeEntry entry) =>
      entry.type == 'image' ||
      entry.type == 'video' ||
      (entry.mime?.startsWith('image/') ?? false) ||
      (entry.mime?.startsWith('video/') ?? false);
}

/// The list of photos hidden in the iPhone app, as it lies in "Camera uploads" (`HiddenSync.swift`). It is only read
/// here. For each file the later change counts; at the same time, or in doubt, the photo stays hidden.
class DrimeHiddenList {
  static const name = 'drime-photos-hidden.json';

  final Map<int, ({bool hidden, double at})> _entries = {};
  final Map<String, ({bool hidden, double at})> _hashes = {};

  DrimeHiddenList(List<({Map<String, dynamic> json, double written})> copies) {
    var newest = 0.0;
    for (final copy in copies) {
      final marks = copy.json['marks'];
      if (marks is! List) {
        continue;
      }
      newest = max(newest, copy.written);
      for (final mark in marks.whereType<Map>()) {
        final flag = (hidden: mark['h'] != false, at: (mark['t'] as num?)?.toDouble() ?? 0);
        _later(_entries, (mark['e'] as num).toInt(), flag);
        if (mark['s'] case final String hash when hash.isNotEmpty) {
          _later(_hashes, hash.toLowerCase(), flag);
        }
      }
    }
    // a list of version 1 is whole by itself: only the newest counts, and only when it is newer than those of version 2
    final old = copies.where((copy) => copy.json['marks'] is! List).toList()
      ..sort((a, b) => b.written.compareTo(a.written));
    if (old.isEmpty || old.first.written <= newest) {
      return;
    }
    final flag = (hidden: true, at: old.first.written);
    for (final id in (old.first.json['entries'] as List? ?? const []).whereType<num>()) {
      _later(_entries, id.toInt(), flag);
    }
    for (final hash in (old.first.json['hashes'] as List? ?? const []).whereType<String>()) {
      _later(_hashes, hash.toLowerCase(), flag);
    }
  }

  static bool isList(String file) => file == name || file == '.$name';

  static void _later<K>(Map<K, ({bool hidden, double at})> map, K key, ({bool hidden, double at}) flag) {
    final known = map[key];
    if (known == null || flag.at > known.at || (flag.at == known.at && flag.hidden)) {
      map[key] = flag;
    }
  }

  bool hides(DrimeEntry entry) => (_entries[entry.id] ?? _hashes[entry.fileHash])?.hidden ?? false;
}

class DrimeItem {
  final DrimeEntry entry;

  /// Path below "Camera uploads"; null for a file elsewhere in the Drive that is known to hold a photo of this phone
  final String? folder;
  final bool isVideo;

  /// The motion of a Live Photo is part of its picture
  final bool isMotion;
  final int? motionId;

  /// Base64 of the SHA-256, the form in which the app compares it with the files on this phone. Unique in the library.
  final String checksum;

  const DrimeItem({
    required this.entry,
    required this.folder,
    required this.isVideo,
    required this.isMotion,
    required this.motionId,
    required this.checksum,
  });

  DateTime get taken =>
      entry.capturedAt ?? entry.lastModified ?? entry.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  static List<DrimeItem> build(Iterable<(DrimeEntry, String?)> files, DrimeHiddenList hidden) {
    String key(DrimeEntry entry) {
      final dot = entry.name.lastIndexOf('.');
      return '${entry.parentId}|${(dot <= 0 ? entry.name : entry.name.substring(0, dot)).toLowerCase()}';
    }

    final sorted = files.toList()..sort((a, b) => a.$1.id.compareTo(b.$1.id));
    final hiddenKeys = {
      for (final (entry, _) in sorted)
        if (hidden.hides(entry)) key(entry),
    };
    final shown = sorted
        .where((file) => !hidden.hides(file.$1) && !(DrimeMedia.isVideo(file.$1) && hiddenKeys.contains(key(file.$1))))
        .toList();

    final motions = <String, DrimeEntry>{};
    for (final (entry, _) in shown) {
      if (DrimeApi.extension(entry.name) == 'mov') {
        motions.putIfAbsent(key(entry), () => entry);
      }
    }
    final motionOf = <int, int>{};
    final used = <int>{};
    for (final (entry, _) in shown) {
      final motion = DrimeMedia.isVideo(entry) ? null : motions[key(entry)];
      if (motion != null && _sameMoment(entry, motion) && used.add(motion.id)) {
        motionOf[entry.id] = motion.id;
      }
    }

    final checksums = <String>{};
    return [
      for (final (entry, folder) in shown)
        DrimeItem(
          entry: entry,
          folder: folder,
          isVideo: DrimeMedia.isVideo(entry),
          isMotion: used.contains(entry.id),
          motionId: motionOf[entry.id],
          checksum: _checksum(entry, checksums),
        ),
    ];
  }

  static bool _sameMoment(DrimeEntry a, DrimeEntry b) {
    final x = a.capturedAt ?? a.lastModified;
    final y = b.capturedAt ?? b.lastModified;
    return x == null || y == null || x.difference(y).inSeconds.abs() <= 5;
  }

  /// A second file with the same content, or one Drime has no hash of, gets one of its own.
  static String _checksum(DrimeEntry entry, Set<String> taken) {
    final hash = entry.fileHash;
    if (hash != null && RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
      final checksum = toBase64(hash);
      if (taken.add(checksum)) {
        return checksum;
      }
    }
    return 'drime:${entry.id}';
  }

  static String toBase64(String hex) =>
      base64Encode([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
}

typedef DrimeBackupRequest = ({
  File file,
  String name,
  String? album,
  DateTime taken,
  double? latitude,
  double? longitude,
  int? width,
  int? height,
  String? checksum,
});

/// What of Drime this app shows, and where it puts new photos: "Camera uploads" of all phones, like the iPhone app
/// (`DrimeLayout`, `BackupEngine.send`).
class DrimeLibrary {
  /// "Camera uploads"; only the check against the real Drime works in a folder of its own.
  final String root;

  /// Folders of the iPhone app. Copies in them belong to shared albums and go away with those, so they are no backup.
  static const appFolders = {'Fotos', 'HomeRoll Drime', 'Fotos App'};
  static const maxAge = Duration(minutes: 15);

  final DrimeApi api;
  final String device;
  final File _cache;
  final DateTime Function() _now;

  /// Told when photos came, went or changed
  void Function()? changed;

  final Map<int, (DrimeEntry, String?)> _files = {};
  List<DrimeItem>? _items;
  DrimeHiddenList _hidden = DrimeHiddenList(const []);
  List<Object?> _hiddenCopies = const [];
  DateTime? _listed;
  Future<void>? _listing;
  Timer? _saving;
  final Map<String, Future<({DrimeEntry entry, Set<String> names})>> _folders = {};
  final Map<String, Future<DrimeEntry>> _sending = {};
  ({DateTime at, Set<int> ids})? _trash;

  DrimeLibrary(
    this.api, {
    required this.device,
    required Directory directory,
    this.root = 'Camera uploads',
    DateTime Function()? now,
  }) : _cache = File('${directory.path}/library.json'),
       _now = now ?? DateTime.now;

  List<DrimeItem> get items => _items ??= DrimeItem.build(_files.values, _hidden);

  DrimeEntry? entry(int id) => _files[id]?.$1;

  Future<void> load() async {
    try {
      final json = jsonDecode(await _cache.readAsString()) as Map<String, dynamic>;
      if (json['version'] != 1) {
        return;
      }
      for (final file in json['files'] as List) {
        final entry = DrimeEntry.fromJson((file as List).first as Map<String, dynamic>);
        _files[entry.id] = (entry, file.last as String?);
      }
      _hiddenCopies = json['hidden'] as List;
      _hidden = _readHidden(_hiddenCopies);
      _listed = DateTime.fromMillisecondsSinceEpoch(json['listed'] as int);
      _items = null;
    } on FileSystemException {
      return;
    } catch (_) {
      _files.clear();
      _listed = null;
    }
  }

  static DrimeHiddenList _readHidden(List<Object?> copies) => DrimeHiddenList([
    for (final copy in copies.cast<List>())
      (json: copy.first as Map<String, dynamic>, written: (copy.last as num).toDouble()),
  ]);

  Future<void> _save() async {
    final listed = _listed;
    if (listed == null) {
      return;
    }
    final partial = File('${_cache.path}.new');
    await partial.writeAsString(
      jsonEncode({
        'version': 1,
        'listed': listed.millisecondsSinceEpoch,
        'files': [
          for (final (entry, folder) in _files.values) [entry.toJson(), folder],
        ],
        'hidden': _hiddenCopies,
      }),
      flush: true,
    );
    await partial.rename(_cache.path);
  }

  /// During a backup a file is added every moment, and a big library is several megabytes: written at most every ten
  /// seconds. What a killed app did not write, the next listing finds again.
  void _saveSoon() => _saving ??= Timer(const Duration(seconds: 10), () {
    _saving = null;
    unawaited(_save().catchError((_) {}, test: (error) => error is FileSystemException));
  });

  Future<void> close() async {
    if (_saving case final timer?) {
      timer.cancel();
      _saving = null;
      await _save();
    }
  }

  Future<void> clear() async {
    _saving?.cancel();
    _saving = null;
    _files.clear();
    _folders.clear();
    _items = null;
    _listed = null;
    _trash = null;
    _hiddenCopies = const [];
    _hidden = DrimeHiddenList(const []);
    if (_cache.existsSync()) {
      await _cache.delete();
    }
  }

  /// The folders of other phones and tablets in "Camera uploads"
  Future<List<String>> otherDevices() async {
    final top = await api.findFolder(root, null);
    if (top == null) {
      return const [];
    }
    final own = folderName(device).toLowerCase();
    return [
      for (final entry in await api.children(top))
        if (entry.isFolder && entry.name.toLowerCase() != own) entry.name,
    ];
  }

  bool get isFresh {
    final listed = _listed;
    return listed != null && _now().difference(listed) < maxAge;
  }

  Future<void> refresh({bool force = false}) {
    if (!force && isFresh) {
      return Future.value();
    }
    return _listing ??= _list().whenComplete(() => _listing = null);
  }

  /// Every photo and video below "Camera uploads", folder by folder. Nothing changes here until all of it is known.
  Future<void> _list() async {
    final found = <int, (DrimeEntry, String?)>{};
    final copies = <Object?>[];
    final before = _files.keys.toSet();
    final top = await api.findFolder(root, null);
    final queue = [if (top != null) (top, '')];
    while (queue.isNotEmpty) {
      final batch = queue.take(4).toList();
      queue.removeRange(0, batch.length);
      final lists = await Future.wait(batch.map((folder) => api.children(folder.$1)));
      for (final (index, list) in lists.indexed) {
        final path = batch[index].$2;
        for (final entry in list) {
          if (entry.isFolder) {
            queue.add((entry, path.isEmpty ? entry.name : '$path/${entry.name}'));
          } else if (DrimeHiddenList.isList(entry.name)) {
            if (path.isEmpty) {
              copies.addAll([?await _hiddenCopy(entry)]);
            }
          } else if (DrimeMedia.isMedia(entry)) {
            found[entry.id] = (entry, path);
          }
        }
      }
    }
    final elsewhere = _files.values.where((file) => file.$2 == null && !found.containsKey(file.$1.id)).toList();
    final trashed = elsewhere.isEmpty ? const <int>{} : await api.trashed();
    for (final file in elsewhere) {
      if (!trashed.contains(file.$1.id)) {
        found[file.$1.id] = file;
      }
    }
    // sent while the folders were being read
    for (final file in _files.values) {
      if (!before.contains(file.$1.id)) {
        found.putIfAbsent(file.$1.id, () => file);
      }
    }
    _files
      ..clear()
      ..addAll(found);
    _hiddenCopies = copies;
    _hidden = _readHidden(copies);
    _items = null;
    _listed = _now();
    await _save();
  }

  /// Not readable: the whole listing fails, so that no hidden photo is shown by mistake. null: its content is gone.
  Future<List<Object?>?> _hiddenCopy(DrimeEntry entry) async {
    final Object? json;
    try {
      json = jsonDecode(await utf8.decodeStream(await api.download(entry.hash)));
    } on DrimeException catch (error) {
      if (error.status == 404) {
        return null;
      }
      rethrow;
    } on FormatException {
      throw const DrimeException(0, 'The list of hidden photos in Drime could not be read.');
    }
    if (json is! Map<String, dynamic>) {
      throw const DrimeException(0, 'The list of hidden photos in Drime could not be read.');
    }
    return [json, (entry.lastModified?.millisecondsSinceEpoch ?? 0) / 1000];
  }

  void _add(DrimeEntry entry, String? folder) {
    _files[entry.id] = (entry, folder);
    _items = null;
    changed?.call();
  }

  // Backup

  /// An album title as a Drime folder name
  static String folderName(String title) {
    final name = title.replaceAll(RegExp(r'[/\\]'), '-').trim().replaceFirst(RegExp(r'^\.+'), '');
    return name.substring(0, min(120, name.length));
  }

  Future<({DrimeEntry entry, Set<String> names})> _folder(List<String> parts) {
    final path = parts.join('/');
    final known = _folders[path];
    if (known != null) {
      return known;
    }
    final folder = () async {
      final parent = parts.length == 1 ? null : (await _folder(parts.sublist(0, parts.length - 1))).entry;
      final entry = await api.folder(parts.last, parent);
      final names = (await api.children(entry)).map((child) => child.name.toLowerCase()).toSet();
      return (entry: entry, names: names);
    }();
    _folders[path] = folder;
    unawaited(folder.then((_) {}, onError: (_) => _folders.remove(path)));
    return folder;
  }

  /// A name not yet taken in the folder: Drime would store a new version of the other file.
  static String available(String name, Set<String> taken) {
    final dot = name.lastIndexOf('.');
    final stem = dot <= 0 ? name : name.substring(0, dot);
    final extension = dot <= 0 ? '' : name.substring(dot);
    var free = name;
    for (var n = 1; !taken.add(free.toLowerCase()); n++) {
      free = '$stem ($n)$extension';
    }
    return free;
  }

  /// Sends a file to Drime unless its content is already there, and returns the file in Drime that holds it.
  Future<DrimeEntry> backUp(DrimeBackupRequest request, {void Function(int sent, int total)? progress}) async {
    final size = await request.file.length();
    final hash = (await sha256.bind(request.file.openRead()).first).toString();
    final expected = request.checksum;
    if (expected != null && expected != DrimeItem.toBase64(hash)) {
      throw const DrimeException(409, 'The file changed after it was checked. It is tried again with the next backup.');
    }
    final running = _sending[hash];
    if (running != null) {
      return running;
    }
    final sending = _send(request, hash, size, progress);
    _sending[hash] = sending;
    try {
      return await sending;
    } finally {
      unawaited(_sending.remove(hash));
    }
  }

  Future<DrimeEntry> _send(
    DrimeBackupRequest request,
    String hash,
    int size,
    void Function(int sent, int total)? progress,
  ) async {
    await refresh();
    final known = await _existing(hash) ?? await _unhashed(request.name, hash, size);
    if (known != null) {
      progress?.call(size, size);
      return known;
    }
    final album = folderName(request.album ?? '');
    final parts = [root, folderName(device), if (album.isNotEmpty) album];
    final folder = await _folder(parts);
    final name = available(request.name, folder.names);
    final DrimeEntry entry;
    try {
      entry = await api.upload((
        file: request.file,
        name: name,
        size: size,
        mime: DrimeMedia.mime(name),
        parentId: folder.entry.id,
        sha256: hash,
        lastModified: request.taken,
      ), progress: (sent) => progress?.call(sent, size));
    } catch (_) {
      folder.names.remove(name.toLowerCase());
      rethrow;
    }
    final stored = DrimeEntry(
      id: entry.id,
      name: entry.name.isEmpty ? name : entry.name,
      type: entry.type,
      hash: entry.hash,
      parentId: folder.entry.id,
      size: size,
      fileHash: hash,
      mime: entry.mime ?? DrimeMedia.mime(name),
      capturedAt: request.taken.toUtc(),
      lastModified: request.taken.toUtc(),
      createdAt: entry.createdAt,
      thumbnail: entry.thumbnail,
    );
    _add(stored, parts.skip(1).join('/'));
    _saveSoon();
    try {
      // Drime reads no EXIF from files that arrive this way: date and place for its own timeline and map
      await api.setMetadata(
        entry.id,
        lastModified: request.taken,
        exif: {
          'DateTimeOriginal': request.taken.toUtc().toIso8601String(),
          if (request.latitude != null && request.longitude != null) ...{
            'latitude': request.latitude,
            'longitude': request.longitude,
          },
          if ((request.width ?? 0) > 0 && (request.height ?? 0) > 0) ...{
            'ImageWidth': request.width,
            'ImageHeight': request.height,
          },
        },
      );
    } on DrimeException {
      return stored;
    }
    return stored;
  }

  /// The same content anywhere in the Drive, except in the trash and in shared albums
  Future<DrimeEntry?> _existing(String hash) async {
    final entry = await api.existing(hash);
    if (entry == null) {
      return null;
    }
    if (_files[entry.id] case (final known, _)) {
      return known;
    }
    if (await _isTrashed(entry.id) || await _isAppFile(entry)) {
      return null;
    }
    final stored = DrimeEntry.fromJson({...entry.toJson(), 'file_hash': hash});
    _add(stored, null);
    _saveSoon();
    return stored;
  }

  /// Uploaded by something that sent no hash: Drime compares its own file, instead of getting it a second time.
  Future<DrimeEntry?> _unhashed(String name, String hash, int size) async {
    final candidates = _files.values
        .where((file) => file.$1.fileHash == null && file.$1.size == size)
        .where((file) => file.$1.name.toLowerCase() == name.toLowerCase())
        .toList();
    for (final (entry, folder) in candidates) {
      if (await api.verify(entry.id, hash)) {
        final stored = DrimeEntry.fromJson({...entry.toJson(), 'file_hash': hash});
        _add(stored, folder);
        _saveSoon();
        return stored;
      }
    }
    return null;
  }

  Future<bool> _isTrashed(int id) async {
    var trash = _trash;
    if (trash == null || _now().difference(trash.at) > const Duration(minutes: 2)) {
      _trash = trash = (at: _now(), ids: await api.trashed());
    }
    return trash.ids.contains(id);
  }

  Future<bool> _isAppFile(DrimeEntry entry) async {
    var current = entry;
    for (var depth = 0; depth < 20; depth++) {
      final parent = current.parentId ?? (depth == 0 ? (await api.entry(current.id)).parentId : null);
      if (parent == null) {
        return depth > 0 && appFolders.contains(current.name);
      }
      current = await api.entry(parent);
    }
    return true;
  }

  /// The address of a small picture can run out: asks Drime for the file's present one.
  Future<DrimeEntry> renewed(int id) async {
    final fresh = await api.entry(id);
    final known = _files[id];
    if (known == null) {
      return fresh;
    }
    final entry = DrimeEntry.fromJson({...known.$1.toJson(), 'thumbnail_url': fresh.thumbnail});
    _files[id] = (entry, known.$2);
    return entry;
  }
}
