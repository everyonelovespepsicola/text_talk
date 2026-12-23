import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

const MethodChannel _androidFilesChannel = MethodChannel('com.texttalk.app/files');

class _PermissiveHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..badCertificateCallback = (X509Certificate cert, String host, int port) => true;
  }
}

/// Configures permissive TLS handling on IO platforms for self-signed private relays.
void setupHttpOverrides() {
  HttpOverrides.global = _PermissiveHttpOverrides();
}

/// Sends a raw UDP DNS query packet directly to explicit IPv4/IPv6 DNS servers.
Future<void> sendRawDnsPacketImpl(
  List<int> packet,
  String dnsQueryHost,
  List<String> ipv4Servers,
  List<String> ipv6Servers,
) async {
  try {
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    for (final serverIp in ipv4Servers) {
      try {
        socket.send(packet, InternetAddress(serverIp), 53);
      } catch (_) {}
    }
    await Future.delayed(const Duration(milliseconds: 30));
    socket.close();
  } catch (_) {}

  try {
    final socketV6 = await RawDatagramSocket.bind(InternetAddress.anyIPv6, 0);
    for (final serverIp in ipv6Servers) {
      try {
        socketV6.send(packet, InternetAddress(serverIp), 53);
      } catch (_) {}
    }
    await Future.delayed(const Duration(milliseconds: 30));
    socketV6.close();
  } catch (_) {}

  try {
    await InternetAddress.lookup(dnsQueryHost).timeout(const Duration(milliseconds: 1500));
  } catch (_) {}
}

/// Resolves a hostname using OS DNS to verify UDP port 53 reachability.
Future<bool> probeDnsLookupImpl(String host) async {
  try {
    final addresses = await InternetAddress.lookup(host).timeout(const Duration(milliseconds: 1500));
    return addresses.isNotEmpty;
  } catch (_) {
    return false;
  }
}

/// Tests raw TCP reachability to a host and port.
Future<bool> testTcpReachabilityImpl(String host, int port) async {
  try {
    final socket = await Socket.connect(host, port, timeout: const Duration(seconds: 3));
    socket.destroy();
    return true;
  } catch (_) {
    return false;
  }
}

/// Saves received bytes under Downloads/TextTalk on Android or documents dir elsewhere.
Future<String> saveFileBytesImpl(String safeFileName, Uint8List bytes) async {
  try {
    Directory? dir;
    if (Platform.isAndroid) {
      try {
        final downloadDir = Directory('/storage/emulated/0/Download/TextTalk');
        if (!await downloadDir.exists()) {
          await downloadDir.create(recursive: true);
        }
        dir = downloadDir;
      } catch (_) {
        dir = await getExternalStorageDirectory().timeout(const Duration(milliseconds: 800)) ??
            await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 800));
      }
    } else {
      dir = await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 800));
    }
    final file = File("${dir.path}${Platform.pathSeparator}$safeFileName");
    await file.writeAsBytes(bytes);
    return file.path;
  } catch (_) {
    try {
      final fallbackDir = await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 800));
      final file = File("${fallbackDir.path}${Platform.pathSeparator}$safeFileName");
      await file.writeAsBytes(bytes);
      return file.path;
    } catch (_) {
      return "";
    }
  }
}

/// Reads bytes from a local file path when available on IO platforms.
Future<Uint8List?> readFileBytesFromPathImpl(String path) async {
  try {
    return await File(path).readAsBytes();
  } catch (_) {
    return null;
  }
}

/// Returns file byte length on disk without loading contents into memory.
Future<int> getFileSizeImpl(String path) async {
  try {
    return await File(path).length();
  } catch (_) {
    return 0;
  }
}

/// Reads a single slice [offset, offset+length) directly from disk via RandomAccessFile.
Future<Uint8List?> readFileSliceImpl(String path, int offset, int length) async {
  RandomAccessFile? raf;
  try {
    final file = File(path);
    if (!await file.exists()) return null;
    raf = await file.open(mode: FileMode.read);
    final total = await raf.length();
    if (offset < 0 || offset >= total) return Uint8List(0);
    final toRead = (offset + length > total) ? (total - offset) : length;
    await raf.setPosition(offset);
    return await raf.read(toRead);
  } catch (_) {
    return null;
  } finally {
    try {
      await raf?.close();
    } catch (_) {}
  }
}

