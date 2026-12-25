import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';

enum TorBootstrapState {
  stopped,
  starting,
  bootstrapping,
  ready,
  error,
}

typedef Socks5Connection = ({
  Socket socket,
  StreamSubscription<Uint8List> subscription,
  List<int> initialBytes,
});

/// Manages an embedded/local Tor daemon (`libTor.so` on Android, `tor.exe` on Windows,
/// or an existing local 127.0.0.1:9050/9051 daemon), pure-Dart ControlPort v3 `.onion`
/// provisioning (`ADD_ONION`), and pure-Dart SOCKS5 dialing without extra packages.
class TorOnionEngine {
  static const MethodChannel _torChannel = MethodChannel('com.texttalk.app/tor');
  static final Map<String, Future<void>> _activeShutdownByDir = {};

  final String? torBinaryOverride;
  final int? socksPortOverride;
  final int? controlPortOverride;
  final int? httpTunnelPortOverride;

  Process? _torProcess;
  Timer? _bootstrapTimer;
  final StreamController<String> _statusController =
      StreamController<String>.broadcast();

  TorBootstrapState _state = TorBootstrapState.stopped;
  int _bootstrapPercent = 0;
  int _socksPort = 0;
  int _controlPort = 0;
  int _httpTunnelPort = 0;
  String? _cookieAuthFilePath;
  String? _localOnionHost;
  int? _localVirtualPort;
  String? _serviceId;
  String? _lastPrivateKey;
  String? _lastError;
  String? _activeDataDirPath;
  bool _disposed = false;
  bool _usingExternalDaemon = false;

  TorOnionEngine({
    this.torBinaryOverride,
    this.socksPortOverride,
    this.controlPortOverride,
    this.httpTunnelPortOverride,
  });

  TorBootstrapState get state => _state;
  int get bootstrapPercent => _bootstrapPercent;
  int get socksPort => _socksPort;
  int get controlPort => _controlPort;
  int get httpTunnelPort => _httpTunnelPort;
  String? get localOnionHost => _localOnionHost;
  int? get localVirtualPort => _localVirtualPort;
  String? get localOnionEndpoint =>
      (_localOnionHost != null && _localVirtualPort != null)
          ? '$_localOnionHost:$_localVirtualPort'
          : null;
  String? get lastPrivateKey => _lastPrivateKey;
  String? get lastError => _lastError;
  bool get isSupported => !kIsWeb;
  bool get isReady =>
      _state == TorBootstrapState.ready && _socksPort > 0;

  Stream<String> get onStatusChanged => _statusController.stream;

  void _emitStatus([String? label]) {
    if (_disposed || _statusController.isClosed) return;
    _statusController.add(label ?? statusSummary);
  }

  String get statusSummary {
    switch (_state) {
      case TorBootstrapState.stopped:
        return 'Tor stopped';
      case TorBootstrapState.starting:
        return 'Starting Tor daemon...';
      case TorBootstrapState.bootstrapping:
        return 'Tor bootstrapping $_bootstrapPercent%';
      case TorBootstrapState.ready:
        return _localOnionHost != null
            ? 'Onion ready ($_localOnionHost)'
            : 'Tor SOCKS5 ready';
      case TorBootstrapState.error:
        return _lastError ?? 'Tor error';
    }
  }

  /// Creates an `http.Client` that routes all HTTP/HTTPS traffic through Tor's local `HTTPTunnelPort`
  /// so relay discovery/fallback hides real IP addresses and reaches `.onion` HTTP relays natively.
  http.Client? createTorHttpClient() {
    if (_httpTunnelPort <= 0) return null;
    final raw = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..idleTimeout = const Duration(seconds: 15)
      ..findProxy = (_) => 'PROXY 127.0.0.1:$_httpTunnelPort';
    return _ForceCloseTorHttpClient(raw);
  }

