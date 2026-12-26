import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:immich_mobile/drime/drime_api.dart';
import 'package:immich_mobile/drime/drime_oauth.dart';

double drimeSeconds(DateTime time) => time.microsecondsSinceEpoch / 1e6;

/// Time of a new change: now, but always after the one it replaces (the clock of another phone may be ahead).
double _after(double? last, DateTime now) => max(drimeSeconds(now), (last ?? 0) + 0.001);

typedef DrimeFlag = ({bool hidden, double at});

/// Which photos are hidden, in the form the iPhone app keeps in "Camera uploads" (`HiddenManifest`, `HiddenState`): the
/// Drime files of every photo that was hidden or shown again, by entry and SHA-256, with the time of the change. For each
/// file the later change counts; at the same time, or in doubt, the photo stays hidden.
class DrimeHidden {
  static const file = 'drime-photos-hidden.json';

  final Map<int, DrimeFlag> _entries = {};
  final Map<String, DrimeFlag> _hashes = {};
  final Map<int, String> _hashOf = {};

  DrimeHidden();

  DrimeHidden.read(List<DrimeCopy> copies) {
    var newest = 0.0;
    for (final copy in copies) {
      final marks = copy.json['marks'];
      if (marks is! List) {
        continue;
      }
      newest = max(newest, copy.written);
      for (final mark in marks.whereType<Map>()) {
        final flag = (hidden: mark['h'] != false, at: (mark['t'] as num?)?.toDouble() ?? 0);
        _add((mark['e'] as num).toInt(), mark['s'] as String?, flag);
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
      _add(id.toInt(), null, flag);
    }
    for (final hash in (old.first.json['hashes'] as List? ?? const []).whereType<String>()) {
      _later(_hashes, hash.toLowerCase(), flag);
    }
  }

  static bool isFile(String name) => name == file || name == '.$file';

  static bool _later<K>(Map<K, DrimeFlag> map, K key, DrimeFlag flag) {
    final known = map[key];
    if (known != null && (flag.at < known.at || flag.at == known.at && (known.hidden || !flag.hidden))) {
      return false;
    }
    map[key] = flag;
    return true;
  }

  bool _add(int entry, String? hash, DrimeFlag flag) {
    var changed = _later(_entries, entry, flag);
    if (hash != null && hash.isNotEmpty) {
      _hashOf[entry] = hash.toLowerCase();
      changed = _later(_hashes, hash.toLowerCase(), flag) || changed;
    }
    return changed;
  }

  bool get isEmpty => _entries.isEmpty && _hashes.isEmpty;

  bool hides(DrimeEntry entry) => (_entries[entry.id] ?? _hashes[entry.fileHash])?.hidden ?? false;

  /// Takes over what [other] knows better. true: something changed here.
  bool merge(DrimeHidden other) {
    var changed = false;
    other._entries.forEach((entry, flag) => changed = _later(_entries, entry, flag) || changed);
    other._hashes.forEach((hash, flag) => changed = _later(_hashes, hash, flag) || changed);
    other._hashOf.forEach((entry, hash) => _hashOf.putIfAbsent(entry, () => hash));
    return changed;
  }

  void set(DrimeEntry entry, bool hidden, DateTime now) {
    final last = max(_entries[entry.id]?.at ?? 0, _hashes[entry.fileHash]?.at ?? 0);
    _add(entry.id, entry.fileHash, (hidden: hidden, at: _after(last, now)));
  }

  Map<String, dynamic> toJson() => {
    'version': 2,
    'entries': [
      for (final id in _entries.keys.toList()..sort())
        if (_entries[id]!.hidden) id,
    ],
    'hashes': [
      for (final hash in _hashes.keys.toList()..sort())
        if (_hashes[hash]!.hidden) hash,
    ],
    'marks': [
      for (final id in _entries.keys.toList()..sort())
        {'e': id, 's': ?_hashOf[id], 'h': _entries[id]!.hidden, 't': _entries[id]!.at},
    ],
  };
}

/// What the person says about photos in this app: favourites, captions, dates, places, albums, stacks. A tree whose leaves
/// are `[value, time of the change]`. Two phones combine theirs leaf by leaf: the later change counts. Unknown leaves
/// of a newer version of the app are kept.
///
/// ```json
/// {"version": 1, "photos": {"<entry>": {"hash": "…", "favorite": [true, 1.5]}},
///  "albums": {"<id>": {"name": ["…", 1.5], "photos": {"<entry>": [true, 1.5]}}}}
/// ```
class DrimeNotes {
  static const file = 'fotos-android.json';

