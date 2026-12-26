import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

class FakeFile {
  final int id;
  final String name;
  final int? parent;
  final bool folder;
  Uint8List data;
  final String mime;
  final int modified;
  final String? captured;
  bool hashed;
  bool trashed = false;
  bool pictured;
  int pictureVersion = 1;
  Map<String, dynamic>? metadata;

  FakeFile(
    this.id,
    this.name,
    this.parent, {
    this.folder = false,
    Uint8List? data,
    this.mime = '',
    this.modified = 0,
    this.captured,
    this.hashed = true,
    this.pictured = false,
  }) : data = data ?? Uint8List(0);

  String get key => 'f$id';
  String get sha => sha256.convert(data).toString();
  String get type => folder
      ? 'folder'
      : mime.startsWith('image/')
      ? 'image'
      : mime.startsWith('video/')
      ? 'video'
      : 'text';

  Map<String, Object?> get json => {
    'id': id,
    'name': name,
    'type': type,
    'hash': key,
    'file_size': '${data.length}',
    if (parent != null) 'parent_id': parent,
    if (!folder) ...{
      'file_hash': hashed ? sha : null,
      'mime': mime,
      'client_last_modified': modified,
      'captured_at': captured,
      if (pictured) 'thumbnail_url': '/thumbs/$id/$pictureVersion',
    },
  };
}

/// A small Drime on this machine, after `FakeDrime.swift` of the iPhone app, with its storage and its sign-in.
class FakeDrime {
  late final HttpServer _server;
  late final HttpServer _storageServer;
  final files = <int, FakeFile>{};
  final calls = <String>[];
  final refused = <String>[];

  /// Deleted for good
  final erased = <int>[];

  /// path → statuses to answer before the real answer
  final failures = <String, List<int>>{};

  /// path → how long to wait before answering
  final delays = <String, Duration>{};
  int _next = 100;
  final _parts = <String, Map<int, Uint8List>>{};
  final _objects = <String, Uint8List>{};

  String access = 'access-1';
  String refresh = 'refresh-1';
  int expiresIn = 3600;
  int _generation = 1;
  bool authorizationEnded = false;
  String? challenge;
  Duration partDelay = Duration.zero;

  Uri get site => Uri.parse('http://127.0.0.1:${_server.port}');

