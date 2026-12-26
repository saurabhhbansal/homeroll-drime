import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:immich_mobile/drime/drime_api.dart';
import 'package:immich_mobile/drime/drime_records.dart';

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

class DrimeItem {
  final DrimeEntry entry;

  /// Path below "Camera uploads"; null for a file elsewhere in the Drive that is known to hold a photo of this phone
  final String? folder;
  final bool isVideo;

  /// The motion of a Live Photo is part of its picture
  final bool isMotion;
  final int? motionId;

  final bool isHidden;
  final bool isTrashed;

  /// Base64 of the SHA-256, the form in which the app compares it with the files on this phone. Unique in the library.
  final String checksum;

  const DrimeItem({
    required this.entry,
    required this.folder,
    required this.isVideo,
    required this.isMotion,
    required this.motionId,
    required this.isHidden,
    required this.isTrashed,
    required this.checksum,
  });

  DateTime get taken =>
      entry.capturedAt ?? entry.lastModified ?? entry.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  /// [files] and [trash]: what is in the library and what of it is in Drime's trash, each with its folder
  static List<DrimeItem> build(
    Iterable<(DrimeEntry, String?)> files,
    Iterable<(DrimeEntry, String?)> trash,
    DrimeHidden hidden,
  ) {
    final all = [
      for (final (entry, folder) in files) (entry, folder, false),
      for (final (entry, folder) in trash) (entry, folder, true),
    ]..sort((a, b) => a.$1.id.compareTo(b.$1.id));
    String key((DrimeEntry, String?, bool) file) {
      final (entry, _, trashed) = file;
      final dot = entry.name.lastIndexOf('.');
      return '$trashed|${entry.parentId}|${(dot <= 0 ? entry.name : entry.name.substring(0, dot)).toLowerCase()}';
    }

    final hiddenKeys = {
      for (final file in all)
        if (hidden.hides(file.$1)) key(file),
    };
    final motions = <String, DrimeEntry>{};
    for (final file in all) {
      if (DrimeApi.extension(file.$1.name) == 'mov') {
        motions.putIfAbsent(key(file), () => file.$1);
      }
    }
    final motionOf = <int, int>{};
    final used = <int>{};
    for (final file in all) {
      final entry = file.$1;
      final motion = DrimeMedia.isVideo(entry) ? null : motions[key(file)];
      if (motion != null && _sameMoment(entry, motion) && used.add(motion.id)) {
        motionOf[entry.id] = motion.id;
      }
    }

    final checksums = <String>{};
    return [
      for (final file in all)
        if (file.$1 case final entry)
          DrimeItem(
            entry: entry,
            folder: file.$2,
            isVideo: DrimeMedia.isVideo(entry),
            isMotion: used.contains(entry.id),
            motionId: motionOf[entry.id],
            isHidden: hidden.hides(entry) || DrimeMedia.isVideo(entry) && hiddenKeys.contains(key(file)),
            isTrashed: file.$3,
            // a file in the trash is no backup: the same photo on this phone is shown, and backed up again
            checksum: file.$3 ? _own(entry) : _checksum(entry, checksums),
          ),
    ];
  }

  static String _own(DrimeEntry entry) => 'drime:${entry.id}';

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
    return _own(entry);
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
  final File _kept;
  final DateTime Function() _now;

  /// Told when photos came, went or changed
  void Function()? changed;

  /// Called when what the app keeps in Drime can't be sent there now; it is tried again with the next listing.
  void Function(Object error)? unsent;

  /// This phone only looks: nothing the app keeps is written to Drime.
  bool isReadOnly = false;

  final Map<int, (DrimeEntry, String?)> _files = {};
  final Map<int, (DrimeEntry, String?)> _trash = {};

  /// Moved to the trash (true) or out of it (false) while a listing was on its way, which may not know that yet
  final Map<int, (DrimeEntry, String?, bool?)> _moved = {};
  List<DrimeItem>? _items;
  Map<int, DrimeItem>? _byId;
  DrimeHidden hidden = DrimeHidden();
  DrimeNotes notes = DrimeNotes();
  DateTime? _listed;
  Future<void>? _listing;
  Completer<void>? _readable;
  Timer? _saving;
  Timer? _sharing;
  Future<void> _keeping = Future.value();
  final Map<String, Future<({DrimeEntry entry, Set<String> names})>> _folders = {};
  final Map<String, Future<DrimeEntry>> _sending = {};
  ({DateTime at, Set<int> ids})? _trashed;

  DrimeLibrary(
    this.api, {
    required this.device,
    required Directory directory,
    this.root = 'Camera uploads',
    DateTime Function()? now,
  }) : _cache = File('${directory.path}/library.json'),
       _kept = File('${directory.path}/kept.json'),
       _now = now ?? DateTime.now;