  final Map<String, dynamic> _tree;
  Map<String, String>? _byHash;

  DrimeNotes([Map<String, dynamic>? json]) : _tree = json ?? {} {
    _tree['version'] = 1;
  }

  static bool isFile(String name) => name == file;

  static bool _isLeaf(Object? value) => value is List && value.length == 2 && value.last is num;

  bool merge(Map<String, dynamic> other) {
    final changed = _merge(_tree, other);
    _byHash = changed ? null : _byHash;
    return changed;
  }

  static bool _merge(Map<String, dynamic> into, Map<String, dynamic> from) {
    var changed = false;
    from.forEach((key, theirs) {
      final mine = into[key];
      if (theirs is Map<String, dynamic>) {
        if (mine == null) {
          into[key] = jsonDecode(jsonEncode(theirs));
          changed = true;
        } else if (mine is Map<String, dynamic>) {
          changed = _merge(mine, theirs) || changed;
        }
      } else if (_isLeaf(theirs)) {
        if (mine == null || _isLeaf(mine) && _isLater(theirs as List, mine as List)) {
          into[key] = theirs;
          changed = true;
        }
      } else if (mine == null) {
        into[key] = theirs;
        changed = true;
      }
    });
    return changed;
  }

  /// At the same time every phone has to come to the same result, whichever that is.
  static bool _isLater(List theirs, List mine) {
    final difference = (theirs.last as num).compareTo(mine.last as num);
    return difference > 0 || difference == 0 && jsonEncode(theirs.first).compareTo(jsonEncode(mine.first)) > 0;
  }

  Map<String, dynamic> _node(List<String> path) {
    var node = _tree;
    for (final part in path) {
      node = (node[part] ??= <String, dynamic>{}) as Map<String, dynamic>;
    }
    return node;
  }

  void _set(List<String> path, String key, Object? value, DateTime now) {
    final node = _node(path);
    final last = node[key];
    node[key] = [value, _after(_isLeaf(last) ? ((last as List).last as num).toDouble() : null, now)];
  }

  static Object? _value(Map? node, String key) {
    final leaf = node?[key];
    return _isLeaf(leaf) ? (leaf as List).first : null;
  }

  Map<String, dynamic> get _photos => _node(const ['photos']);

  // Photos

  /// The notes of a file. A file that was sent again has another entry, but the same content.
  Map? _photo(DrimeEntry entry) {
    final own = _photos['${entry.id}'];
    if (own is Map || entry.fileHash == null) {
      return own as Map?;
    }
    final byHash = _byHash ??= {
      for (final MapEntry(:key, :value) in _photos.entries)
        if (value is Map && value['hash'] is String) value['hash'] as String: key,
    };
    return _photos[byHash[entry.fileHash]] as Map?;
  }

  Object? photo(DrimeEntry entry, String field) => _value(_photo(entry), field);

  void setPhoto(DrimeEntry entry, String field, Object? value, DateTime now) {
    final path = ['photos', '${entry.id}'];
    if (_photos['${entry.id}'] == null) {
      // what was said about the same content under another entry goes on
      final before = _photo(entry);
      if (before != null) {
        _photos['${entry.id}'] = jsonDecode(jsonEncode(before));
      }
    }
    _node(path)['hash'] ??= entry.fileHash;
    _byHash = null;
    _set(path, field, value, now);
  }

  // Albums and stacks: named sets of photos

  static const albums = 'albums';
  static const stacks = 'stacks';

  /// Those that were not deleted
  List<DrimeSet> sets(String kind) => [
    for (final MapEntry(:key, :value) in _node([kind]).entries)
      if (value is Map<String, dynamic> && _value(value, 'deleted') != true) DrimeSet._(key, value),
  ];

  DrimeSet? set(String kind, String id) {
    final node = _node([kind])[id];
    return node is Map<String, dynamic> && _value(node, 'deleted') != true ? DrimeSet._(id, node) : null;
  }

  DrimeSet create(String kind, DateTime now) {
    final random = Random.secure();
    final hex = [for (var i = 0; i < 32; i++) random.nextInt(16).toRadixString(16)];
    hex[12] = '4';
    hex[16] = '89ab'[random.nextInt(4)];
    final digits = hex.join();
    final id = [
      digits.substring(0, 8),
      digits.substring(8, 12),
      digits.substring(12, 16),
      digits.substring(16, 20),
      digits.substring(20),
    ].join('-');
    _set([kind, id], 'created', now.millisecondsSinceEpoch, now);
    return DrimeSet._(id, _node([kind, id]));
  }

