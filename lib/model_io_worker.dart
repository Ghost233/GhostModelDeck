import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

typedef FileIdentity = ({
  int size,
  int modifiedMicros,
  int? device,
  int? inode,
});

class ScannedPathEntry {
  const ScannedPathEntry({
    required this.path,
    required this.isLink,
    this.linkTarget,
  });

  final String path;
  final bool isLink;
  final String? linkTarget;
}

const _macStatSize = 144;
const _macStatDevOffset = 0;
const _macStatInoOffset = 8;

final _posixLink = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Pointer<Utf8>, Pointer<Utf8>),
      int Function(Pointer<Utf8>, Pointer<Utf8>)
    >('link');

final _posixStat = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Pointer<Utf8>, Pointer<Uint8>),
      int Function(Pointer<Utf8>, Pointer<Uint8>)
    >('stat');

final _posixLstat = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Pointer<Utf8>, Pointer<Uint8>),
      int Function(Pointer<Utf8>, Pointer<Uint8>)
    >('lstat');

final _posixErrno = DynamicLibrary.process()
    .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
      '__error',
    );

/// Calls POSIX `link(2)` and returns `0` on success or the positive `errno`.
int linkFileWithErrno(String from, String to) {
  final fromPtr = from.toNativeUtf8();
  final toPtr = to.toNativeUtf8();
  try {
    if (_posixLink(fromPtr, toPtr) == 0) return 0;
    return _posixErrno().value;
  } finally {
    malloc.free(fromPtr);
    malloc.free(toPtr);
  }
}

/// Returns `(device, inode)` on macOS without calling `dlsym` per invocation.
(int, int)? readPosixDeviceInodeSync(String path, {bool followLinks = true}) {
  if (!Platform.isMacOS) return null;
  final pathPtr = path.toNativeUtf8();
  final statPtr = calloc<Uint8>(_macStatSize);
  try {
    final rc = followLinks
        ? _posixStat(pathPtr, statPtr)
        : _posixLstat(pathPtr, statPtr);
    if (rc != 0) return null;
    final view = ByteData.sublistView(statPtr.asTypedList(_macStatSize));
    final device = view.getInt32(_macStatDevOffset, Endian.host);
    final inode = view.getUint64(_macStatInoOffset, Endian.host);
    return (device, inode);
  } finally {
    malloc.free(pathPtr);
    calloc.free(statPtr);
  }
}

FileIdentity? statFileIdentitySync(String path, {bool followLinks = true}) {
  try {
    final stat = followLinks ? File(path).statSync() : Link(path).statSync();
    if (stat.type == FileSystemEntityType.notFound) return null;
    final devIno = readPosixDeviceInodeSync(path, followLinks: followLinks);
    return (
      size: stat.size,
      modifiedMicros: stat.modified.toUtc().microsecondsSinceEpoch,
      device: devIno?.$1,
      inode: devIno?.$2,
    );
  } on FileSystemException {
    return null;
  }
}

Future<FileIdentity?> statFileIdentity(
  String path, {
  bool followLinks = true,
}) async => statFileIdentitySync(path, followLinks: followLinks);

Future<String> sha256FileInIsolate(String path) =>
    Isolate.run(() => sha256FileSync(path));

Future<String> gitBlobSha1FileInIsolate(String path, int size) =>
    Isolate.run(() => gitBlobSha1FileSync(path, size));

String gitBlobSha1FileSync(String path, int size) {
  final file = File(path).openSync();
  try {
    late final Digest result;
    final sink = ChunkedConversionSink<Digest>.withCallback(
      (digests) => result = digests.single,
    );
    final input = sha1.startChunkedConversion(sink);
    input.add(utf8.encode('blob $size\u0000'));
    for (final chunk in _readSyncChunksIterable(file)) {
      input.add(chunk);
    }
    input.close();
    return result.toString();
  } finally {
    file.closeSync();
  }
}

Iterable<List<int>> _readSyncChunksIterable(RandomAccessFile file) sync* {
  final buffer = Uint8List(256 * 1024);
  while (true) {
    final read = file.readIntoSync(buffer);
    if (read <= 0) break;
    yield Uint8List.sublistView(buffer, 0, read);
  }
}