  List<DrimeItem> get items => _items ??= DrimeItem.build(_files.values, _trash.values, hidden);

  DrimeItem? item(int id) => (_byId ??= {for (final item in items) item.entry.id: item})[id];

  DrimeEntry? entry(int id) => (_files[id] ?? _trash[id])?.$1;

  void _stale() {
    _items = null;
    _byId = null;
  }

  Future<void> load() async {
    try {
      final json = jsonDecode(await _kept.readAsString()) as Map<String, dynamic>;
      hidden = DrimeHidden.read([(id: 0, json: json['hidden'] as Map<String, dynamic>, written: 0)]);
      notes = DrimeNotes(json['notes'] as Map<String, dynamic>);
    } on FileSystemException {
      // nothing kept yet
    }
    try {
      final json = jsonDecode(await _cache.readAsString()) as Map<String, dynamic>;
      if (json['version'] != 2) {
        return;
      }
      for (final (map, name) in [(_files, 'files'), (_trash, 'trash')]) {
        for (final file in json[name] as List) {
          final entry = DrimeEntry.fromJson((file as List).first as Map<String, dynamic>);
          map[entry.id] = (entry, file.last as String?);
        }
      }
      _listed = DateTime.fromMillisecondsSinceEpoch(json['listed'] as int);
      _stale();
    } on FileSystemException {
      return;
    } catch (_) {
      _files.clear();
      _trash.clear();
      _listed = null;
    }
  }

  static Future<void> _write(File file, Object json) async {
    final partial = File('${file.path}.new');
    await partial.writeAsString(jsonEncode(json), flush: true);
    await partial.rename(file.path);
  }

  Future<void> _save() async {
    final listed = _listed;
    if (listed == null) {
      return;
    }
    List<Object?> list(Map<int, (DrimeEntry, String?)> files) => [
      for (final (entry, folder) in files.values) [entry.toJson(), folder],
    ];
    await _write(_cache, {
      'version': 2,
      'listed': listed.millisecondsSinceEpoch,
      'files': list(_files),
      'trash': list(_trash),
    });
  }

  /// During a backup a file is added every moment, and a big library is several megabytes: written at most every ten
  /// seconds. What a killed app did not write, the next listing finds again.
  void _saveSoon() => _saving ??= Timer(const Duration(seconds: 10), () {
    _saving = null;
    unawaited(_save().catchError((_) {}, test: (error) => error is FileSystemException));
  });

  Future<void> close() async {
    _sharing?.cancel();
    if (_saving case final timer?) {
      timer.cancel();
      _saving = null;
      await _save();
    }
    await _keeping;
  }

  Future<void> clear() async {
    _saving?.cancel();
    _sharing?.cancel();
    _saving = _sharing = null;
    await _keeping;
    _files.clear();
    _trash.clear();
    _moved.clear();
    _folders.clear();
    _stale();
    _listed = null;
    _trashed = null;
    hidden = DrimeHidden();
    notes = DrimeNotes();
    for (final file in [_cache, _kept]) {
      if (file.existsSync()) {
        await file.delete();
      }
    }
  }

  // What the app keeps in Drime

  DrimeKeptFile get _hiddenFile => DrimeKeptFile(api, DrimeHidden.file, DrimeHidden.isFile);
  DrimeKeptFile get _notesFile => DrimeKeptFile(api, DrimeNotes.file, DrimeNotes.isFile);

  /// On this phone at once, one after the other
  Future<void> _keep() => _keeping = _keeping
      .catchError((_) {}, test: (error) => error is FileSystemException)
      .then((_) => _write(_kept, {'hidden': hidden.toJson(), 'notes': notes.toJson()}));

  /// [change]s what the person says about photos: on this phone now, in Drime a moment later.
  Future<void> edit(void Function(DateTime now) change) async {
    change(_now());
    _stale();
    await _keep();
    changed?.call();
    _sharing?.cancel();
    _sharing = Timer(const Duration(seconds: 2), () => unawaited(share()));
  }

  /// Reads what other phones wrote and writes what they don't know yet.
  Future<void> share() async {
    if (isReadOnly || hidden.isEmpty && notes.isEmpty) {
      return;
    }
    try {
      final top = await api.folder(root, null);
      if (await _exchange(top, await api.children(top))) {
        changed?.call();
      }
    } on DrimeException catch (error) {
      unsent?.call(error);
    }
  }