/// Computes SHA-256 hex digest of a file on disk using constant-memory 64 KB streaming reads.
Future<String> computeFileSha256Impl(String path) async {
  try {
    final file = File(path);
    if (!await file.exists()) return '';
    final sink = _DigestSink();
    final hashInput = sha256.startChunkedConversion(sink);
    await for (final chunk in file.openRead()) {
      hashInput.add(chunk);
    }
    hashInput.close();
    return sink.value?.toString() ?? '';
  } catch (_) {
    return '';
  }
}

/// Resolves & initializes an empty target file under Downloads/TextTalk for streaming downloads.
Future<String> createDownloadTargetFileImpl(String safeFileName) async {
  try {
    Directory? dir;
    if (Platform.isAndroid) {
      try {
        final downloadDir = Directory('/storage/emulated/0/Download/TextTalk');
        if (!await downloadDir.exists()) {
          await downloadDir.create(recursive: true);
        }
        dir = downloadDir;
      } catch (_) {
        dir = await getExternalStorageDirectory().timeout(const Duration(milliseconds: 800)) ??
            await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 800));
      }
    } else {
      dir = await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 800));
    }
    final file = File("${dir.path}${Platform.pathSeparator}$safeFileName");
    await file.writeAsBytes(const [], flush: true);
    return file.path;
  } catch (_) {
    try {
      final fallbackDir = await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 800));
      final file = File("${fallbackDir.path}${Platform.pathSeparator}$safeFileName");
      await file.writeAsBytes(const [], flush: true);
      return file.path;
    } catch (_) {
      return '';
    }
  }
}

/// Opens a writable random-access handle for streaming torrent piece writes directly to disk.
Future<Object?> openRandomAccessWriterImpl(String path) async {
  try {
    final file = File(path);
    await file.parent.create(recursive: true);
    return await file.open(mode: FileMode.write);
  } catch (_) {
    return null;
  }
}

/// Scans a directory recursively in deterministic relative-path order and hashes each file via 64 KB streams.
Future<({String folderName, List<({String relativePath, String fullPath, int size, String sha256Hex})> files})?>
    scanDirectoryTreeImpl(String dirPath) async {
  try {
    final rootDir = Directory(dirPath);
    if (!await rootDir.exists()) return null;
    final cleanRoot = rootDir.absolute.path.replaceAll(RegExp(r'[\\/]+$'), '');
    final folderName = cleanRoot.split(RegExp(r'[\\/]')).last;
    final entries = <({String relativePath, String fullPath, int size, String sha256Hex})>[];

    await for (final entity in rootDir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final fullPath = entity.absolute.path;
      var rel = fullPath;
      if (rel.startsWith(cleanRoot)) {
        rel = rel.substring(cleanRoot.length);
      }
      rel = rel.replaceAll('\\', '/').replaceAll(RegExp(r'^/+'), '');
      if (rel.isEmpty) continue;
      final size = await entity.length();
      final digest = size > 0 ? await computeFileSha256Impl(fullPath) : '';
      entries.add((
        relativePath: rel,
        fullPath: fullPath,
        size: size,
        sha256Hex: digest,
      ));
    }
    entries.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    return (folderName: folderName, files: entries);
  } catch (_) {
    return null;
  }
}

/// Resolves & creates the root output directory under Downloads/TextTalk/<safeFolderName> (or fallback).
Future<String> createDownloadFolderRootImpl(
  String safeFolderName, {
  String? rootOverride,
}) async {
  if (rootOverride != null && rootOverride.trim().isNotEmpty) {
    try {
      final dir = Directory(rootOverride);
      await dir.create(recursive: true);
      return dir.path;
    } catch (_) {
      return '';
    }
  }
  try {
    Directory? baseDir;
    if (Platform.isAndroid) {
      try {
        final downloadDir = Directory('/storage/emulated/0/Download/TextTalk');
        if (!await downloadDir.exists()) {
          await downloadDir.create(recursive: true);
        }
        baseDir = downloadDir;
      } catch (_) {
        baseDir = await getExternalStorageDirectory().timeout(const Duration(milliseconds: 800)) ??
            await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 800));
      }
    } else {
      baseDir = await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 800));
    }
    final target = Directory("${baseDir.path}${Platform.pathSeparator}$safeFolderName");
    await target.create(recursive: true);
    // Probe writability cleanly under Android Scoped Storage before committing to this root.
    final probe = File("${target.path}${Platform.pathSeparator}.tt_probe");
    await probe.writeAsBytes(const [], flush: true);
    await probe.delete();
    return target.path;
  } catch (_) {
    try {
      final fallbackDir = await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 800));
      final target = Directory("${fallbackDir.path}${Platform.pathSeparator}$safeFolderName");
      await target.create(recursive: true);
      return target.path;
    } catch (_) {
      return '';
    }
  }
}