  /// Opens a TCP connection through a SOCKS5 proxy (`ATYP=0x03`, no local DNS leak).
  /// Returns the open [Socket], its single active [StreamSubscription], and any bytes
  /// already buffered right after the SOCKS5 server reply so callers can swap `onData`
  /// without triggering Dart's single-subscription stream error.
  static Future<Socks5Connection> dialSocks5({
    required String proxyHost,
    required int proxyPort,
    required String targetHost,
    required int targetPort,
    Duration timeout = const Duration(seconds: 40),
  }) async {
    final socket = await Socket.connect(proxyHost, proxyPort, timeout: timeout);
    final buffer = <int>[];
    final completerMap = <int, Completer<void>>{};
    var wantBytes = 0;
    Object? streamErr;
    var streamClosed = false;

    void checkReady() {
      final pending = completerMap[wantBytes];
      if (pending != null && !pending.isCompleted) {
        if (buffer.length >= wantBytes) {
          pending.complete();
        } else if (streamErr != null) {
          pending.completeError(streamErr!);
        } else if (streamClosed) {
          pending.completeError(
            const SocketException('SOCKS5 proxy closed connection during handshake'),
          );
        }
      }
    }

    final sub = socket.listen(
      (chunk) {
        buffer.addAll(chunk);
        checkReady();
      },
      onError: (Object err) {
        streamErr = err;
        checkReady();
      },
      onDone: () {
        streamClosed = true;
        checkReady();
      },
      cancelOnError: false,
    );

    Future<List<int>> readExact(int count) async {
      if (buffer.length < count) {
        if (streamErr != null) throw streamErr!;
        if (streamClosed) {
          throw const SocketException('SOCKS5 proxy closed unexpectedly');
        }
        wantBytes = count;
        final c = Completer<void>();
        completerMap[count] = c;
        try {
          await c.future.timeout(timeout);
        } finally {
          completerMap.remove(count);
          wantBytes = 0;
        }
      }
      final out = buffer.sublist(0, count);
      buffer.removeRange(0, count);
      return out;
    }

    try {
      // 1. Greeting: VER=5, NMETHODS=1, NO AUTH=0
      socket.add(const [0x05, 0x01, 0x00]);
      await socket.flush().timeout(timeout);
      final greet = await readExact(2);
      if (greet[0] != 0x05 || greet[1] != 0x00) {
        throw SocketException('SOCKS5 auth method rejected: $greet');
      }

      // 2. CONNECT request with ATYP=0x03 (domain/onion resolved by Tor)
      final hostBytes = utf8.encode(targetHost.trim());
      if (hostBytes.isEmpty || hostBytes.length > 255) {
        throw ArgumentError('Invalid SOCKS5 target host: $targetHost');
      }
      final req = BytesBuilder()
        ..add(const [0x05, 0x01, 0x00, 0x03])
        ..addByte(hostBytes.length)
        ..add(hostBytes)
        ..addByte((targetPort >> 8) & 0xFF)
        ..addByte(targetPort & 0xFF);
      socket.add(req.toBytes());
      await socket.flush().timeout(timeout);

      final head = await readExact(4);
      if (head[0] != 0x05 || head[1] != 0x00) {
        throw SocketException('SOCKS5 connect to $targetHost:$targetPort failed (rep=${head[1]})');
      }
      final atyp = head[3];
      if (atyp == 0x01) {
        await readExact(4 + 2);
      } else if (atyp == 0x03) {
        final len = (await readExact(1))[0];
        await readExact(len + 2);
      } else if (atyp == 0x04) {
        await readExact(16 + 2);
      } else {
        throw SocketException('Unknown SOCKS5 ATYP: $atyp');
      }

      return (
        socket: socket,
        subscription: sub,
        initialBytes: List<int>.from(buffer),
      );
    } catch (_) {
      await sub.cancel();
      socket.destroy();
      rethrow;
    }
  }