  void setField(String kind, String id, String field, Object? value, DateTime now) =>
      _set([kind, id], field, value, now);

  void setMember(String kind, String id, int entry, bool isIn, DateTime now) =>
      _set([kind, id, 'photos'], '$entry', isIn, now);

  bool get isEmpty => !_tree.values.any((value) => value is Map && value.isNotEmpty);

  Map<String, dynamic> toJson() => _tree;
}

class DrimeSet {
  final String id;
  final Map<String, dynamic> _node;

  const DrimeSet._(this.id, this._node);

  Object? operator [](String field) => DrimeNotes._value(_node, field);

  DateTime get created => DateTime.fromMillisecondsSinceEpoch((this['created'] as num? ?? 0).toInt(), isUtc: true);

  /// Time of the latest change to it or to what is in it
  DateTime get changed {
    var latest = 0.0;
    void look(Object? value) {
      if (DrimeNotes._isLeaf(value)) {
        latest = max(latest, ((value! as List).last as num).toDouble());
      } else if (value is Map) {
        value.values.forEach(look);
      }
    }

    look(_node);
    return DateTime.fromMicrosecondsSinceEpoch((latest * 1e6).round(), isUtc: true);
  }

  Set<int> get photos {
    final members = _node['photos'];
    return {
      if (members is Map)
        for (final key in members.keys)
          if (DrimeNotes._value(members, '$key') == true) ?int.tryParse('$key'),
    };
  }
}

/// A readable copy of a file the app keeps in Drime, with the time (seconds since 1970) it was written
typedef DrimeCopy = ({int id, Map<String, dynamic> json, double written});

/// A small file of the app in "Camera uploads". Several phones write it: each write is a read first.
class DrimeKeptFile {
  final DrimeApi api;
  final String name;
  final bool Function(String name) isFile;

  const DrimeKeptFile(this.api, this.name, this.isFile);

  /// Every copy among the [children] of the folder, newest first. `broken`: the newest one can't be read.
  Future<({List<DrimeCopy> copies, bool broken})> read(Iterable<DrimeEntry> children) async {
    final files = children.where((entry) => !entry.isFolder && isFile(entry.name)).toList()
      ..sort((a, b) {
        final order = _written(b).compareTo(_written(a));
        return order == 0 ? b.id.compareTo(a.id) : order;
      });
    final copies = <DrimeCopy>[];
    var broken = false;
    for (final (index, entry) in files.take(20).indexed) {
      final json = await _json(entry);
      if (json == null) {
        broken = broken || index == 0;
      } else {
        copies.add((id: entry.id, json: json, written: _written(entry)));
      }
    }
    return (copies: copies, broken: broken);
  }

  static double _written(DrimeEntry entry) => (entry.lastModified?.millisecondsSinceEpoch ?? 0) / 1000;

  /// null: its content is gone, or is not what it should be
  Future<Map<String, dynamic>?> _json(DrimeEntry entry) async {
    try {
      final json = jsonDecode(await utf8.decodeStream(await api.download(entry.hash)));
      return json is Map<String, dynamic> ? json : null;
    } on DrimeException catch (error) {
      if (error.status == 404) {
        return null;
      }
      rethrow;
    } on FormatException {
      return null;
    }
  }

  /// Sends it as a new file. The copies it was made from go to Drime's trash only once Drime proves that it holds the new
  /// one. A copy that can't be read stays, and so does one that was written meanwhile.
  Future<void> write(Map<String, dynamic> json, DrimeEntry folder, List<DrimeCopy> replaced) async {
    final bytes = utf8.encode(jsonEncode(json));
    final hash = sha256.convert(bytes).toString();
    final file = File('${Directory.systemTemp.path}/fotos-${DrimeOAuth.random(9)}.json');
    try {
      await file.writeAsBytes(bytes, flush: true);
      final entry = await api.upload((
        file: file,
        name: name,
        size: bytes.length,
        mime: 'application/json',
        parentId: folder.id,
        sha256: hash,
        lastModified: DateTime.now(),
      ));
      if (!await api.verify(entry.id, hash)) {
        throw const DrimeException(0, 'Drime did not store the change. It is sent again later.');
      }
      await api.trash([
        for (final copy in replaced)
          if (copy.id != entry.id) copy.id,
      ]);
    } finally {
      if (file.existsSync()) {
        await file.delete();
      }
    }
  }
}