  /// true: another phone had news
  Future<bool> _exchange(DrimeEntry top, List<DrimeEntry> children) async {
    final lists = await _hiddenFile.read(children);
    if (lists.broken) {
      // so that no hidden photo is shown by mistake
      throw const DrimeException(0, 'The list of hidden photos in Drime could not be read.');
    }
    final notesRead = await _notesFile.read(children);
    final theirs = DrimeHidden.read(lists.copies);
    var news = hidden.merge(theirs);
    for (final copy in notesRead.copies) {
      news = notes.merge(copy.json) || news;
    }
    if (news) {
      _stale();
      await _keep();
    }
    if (isReadOnly) {
      return news;
    }
    if (!hidden.isEmpty && (lists.copies.length != 1 || theirs.merge(hidden))) {
      await _hiddenFile.write(hidden.toJson(), top, lists.copies);
    }
    final copies = notesRead.copies;
    if (!notes.isEmpty && (copies.length != 1 || DrimeNotes(copies.single.json).merge(notes.toJson()))) {
      await _notesFile.write(notes.toJson(), top, copies);
    }
    return news;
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

  /// For showing the library. The very first listing of a big one takes minutes: what is known so far is enough then,
  /// and [changed] tells of the rest as it comes. Not before the hidden photos are known.
  Future<void> ready() {
    if (_listed != null || _listing == null && isFresh) {
      return refresh();
    }
    final readable = _readable ??= Completer<void>();
    unawaited(
      refresh().then(
        (_) => readable.isCompleted ? null : readable.complete(),
        onError: (Object error, StackTrace stack) {
          _readable = null;
          if (!readable.isCompleted) {
            readable.completeError(error, stack);
          }
        },
      ),
    );
    return readable.future;
  }

  /// Every photo and video below "Camera uploads", folder by folder. Except for the very first time, nothing changes here
  /// until all of it is known.
  Future<void> _list() async {
    final isFirst = _listed == null;
    final found = <int, (DrimeEntry, String?)>{};
    final before = _files.keys.toSet();
    _moved.clear();
    final inTrash = api.trashed();
    unawaited(inTrash.then((_) {}, onError: (_) {}));
    final top = await api.findFolder(root, null);
    final seen = <int>{?top?.id};
    final queue = <(DrimeEntry, String)>[];
    void sort(List<DrimeEntry> children, String path) {
      for (final entry in children) {
        if (entry.isFolder) {
          if (seen.add(entry.id)) {
            queue.add((entry, path.isEmpty ? entry.name : '$path/${entry.name}'));
          }
        } else if (DrimeMedia.isMedia(entry)) {
          found[entry.id] = (entry, path);
        }
      }
    }

    if (top != null) {
      final children = await api.children(top);
      if (await _exchange(top, children)) {
        changed?.call();
      }
      sort(children, '');
      for (final folder in await _otherPlaces(children)) {
        if (seen.add(folder.$1.id)) {
          queue.add(folder);
        }
      }
    }
    void show() {
      if (isFirst) {
        _files.addAll(found);
        _stale();
        final readable = _readable;
        if (readable != null && !readable.isCompleted) {
          readable.complete();
        }
        changed?.call();
      }
    }

    show();
    while (queue.isNotEmpty) {
      final batch = queue.take(8).toList();
      queue.removeRange(0, batch.length);
      final lists = await Future.wait(batch.map((folder) => api.children(folder.$1)));
      for (final (index, list) in lists.indexed) {
        sort(list, batch[index].$2);
      }
      show();
    }
    final trashed = await inTrash;
    // known to hold a photo of this phone, or sent while the folders were being read
    for (final file in _files.values) {
      final id = file.$1.id;
      if ((file.$2 == null || !before.contains(id)) && !trashed.containsKey(id)) {
        found.putIfAbsent(id, () => file);
      }
    }
    final folders = {
      for (final (entry, folder) in _files.values) entry.id: folder,
      for (final (entry, folder) in _trash.values) entry.id: folder,
    };
    final trash = <int, (DrimeEntry, String?)>{
      for (final entry in trashed.values)
        if (!entry.isFolder && DrimeMedia.isMedia(entry))
          entry.id: (
            entry.deletedAt == null
                ? entry.copyWith({'deleted_at': (_trash[entry.id]?.$1.deletedAt ?? _now().toUtc()).toIso8601String()})
                : entry,
            folders[entry.id],
          ),
    };
    _moved.forEach((id, file) {
      found.remove(id);
      trash.remove(id);
      if (file.$3 case final toTrash?) {
        (toTrash ? trash : found)[id] = (file.$1, file.$2);
      }
    });
    _files
      ..clear()
      ..addAll(found);
    _trash
      ..clear()
      ..addAll(trash);
    _stale();
    _listed = _now();
    await _save();
    if (isFirst) {
      changed?.call();
    }
  }

  /// Folders outside "Camera uploads" that some device of the account chose for its backups (`BackupPlace.swift`)
  static const _placesFile = 'drime-photos-folders.json';

  Future<List<(DrimeEntry, String)>> _otherPlaces(List<DrimeEntry> children) async {
    final file = DrimeKeptFile(api, _placesFile, (name) => name == _placesFile || name == '.$_placesFile');
    final places = <int, String>{};
    for (final copy in (await file.read(children)).copies.reversed) {
      for (final place in (copy.json['folders'] as List? ?? const []).whereType<Map>()) {
        // other workspaces belong to several people
        if (place['id'] case final num id when (place['workspace'] ?? 0) == 0) {
          places[id.toInt()] = '${place['path'] ?? ''}';
        }
      }
    }
    final found = <(DrimeEntry, String)>[];
    for (final MapEntry(key: id, value: path) in places.entries) {
      try {
        final folder = await api.entry(id);
        if (folder.isFolder) {
          found.add((folder, path.startsWith('$root/') ? path.substring(root.length + 1) : path));
        }
      } on DrimeException catch (error) {
        // deleted there
        if (error.status != 404 && error.status != 403) {
          rethrow;
        }
      }
    }
    return found;
  }

  // Trash

  /// A Live Photo goes and comes as a whole.
  List<(DrimeEntry, String?)> _whole(Iterable<int> ids, Map<int, (DrimeEntry, String?)> from) => [
    for (final id in {
      for (final id in ids) ...[id, ?item(id)?.motionId],
    })
      ?from[id],
  ];

  /// To Drime's trash. Nothing else is ever done to a photo that is not there yet.
  Future<void> trash(Iterable<int> ids) async {
    final files = _whole(ids, _files);
    await api.trash(files.map((file) => file.$1.id));
    final time = _now().toUtc().toIso8601String();
    for (final (entry, folder) in files) {
      final gone = entry.copyWith({'deleted_at': time});
      _files.remove(entry.id);
      _trash[entry.id] = (gone, folder);
      _moved[entry.id] = (gone, folder, true);
      unawaited(_folders.remove([root, ?folder].join('/')));
    }
    _trashed = null;
    _stale();
    changed?.call();
    _saveSoon();
  }

  Future<void> restore(Iterable<int> ids) async {
    final files = _whole(ids, _trash);
    await api.restore(files.map((file) => file.$1.id));
    for (final (entry, folder) in files) {
      final back = entry.copyWith(const {'deleted_at': null});
      _trash.remove(entry.id);
      // one whose folder is not known comes with the next listing, if it belongs to the library
      if (folder != null) {
        _files[entry.id] = (back, folder);
        _moved[entry.id] = (back, folder, false);
      } else {
        _moved[entry.id] = (back, null, null);
        _listed = _listed == null ? null : DateTime.fromMillisecondsSinceEpoch(0);
      }
    }
    _trashed = null;
    _stale();
    changed?.call();
    _saveSoon();
  }

  /// For good, and only what lies in the trash.
  Future<void> erase(Iterable<int> ids) async {
    final files = _whole(ids, _trash);
    if (files.isEmpty) {
      return;
    }
    await api.erase([for (final (entry, _) in files) entry]);
    for (final (entry, folder) in files) {
      _trash.remove(entry.id);
      _moved[entry.id] = (entry, folder, null);
    }
    _stale();
    changed?.call();
    _saveSoon();
  }

  void _add(DrimeEntry entry, String? folder) {
    _files[entry.id] = (entry, folder);
    _stale();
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
    final stored = entry.copyWith({'file_hash': hash});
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
        final stored = entry.copyWith({'file_hash': hash});
        _add(stored, folder);
        _saveSoon();
        return stored;
      }
    }
    return null;
  }

  Future<bool> _isTrashed(int id) async {
    var trash = _trashed;
    if (trash == null || _now().difference(trash.at) > const Duration(minutes: 2)) {
      _trashed = trash = (at: _now(), ids: (await api.trashed()).keys.toSet());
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

  // Proof

  /// Which of these files on this phone Drime holds, byte for byte: Drime reads its own copy for this and compares. Only
  /// then may one be removed from the phone.
  Future<bool> proves(int id, File file) async {
    final entry = _files[id]?.$1;
    if (entry == null || await _isTrashed(id) || !file.existsSync()) {
      return false;
    }
    final size = await file.length();
    if (size != entry.size) {
      return false;
    }
    final hash = (await sha256.bind(file.openRead()).first).toString();
    try {
      return await api.verify(id, hash);
    } on DrimeException catch (error) {
      if (!const {408, 502, 504, 524}.contains(error.status)) {
        rethrow;
      }
    }
    // Drime can't read a very large file in time: read it from there instead
    final stored = await sha256.bind(await api.download(entry.hash)).first;
    return stored.toString() == hash;
  }

  /// The address of a small picture can run out: asks Drime for the file's present one.
  Future<DrimeEntry> renewed(int id) async {
    final fresh = await api.entry(id);
    for (final map in [_files, _trash]) {
      if (map[id] case (final known, final folder)) {
        final entry = known.copyWith({'thumbnail_url': fresh.thumbnail});
        map[id] = (entry, folder);
        _stale();
        return entry;
      }
    }
    return fresh;
  }
}