String sha256FileSync(String path) {
  final file = File(path).openSync();
  try {
    late final Digest result;
    final sink = ChunkedConversionSink<Digest>.withCallback(
      (digests) => result = digests.single,
    );
    final input = sha256.startChunkedConversion(sink);
    for (final chunk in _readSyncChunksIterable(file)) {
      input.add(chunk);
    }
    input.close();
    return result.toString();
  } finally {
    file.closeSync();
  }
}

const ignoredDirectoryNames = {'node_modules', '__pycache__'};

const nonModelInspectExtensions = {
  '.md',
  '.rst',
  '.pdf',
  '.png',
  '.jpg',
  '.jpeg',
  '.gif',
  '.webp',
  '.svg',
  '.mp4',
  '.wav',
  '.mp3',
  '.html',
  '.css',
  '.js',
  '.py',
  '.sh',
  '.yaml',
  '.yml',
  '.toml',
  '.log',
  '.csv',
  '.tsv',
  '.zip',
  '.tar',
  '.gz',
};

bool isHiddenOrIgnoredDir(String name) =>
    name.startsWith('.') || ignoredDirectoryNames.contains(name);

bool shouldSkipHeaderInspection(String path) {
  final slash = path.lastIndexOf(Platform.pathSeparator);
  final name = (slash < 0 ? path : path.substring(slash + 1)).toLowerCase();
  if (name == 'vocab.txt' ||
      name == 'merges.txt' ||
      name == 'readme' ||
      name == 'license' ||
      name.startsWith('readme.') ||
      name.startsWith('license.')) {
    return true;
  }
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return false;
  return nonModelInspectExtensions.contains(name.substring(dot));
}

({List<ScannedPathEntry> entries, List<String> errors}) listLibraryEntriesSync(
  String rootPath,
) {
  final entries = <ScannedPathEntry>[];
  final errors = <String>[];
  final stack = <Directory>[Directory(rootPath)];
  while (stack.isNotEmpty) {
    final current = stack.removeLast();
    List<FileSystemEntity> children;
    try {
      children = current.listSync(followLinks: false);
    } on FileSystemException catch (error) {
      errors.add('无法读取目录：${error.path ?? current.path}');
      continue;
    }
    for (final entity in children) {
      final path = entity.path;
      final slash = path.lastIndexOf(Platform.pathSeparator);
      final name = slash < 0 ? path : path.substring(slash + 1);
      if (entity is Directory) {
        if (!isHiddenOrIgnoredDir(name)) stack.add(entity);
        continue;
      }
      if (entity is Link) {
        try {
          if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) {
            continue;
          }
          final target = entity.resolveSymbolicLinksSync();
          entries.add(
            ScannedPathEntry(path: path, isLink: true, linkTarget: target),
          );
        } on FileSystemException {
          errors.add('无法解析链接：$path');
        }
        continue;
      }
      if (entity is File) {
        entries.add(ScannedPathEntry(path: path, isLink: false));
      }
    }
  }
  return (entries: entries, errors: errors);
}

/// Incrementally grows a forward-read file buffer without rewinding to 0.
class IncrementalFileBuffer {
  IncrementalFileBuffer(
    this._file, {
    required this.fileSize,
    required this.limit,
    int initialCapacity = 65536,
  }) : _buffer = Uint8List(
         math.min(math.min(fileSize, limit), initialCapacity),
       ) {
    if (_buffer.isNotEmpty) {
      _filled = _file.readIntoSync(_buffer, 0, _buffer.length);
    }
  }

  final RandomAccessFile _file;
  final int fileSize;
  final int limit;
  Uint8List _buffer;
  int _filled = 0;

  int get length => _filled;
  Uint8List get bytesView => Uint8List.sublistView(_buffer, 0, _filled);

  /// Ensures at least [requiredEnd] bytes are buffered, up to [fileSize]/[limit].
  void ensure(int requiredEnd) {
    if (requiredEnd <= _filled) return;
    final cap = math.min(fileSize, limit);
    if (_filled >= cap) return;
    final target = math.min(cap, math.max(_buffer.length * 2, requiredEnd));
    if (target > _buffer.length) {
      final grown = Uint8List(target);
      grown.setRange(0, _filled, _buffer);
      _buffer = grown;
    }
    while (_filled < target) {
      final read = _file.readIntoSync(_buffer, _filled, target);
      if (read <= 0) break;
      _filled += read;
    }
  }
}