  /// Another origin, as in reality: the token must not follow there
  Uri get storage => Uri.parse('http://127.0.0.1:${_storageServer.port}');

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_serve);
    _storageServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _storageServer.listen(_serve);
  }

  Future<void> stop() async {
    await _server.close(force: true);
    await _storageServer.close(force: true);
  }

  int asked(String call) => calls.where((c) => c.contains(call)).length;

  FakeFile folder(String name, [FakeFile? parent]) => _put(FakeFile(_next++, name, parent?.id, folder: true));

  FakeFile file(
    String name,
    FakeFile? parent,
    List<int> data, {
    String mime = 'image/jpeg',
    DateTime? taken,
    bool hashed = true,
    bool pictured = false,
  }) => _put(
    FakeFile(
      _next++,
      name,
      parent?.id,
      data: Uint8List.fromList(data),
      mime: mime,
      modified: (taken ?? DateTime.utc(2026, 6, 1)).millisecondsSinceEpoch,
      captured: taken?.toUtc().toIso8601String(),
      hashed: hashed,
      pictured: pictured,
    ),
  );

  FakeFile _put(FakeFile file) => files[file.id] = file;

  Iterable<FakeFile> named(String name) => files.values.where((file) => file.name == name);

  String path(FakeFile file) => [if (file.parent != null) path(files[file.parent]!), file.name].join('/');

  Future<void> _serve(HttpRequest request) async {
    final body = BytesBuilder(copy: false);
    try {
      await request.forEach(body.add);
    } on HttpException {
      return;
    }
    final bytes = body.takeBytes();
    final path = request.uri.path.replaceFirst('/api/v1/', '');
    calls.add('${request.method} $path');
    if (delays[path] case final wait?) {
      await Future.delayed(wait);
    }
    final (status, answer, headers) = _status(path) ?? _answer(request, path, bytes);
    if (path.startsWith('storage/part')) {
      await Future.delayed(partDelay);
    }
    final response = request.response..statusCode = status;
    headers.forEach(response.headers.set);
    final data = answer is Uint8List ? answer : utf8.encode(jsonEncode(answer));
    response.contentLength = data.length;
    response.add(data);
    try {
      await response.close();
    } on HttpException {
      return;
    }
  }

  (int, Object, Map<String, String>)? _status(String path) {
    final failing = failures[path];
    return failing == null || failing.isEmpty ? null : (failing.removeAt(0), {'message': 'test'}, const {});
  }

  static (int, Object, Map<String, String>) _ok(Object json) => (200, json, const {'content-type': 'application/json'});
  static const (int, Object, Map<String, String>) _missing = (404, {'message': 'not found'}, {});

  (int, Object, Map<String, String>) _answer(HttpRequest request, String path, Uint8List bytes) {
    final query = request.uri.queryParameters;
    final bearer = request.headers.value('authorization');

    if (path.startsWith('storage/')) {
      if (bearer != null) {
        refused.add('token sent to the storage');
        return (400, {'message': 'token'}, const {});
      }
      return _storage(request, path, bytes);
    }
    if (path.startsWith('/oauth/revoke')) {
      if (Uri.splitQueryString(utf8.decode(bytes))['token'] == refresh) {
        authorizationEnded = true;
        access = 'none';
      }
      return _ok(const <String, Object?>{});
    }
    if (path.startsWith('/oauth/token')) {
      return _token(Uri.splitQueryString(utf8.decode(bytes)));
    }
    if (bearer != 'Bearer $access') {
      return (401, {'message': 'Unauthenticated.'}, const {});
    }
    if (path.startsWith('/thumbs/')) {
      final parts = path.split('/');
      final file = files[int.parse(parts[2])]!;
      return '${file.pictureVersion}' == parts[3]
          ? (200, Uint8List.fromList(utf8.encode('small ${file.name}')), const {'content-type': 'image/webp'})
          : _missing;
    }
    final json = bytes.isEmpty ? const <String, dynamic>{} : jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    switch ('${request.method} $path') {
      case 'GET users/me':
        return _ok({
          'user': {'id': 7, 'email': 'test@example.invalid', 'display_name': 'Test'},
        });
      case 'GET user/space-usage':
        return _ok({'used': 1024, 'available': 1 << 40});
      case 'GET drive/file-entries':
        final all = files.values.where((file) {
          if (query['deletedOnly'] == 'true') {
            return file.trashed;
          }
          final parent = query['folderId'];
          return !file.trashed &&
              (parent == null || 'f${file.parent}' == parent) &&
              (query['type'] != 'folder' || file.folder) &&
              file.name.contains(query['query'] ?? '');
        }).toList();
        final size = min(int.parse(query['perPage']!), pageSize);
        final page = int.parse(query['page']!);
        return _ok({
          'data': all.skip((page - 1) * size).take(size).map((file) => file.json).toList(),
          'last_page': max(1, (all.length / size).ceil()),
        });
      case 'POST file-entries/delete':
        for (final id in (json['entryIds'] as List).cast<int>()) {
          if (json['deleteForever'] == true) {
            if (!files[id]!.trashed) {
              refused.add('deleted for good what was not in the trash');
            }
            files.remove(id);
            erased.add(id);
          } else {
            files[id]!.trashed = true;
          }
        }
        return _ok({'status': 'success'});
      case 'POST file-entries/restore':
        for (final id in (json['entryIds'] as List).cast<int>()) {
          files[id]!.trashed = false;
        }
        return _ok({'status': 'success'});
      case 'POST folders':
        final parent = json['parentId'];
        return _ok({'folder': folder(json['name'] as String, parent == null ? null : files[parent]).json});
      case 'POST file-entries/hash/check':
        final file = files.values.where((f) => !f.folder && f.hashed && f.sha == json['fileHash']).firstOrNull;
        return _ok({'exists': file != null, 'entry': file?.json});
      case 'POST s3/simple/presign':
        final key = 'uploads/${_next++}/${json['filename']}';
        return _ok({'url': '$storage/api/v1/storage/object?key=${Uri.encodeQueryComponent(key)}', 'key': key});
      case 'POST s3/multipart/create':
        final key = 'uploads/${_next++}/${json['filename']}';
        _parts[key] = {};
        return _ok({'key': key, 'uploadId': 'u1'});
      case 'POST s3/multipart/batch-sign-part-urls':
        return _ok({
          'urls': [
            for (final n in json['partNumbers'] as List)
              {
                'partNumber': n,
                'url': '$storage/api/v1/storage/part?n=$n&key=${Uri.encodeQueryComponent(json['key'] as String)}',
              },
          ],
        });
      case 'POST s3/multipart/complete':
        final parts = _parts.remove(json['key'])!;
        final whole = BytesBuilder();
        for (final part in json['parts'] as List) {
          final data = parts[part['PartNumber']]!;
          if (part['ETag'] != '"${md5.convert(data)}"') {
            return (400, {'message': 'wrong tag'}, const {});
          }
          whole.add(data);
        }
        _objects[json['key'] as String] = whole.takeBytes();
        return _ok({'location': 'x'});
      case 'POST s3/multipart/abort':
        _parts.remove(json['key']);
        return _ok({'status': 'success'});
      case 'POST s3/entries':
        final key = _objects.keys.firstWhere((key) => key.endsWith('/${json['filename']}'));
        final data = _objects.remove(key)!;
        final stored = _put(
          FakeFile(
            _next++,
            json['clientName'] as String,
            json['parentId'] as int,
            data: data,
            mime: json['clientMime'] as String,
            modified: json['lastModified'] as int,
          ),
        );
        if (stored.sha != json['fileHash'] || data.length != json['size']) {
          return (422, {'message': 'does not match'}, const {});
        }
        return _ok({'fileEntry': stored.json});
    }
    final parts = path.split('/');
    if (parts.length == 3 && parts[0] == 'file-entries') {
      if (parts[1] == 'download') {
        final file = files.values.where((file) => file.key == parts[2]).firstOrNull;
        return file == null ? _missing : (302, '', {'location': '$storage/api/v1/storage/file?id=${file.id}'});
      }
      final file = files[int.parse(parts[1])];
      if (file == null) {
        return _missing;
      }
      switch (parts[2]) {
        case 'model':
          return _ok({'fileEntry': file.json});
        case 'metadata':
          file.metadata = json;
          return _ok({'status': 'success'});
        case 'verify-integrity':
          final verified = file.sha == json['sha256'];
          return _ok({'verified': verified, 'serverHash': file.sha});
      }
    }
    refused.add('${request.method} $path');
    return _missing;
  }

  int pageSize = 1000;

  (int, Object, Map<String, String>) _storage(HttpRequest request, String path, Uint8List bytes) {
    final query = request.uri.queryParameters;
    switch (path) {
      case 'storage/object':
        _objects[query['key']!] = bytes;
        return (200, '', {'etag': '"${md5.convert(bytes)}"'});
      case 'storage/part':
        _parts[query['key']]?[int.parse(query['n']!)] = bytes;
        return (200, '', {'etag': '"${md5.convert(bytes)}"'});
      default:
        final file = files[int.parse(query['id']!)]!;
        final range = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(request.headers.value('range') ?? '');
        if (range == null) {
          return (200, file.data, const {'accept-ranges': 'bytes', 'content-type': 'application/octet-stream'});
        }
        final from = int.parse(range[1]!);
        final to = range[2]!.isEmpty ? file.data.length - 1 : min(int.parse(range[2]!), file.data.length - 1);
        return (
          206,
          Uint8List.sublistView(file.data, from, to + 1),
          {'accept-ranges': 'bytes', 'content-range': 'bytes $from-$to/${file.data.length}'},
        );
    }
  }

  /// As Drime: a renewal ends both old tokens at once, and a refresh token that comes twice ends everything.
  (int, Object, Map<String, String>) _token(Map<String, String> form) {
    if (form['grant_type'] == 'authorization_code') {
      final proof = base64Url.encode(sha256.convert(utf8.encode(form['code_verifier']!)).bytes).replaceAll('=', '');
      if (form['code'] != 'good' || proof != challenge) {
        return (400, {'error': 'invalid_grant'}, const {});
      }
    } else if (authorizationEnded || form['refresh_token'] != refresh) {
      authorizationEnded = true;
      access = 'none';
      return (400, {'error': 'invalid_grant'}, const {});
    }
    _generation++;
    access = 'access-$_generation';
    refresh = 'refresh-$_generation';
    return _ok({
      'access_token': access,
      'refresh_token': refresh,
      'expires_in': expiresIn,
      'scope': 'files.write folders.write analytics.read',
    });
  }
}
