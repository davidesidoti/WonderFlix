import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';

import '../jellyfin/json_fields.dart';
import 'offline_models.dart';
import 'offline_progress.dart';
import 'offline_store.dart';

final _log = Logger('offline');

/// [OfflineStore] su cartelle vere (Android, Windows, Linux).
class FileOfflineStore implements OfflineStore {
  FileOfflineStore(this.root, {Future<DiskSpace?> Function(String path)? diskSpace})
      : _diskSpace = diskSpace;

  final Directory root;
  final Future<DiskSpace?> Function(String path)? _diskSpace;

  static const _entryName = 'entry.json';

  /// Quello che resta di `entry.json` quando la voce è da togliere.
  static const _deletedName = 'entry.deleted';

  /// Scritture della stessa voce in fila: due insieme userebbero lo stesso
  /// file temporaneo.
  final _writes = <String, Future<void>>{};

  /// Gli id arrivano dal server: nel percorso solo lettere e cifre.
  static String _segment(String id) {
    final key = jellyfinIdKey(id);
    if (!RegExp(r'^[A-Za-z0-9_]+$').hasMatch(key)) {
      throw ArgumentError.value(id, 'id', 'non valido per un percorso');
    }
    return key;
  }

  Directory _userDirectory(String userId) =>
      Directory('${root.path}${Platform.pathSeparator}${_segment(userId)}');

  Directory _directory(OfflineEntry entry) => Directory(
      '${_userDirectory(entry.userId).path}${Platform.pathSeparator}'
      '${_segment(entry.itemId)}');

  @override
  Future<List<OfflineEntry>> load() async {
    final entries = <OfflineEntry>[];
    if (!await root.exists()) return entries;
    await for (final user in root.list(followLinks: false)) {
      if (user is! Directory) continue;
      await for (final title in user.list(followLinks: false)) {
        if (title is! Directory) continue;
        final entry = await _read(title);
        if (entry != null) {
          entries.add(entry);
        } else {
          await _finishDeletion(title);
        }
      }
    }
    entries.sort((a, b) => a.addedAt.compareTo(b.addedAt));
    return entries;
  }

  /// Toglie [directory] se la sua voce era stata cancellata e non riaggiunta.
  Future<void> _finishDeletion(Directory directory) async {
    final base = '${directory.path}${Platform.pathSeparator}';
    try {
      if (await File('$base$_deletedName').exists() &&
          !await File('$base$_entryName').exists()) {
        await directory.delete(recursive: true);
      }
    } on Object catch (error) {
      _log.warning('titolo tolto a metà: ${error.runtimeType}');
    }
  }

  Future<OfflineEntry?> _read(Directory directory) async {
    final file =
        File('${directory.path}${Platform.pathSeparator}$_entryName');
    try {
      if (!await file.exists()) return null;
      final entry = OfflineEntry.fromJson(
          jsonDecode(await file.readAsString()) as Map<String, dynamic>);
      // Una cartella spostata a mano non deve far leggere (o cancellare)
      // quella di un altro titolo.
      if (_directory(entry).path != directory.path) return null;
      return entry;
    } on Object catch (error) {
      _log.warning('voce non leggibile: ${error.runtimeType}');
      return null;
    }
  }

  @override
  Future<void> save(OfflineEntry entry) => _queued(entry, () => _write(entry));

  @override
  Future<void> markDeleted(OfflineEntry entry) => _queued(entry, () async {
        final base = '${_directory(entry).path}${Platform.pathSeparator}';
        final file = File('$base$_entryName');
        if (await file.exists()) await file.rename('$base$_deletedName');
      });

  Future<void> _queued(OfflineEntry entry, Future<void> Function() action) {
    final previous = _writes[entry.id] ?? Future<void>.value();
    final write = previous.then((_) => action());
    // La coda va avanti anche dopo un errore, che resta di chi ha scritto.
    final settled = write.then<void>((_) {}, onError: (Object _) {});
    _writes[entry.id] = settled;
    settled.whenComplete(() {
      if (identical(_writes[entry.id], settled)) _writes.remove(entry.id);
    });
    return write;
  }

  Future<void> _write(OfflineEntry entry) async {
    final directory = await _directory(entry).create(recursive: true);
    final path = '${directory.path}${Platform.pathSeparator}$_entryName';
    final temporary = File('$path.tmp');
    await temporary.writeAsString(jsonEncode(entry.toJson()), flush: true);
    await temporary.rename(path);
  }

  @override
  String pathOf(OfflineEntry entry, String name) {
    if (!RegExp(r'^[A-Za-z0-9_-]+(\.[A-Za-z0-9]+)*$').hasMatch(name)) {
      throw ArgumentError.value(name, 'name', 'non è un nome semplice');
    }
    return '${_directory(entry).path}${Platform.pathSeparator}$name';
  }

  @override
  Future<void> writeAsset(
      OfflineEntry entry, String name, List<int> bytes) async {
    final path = pathOf(entry, name);
    await _directory(entry).create(recursive: true);
    final temporary = File('$path.tmp');
    await temporary.writeAsBytes(bytes, flush: true);
    await temporary.rename(path);
  }

  @override
  Future<bool> videoIntact(OfflineEntry entry) async {
    final name = entry.videoFile;
    if (name == null) return false;
    final stat = await FileStat.stat(pathOf(entry, name));
    return stat.type == FileSystemEntityType.file &&
        stat.size == entry.totalBytes;
  }

  @override
  Future<void> delete(OfflineEntry entry) async {
    await markDeleted(entry);
    await _remove(_directory(entry));
  }

  @override
  Future<void> deleteUser(String userId) async {
    await Future.wait(_writes.values.toList());
    await _remove(_userDirectory(userId));
  }

  @override
  Future<void> deleteAll() async {
    await Future.wait(_writes.values.toList());
    await _remove(root);
  }

  Future<void> _remove(Directory directory) async {
    if (await directory.exists()) await directory.delete(recursive: true);
  }

  File _progressFile(String userId) => File(
      '${_userDirectory(userId).path}${Platform.pathSeparator}progress.json');

  @override
  Future<List<OfflineProgress>> loadProgress(String userId) async {
    final file = _progressFile(userId);
    try {
      if (!await file.exists()) return const [];
      return [
        for (final json in jsonDecode(await file.readAsString()) as List)
          OfflineProgress.fromJson(json as Map<String, dynamic>),
      ];
    } on Object catch (error) {
      _log.warning('progressi non leggibili: ${error.runtimeType}');
      return const [];
    }
  }

  @override
  Future<void> saveProgress(
      String userId, List<OfflineProgress> progress) async {
    final file = _progressFile(userId);
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
        jsonEncode([for (final entry in progress) entry.toJson()]),
        flush: true);
    await temporary.rename(file.path);
  }

  @override
  Future<int> usedBytes(OfflineEntry entry) async {
    final directory = _directory(entry);
    if (!await directory.exists()) return 0;
    var total = 0;
    await for (final file
        in directory.list(recursive: true, followLinks: false)) {
      if (file is File) total += (await file.stat()).size;
    }
    return total;
  }

  @override
  Future<DiskSpace?> space() async {
    final diskSpace = _diskSpace;
    if (diskSpace == null) return null;
    try {
      await root.create(recursive: true);
      return await diskSpace(root.path);
    } on Object catch (error) {
      _log.warning('spazio del disco non letto: ${error.runtimeType}');
      return null;
    }
  }
}