  /// Sends a single command to a running Tor ControlPort and returns its response lines.
  static Future<List<String>> sendControlCommand({
    required String host,
    required int port,
    required String command,
    String? cookieFilePath,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final socket = await Socket.connect(host, port, timeout: timeout);
    final lines = <String>[];
    final partial = StringBuffer();
    final queue = <String>[];
    Completer<String>? lineWaiter;

    final sub = socket.listen(
      (chunk) {
        final text = utf8.decode(chunk, allowMalformed: true);
        for (int i = 0; i < text.length; i++) {
          final ch = text[i];
          if (ch == '\n') {
            final complete = partial.toString().replaceAll('\r', '');
            partial.clear();
            if (lineWaiter != null && !lineWaiter!.isCompleted) {
              final w = lineWaiter!;
              lineWaiter = null;
              w.complete(complete);
            } else {
              queue.add(complete);
            }
          } else {
            partial.write(ch);
          }
        }
      },
      onError: (Object err) {
        if (lineWaiter != null && !lineWaiter!.isCompleted) {
          lineWaiter!.completeError(err);
        }
      },
      onDone: () {
        if (lineWaiter != null && !lineWaiter!.isCompleted) {
          lineWaiter!.completeError(const SocketException('Tor ControlPort closed'));
        }
      },
    );

    Future<String> nextLine() async {
      if (queue.isNotEmpty) return queue.removeAt(0);
      final c = Completer<String>();
      lineWaiter = c;
      return c.future.timeout(timeout);
    }

    Future<List<String>> readReply() async {
      final reply = <String>[];
      while (true) {
        final line = await nextLine();
        reply.add(line);
        if (line.length >= 4 && line[3] == ' ') {
          return reply;
        }
      }
    }

    try {
      String authCmd = 'AUTHENTICATE';
      if (cookieFilePath != null && cookieFilePath.isNotEmpty) {
        final cookieFile = File(cookieFilePath);
        if (await cookieFile.exists()) {
          final bytes = await cookieFile.readAsBytes();
          final hex = bytes
              .map((b) => b.toRadixString(16).padLeft(2, '0'))
              .join();
          authCmd = 'AUTHENTICATE $hex';
        }
      }

      socket.write('$authCmd\r\n');
      await socket.flush().timeout(timeout);
      final authReply = await readReply();
      if (authReply.isEmpty || !authReply.last.startsWith('250')) {
        throw SocketException('Tor ControlPort AUTHENTICATE failed: $authReply');
      }

      socket.write('$command\r\n');
      await socket.flush().timeout(timeout);
      lines.addAll(await readReply());
      if (lines.isEmpty || !lines.last.startsWith('250')) {
        throw SocketException('Tor ControlPort command failed ($command): $lines');
      }
      return lines;
    } finally {
      await sub.cancel();
      socket.destroy();
    }
  }

  /// Starts bundled or external Tor, waits until 100% bootstrapped, and creates a v3 `.onion`.
  Future<bool> start({
    required int targetLocalTcpPort,
    int virtualPort = 8889,
    String? savedPrivateKey,
    String? dataDirTag,
  }) async {
    if (_disposed) return false;
    if (_state == TorBootstrapState.ready && _localOnionHost != null) {
      return true;
    }

    _lastError = null;
    _state = TorBootstrapState.starting;
    _bootstrapPercent = 0;
    _emitStatus();

    try {
      // 1. If explicit overrides point to an already-running external daemon, try that first.
      if (socksPortOverride != null && controlPortOverride != null && torBinaryOverride == null) {
        _socksPort = socksPortOverride!;
        _controlPort = controlPortOverride!;
        _httpTunnelPort = httpTunnelPortOverride ?? 0;
        _usingExternalDaemon = true;
      } else {
        final binaryPath = await _resolveTorBinaryPath();
        if (binaryPath != null) {
          await _launchBundledTor(binaryPath, dataDirTag: dataDirTag);
        } else if (await _canReachPort('127.0.0.1', socksPortOverride ?? 9050)) {
          _socksPort = socksPortOverride ?? 9050;
          _controlPort = controlPortOverride ?? 9051;
          _httpTunnelPort = httpTunnelPortOverride ?? 0;
          _usingExternalDaemon = true;
        } else {
          _state = TorBootstrapState.error;
          _lastError =
              'Tor binary not found (bundle libTor.so / tor.exe or start Orbot/Tor on 9050)';
          _emitStatus();
          return false;
        }
      }

      _state = TorBootstrapState.bootstrapping;
      _emitStatus();

      final bootstrapped = await _waitForBootstrap(timeout: const Duration(seconds: 75));
      if (!bootstrapped || _disposed) {
        _state = TorBootstrapState.error;
        _lastError ??= 'Tor bootstrap timed out ($_bootstrapPercent%)';
        _emitStatus();
        return false;
      }

      if (_controlPort > 0) {
        try {
          final keySpec = (savedPrivateKey != null && savedPrivateKey.trim().isNotEmpty)
              ? savedPrivateKey.trim()
              : 'NEW:ED25519-V3';
          final addRes = await sendControlCommand(
            host: '127.0.0.1',
            port: _controlPort,
            cookieFilePath: _cookieAuthFilePath,
            command: 'ADD_ONION $keySpec Flags=Detach Port=$virtualPort,127.0.0.1:$targetLocalTcpPort',
          );
          for (final line in addRes) {
            if (line.startsWith('250-ServiceID=')) {
              _serviceId = line.substring('250-ServiceID='.length).trim();
              _localOnionHost = '$_serviceId.onion';
              _localVirtualPort = virtualPort;
            } else if (line.startsWith('250-PrivateKey=')) {
              _lastPrivateKey = line.substring('250-PrivateKey='.length).trim();
            }
          }
        } catch (err) {
          // Socks-only fallback (e.g., Orbot with ControlPort restricted)
          _lastError = 'SOCKS5 ready (ControlPort ADD_ONION unavailable: $err)';
        }
      }

      _state = TorBootstrapState.ready;
      _emitStatus();
      return true;
    } catch (err) {
      _state = TorBootstrapState.error;
      _lastError = err.toString();
      _emitStatus();
      return false;
    }
  }

  Future<String?> _resolveTorBinaryPath() async {
    if (torBinaryOverride != null && torBinaryOverride!.isNotEmpty) {
      if (await File(torBinaryOverride!).exists()) return torBinaryOverride;
      return null;
    }
    if (Platform.isAndroid) {
      try {
        final nativeDir =
            await _torChannel.invokeMethod<String>('getNativeLibraryDir') ?? '';
        if (nativeDir.isNotEmpty) {
          final candidate = '$nativeDir${Platform.pathSeparator}libTor.so';
          if (await File(candidate).exists()) return candidate;
        }
      } catch (_) {}
      return null;
    }
    if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final candidate = '$exeDir${Platform.pathSeparator}tor.exe';
      if (await File(candidate).exists()) return candidate;
      return null;
    }
    if (Platform.isLinux || Platform.isMacOS) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final candidate = '$exeDir${Platform.pathSeparator}tor';
      if (await File(candidate).exists()) return candidate;
    }
    return null;
  }

  Future<int> _pickUnusedLoopbackPort() async {
    final sock = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = sock.port;
    await sock.close();
    return port;
  }

  Future<bool> _canReachPort(String host, int port) async {
    try {
      final s = await Socket.connect(host, port, timeout: const Duration(milliseconds: 500));
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<Directory> _resolveTorDataDir({String? dataDirTag}) async {
    Directory base;
    try {
      base = await getApplicationSupportDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    final cleanTag = (dataDirTag ?? '')
        .replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '')
        .trim();
    final path = cleanTag.isEmpty
        ? '${base.path}${Platform.pathSeparator}texttalk_tor_data'
        : '${base.path}${Platform.pathSeparator}texttalk_tor_data${Platform.pathSeparator}$cleanTag';
    final dir = Directory(path);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<void> _launchBundledTor(String binaryPath, {String? dataDirTag}) async {
    await stop();
    final dataDir = await _resolveTorDataDir(dataDirTag: dataDirTag);
    _activeDataDirPath = dataDir.path;
    final pending = _activeShutdownByDir[dataDir.path];
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
    _socksPort = socksPortOverride ?? await _pickUnusedLoopbackPort();
    _controlPort = controlPortOverride ?? await _pickUnusedLoopbackPort();
    _httpTunnelPort = httpTunnelPortOverride ?? await _pickUnusedLoopbackPort();
    _usingExternalDaemon = false;

    final cookiePath = '${dataDir.path}${Platform.pathSeparator}control_auth_cookie';
    _cookieAuthFilePath = cookiePath;
    final torrcFile = File('${dataDir.path}${Platform.pathSeparator}torrc');
    await torrcFile.writeAsString(
      'SocksPort 127.0.0.1:$_socksPort\n'
      'HTTPTunnelPort 127.0.0.1:$_httpTunnelPort\n'
      'ControlPort 127.0.0.1:$_controlPort\n'
      'CookieAuthentication 1\n'
      'CookieAuthFile $cookiePath\n'
      'ClientOnly 1\n'
      'ExitRelay 0\n'
      'AvoidDiskWrites 1\n'
      'DataDirectory ${dataDir.path}\n',
    );

    _torProcess = await Process.start(binaryPath, ['-f', torrcFile.path]);
    // Drain stdout/stderr so child pipe never blocks.
    _torProcess!.stdout.drain<void>().catchError((_) {});
    _torProcess!.stderr.drain<void>().catchError((_) {});
  }

  Future<bool> _waitForBootstrap({required Duration timeout}) async {
    final deadline = DateTime.now().add(timeout);
    while (!_disposed && DateTime.now().isBefore(deadline)) {
      if (_torProcess == null && !_usingExternalDaemon) return false;
      try {
        final lines = await sendControlCommand(
          host: '127.0.0.1',
          port: _controlPort,
          cookieFilePath: _cookieAuthFilePath,
          command: 'GETINFO status/bootstrap-phase',
          timeout: const Duration(seconds: 3),
        );
        final joined = lines.join(' ');
        final match = RegExp(r'PROGRESS=(\d+)').firstMatch(joined);
        if (match != null) {
          final pct = int.tryParse(match.group(1)!) ?? _bootstrapPercent;
          if (pct != _bootstrapPercent) {
            _bootstrapPercent = pct;
            _emitStatus();
          }
          if (pct >= 100) return true;
        }
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 500));
    }
    return false;
  }

  Future<void> stop() async {
    _bootstrapTimer?.cancel();
    _bootstrapTimer = null;
    if (_usingExternalDaemon && _serviceId != null && _controlPort > 0) {
      try {
        await sendControlCommand(
          host: '127.0.0.1',
          port: _controlPort,
          cookieFilePath: _cookieAuthFilePath,
          command: 'DEL_ONION $_serviceId',
          timeout: const Duration(milliseconds: 500),
        );
      } catch (_) {}
    }
    _serviceId = null;
    _localOnionHost = null;
    _localVirtualPort = null;
    final proc = _torProcess;
    _torProcess = null;
    if (proc != null) {
      final dirKey = _activeDataDirPath ?? '';
      final shutdown = () async {
        try {
          proc.kill();
          await proc.exitCode.timeout(const Duration(seconds: 2));
        } catch (_) {}
      }();
      if (dirKey.isNotEmpty) {
        _activeShutdownByDir[dirKey] = shutdown;
      }
      await shutdown;
      if (dirKey.isNotEmpty && _activeShutdownByDir[dirKey] == shutdown) {
        _activeShutdownByDir.remove(dirKey);
      }
    }
    _usingExternalDaemon = false;
    if (_state != TorBootstrapState.stopped) {
      _state = TorBootstrapState.stopped;
      _bootstrapPercent = 0;
      _emitStatus();
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stop();
    if (!_statusController.isClosed) {
      await _statusController.close();
    }
  }
}

class _ForceCloseTorHttpClient extends http.BaseClient {
  final HttpClient _raw;
  final IOClient _delegate;

  _ForceCloseTorHttpClient(this._raw) : _delegate = IOClient(_raw);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _delegate.send(request);

  @override
  void close() {
    _raw.close(force: true);
    _delegate.close();
  }
}