/// Returns true if a regular file exists at `path` on disk.
Future<bool> fileExistsImpl(String path) async {
  try {
    return await File(path).exists();
  } catch (_) {
    return false;
  }
}

/// Returns ordered candidate directories where downloaded files/folders may already reside.
Future<List<String>> getCandidateDownloadRootsImpl() async {
  final roots = <String>[];
  void addPath(String? p) {
    if (p != null && p.trim().isNotEmpty && !roots.contains(p)) {
      roots.add(p);
    }
  }

  if (Platform.isAndroid) {
    addPath('/storage/emulated/0/Download/TextTalk');
    try {
      final ext = await getExternalStorageDirectory().timeout(const Duration(milliseconds: 600));
      addPath(ext?.path);
    } catch (_) {}
  } else {
    try {
      final docs = await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 600));
      addPath(docs.path);
    } catch (_) {}
    try {
      final dl = await getDownloadsDirectory().timeout(const Duration(milliseconds: 600));
      addPath(dl?.path);
      if (dl != null) {
        addPath('${dl.path}${Platform.pathSeparator}TextTalk');
      }
    } catch (_) {}
    return roots;
  }

  try {
    final docs = await getApplicationDocumentsDirectory().timeout(const Duration(milliseconds: 600));
    addPath(docs.path);
  } catch (_) {}
  return roots;
}

/// Creates an empty 0-byte file on disk (used for empty files inside multi-file folder torrents).
Future<bool> createEmptyFileImpl(String path) async {
  try {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(const [], flush: true);
    return true;
  } catch (_) {
    return false;
  }
}

/// Writes `bytes` at `offset` to an open handle returned by `openRandomAccessWriterImpl`.
Future<bool> writeRandomAccessSliceImpl(Object? handle, int offset, Uint8List bytes) async {
  if (handle is! RandomAccessFile) return false;
  try {
    await handle.setPosition(offset);
    await handle.writeFrom(bytes);
    return true;
  } catch (_) {
    return false;
  }
}

/// Flushes and closes an open random-access writer handle.
Future<void> closeRandomAccessWriterImpl(Object? handle) async {
  if (handle is! RandomAccessFile) return;
  try {
    await handle.flush();
    await handle.close();
  } catch (_) {}
}

/// Writes a diagnostic/test report file on IO platforms when requested by test-only.ps1.
Future<void> writeReportFileImpl(String path, String contents) async {
  if (path.isEmpty) return;
  try {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsString(contents);
  } catch (_) {}
}

/// Exits the process with the provided status code (used in headless auto-test mode).
void exitProcessImpl(int code) {
  exit(code);
}

/// Reveals or opens the saved/sent file in the OS file explorer / manager.
Future<bool> openFileInExplorerImpl(String filePath) async {
  if (filePath.trim().isEmpty) return false;
  try {
    if (Platform.isWindows) {
      final dir = Directory(filePath);
      if (await dir.exists()) {
        await Process.run('explorer.exe', [dir.absolute.path]);
        return true;
      }
      final file = File(filePath);
      if (await file.exists()) {
        await Process.run('explorer.exe', ['/select,', file.absolute.path]);
        return true;
      }
      final parent = file.parent;
      if (await parent.exists()) {
        await Process.run('explorer.exe', [parent.absolute.path]);
        return true;
      }
      return false;
    } else if (Platform.isMacOS) {
      final dir = Directory(filePath);
      if (await dir.exists()) {
        final res = await Process.run('open', [dir.absolute.path]);
        return res.exitCode == 0;
      }
      final file = File(filePath);
      if (await file.exists()) {
        final res = await Process.run('open', ['-R', file.absolute.path]);
        return res.exitCode == 0;
      }
      if (await file.parent.exists()) {
        final res = await Process.run('open', [file.parent.absolute.path]);
        return res.exitCode == 0;
      }
      return false;
    } else if (Platform.isLinux) {
      final dirPath = await Directory(filePath).exists()
          ? Directory(filePath).absolute.path
          : File(filePath).parent.absolute.path;
      final res = await Process.run('xdg-open', [dirPath]);
      return res.exitCode == 0;
    } else if (Platform.isAndroid) {
      final ok = await _androidFilesChannel.invokeMethod<bool>(
        'openInExplorer',
        {'path': filePath},
      );
      return ok ?? false;
    }
  } catch (_) {}
  return false;
}
