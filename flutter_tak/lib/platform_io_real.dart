import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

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
      final dirPath = File(filePath).parent.absolute.path;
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
