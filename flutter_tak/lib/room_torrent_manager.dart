import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'browser_save.dart';
import 'chat_logic.dart';
import 'platform_io.dart';

enum RoomTorrentState {
  seeding,
  available,
  downloading,
  paused,
  completed,
  error,
}

class RoomTorrentFileEntry {
  final String relativePath;
  final int size;
  final int offset;
  final String sha256Hex;
  String? diskPath;

  RoomTorrentFileEntry({
    required this.relativePath,
    required this.size,
    required this.offset,
    required this.sha256Hex,
    this.diskPath,
  });

  Map<String, dynamic> toJson() => {
        'path': relativePath,
        'size': size,
        'offset': offset,
        'sha256': sha256Hex,
      };

  factory RoomTorrentFileEntry.fromJson(Map<String, dynamic> json) {
    return RoomTorrentFileEntry(
      relativePath: RoomTorrentManager.sanitizeRelativePath((json['path'] ?? '').toString()),
      size: json['size'] is int ? json['size'] as int : int.tryParse('${json['size'] ?? 0}') ?? 0,
      offset: json['offset'] is int ? json['offset'] as int : int.tryParse('${json['offset'] ?? 0}') ?? 0,
      sha256Hex: (json['sha256'] ?? '').toString(),
    );
  }
}

class _MultiFileWriterPool {
  final String rootDir;
  final Map<String, Object?> handles = {};

  _MultiFileWriterPool(this.rootDir);

  Future<Object?> getHandle(String diskPath) async {
    final existing = handles[diskPath];
    if (existing != null) return existing;
    final opened = await openRandomAccessWriterImpl(diskPath);
    if (opened != null) {
      handles[diskPath] = opened;
    }
    return opened;
  }

  Future<void> releaseHandle(String diskPath) async {
    final h = handles.remove(diskPath);
    if (h != null) {
      await closeRandomAccessWriterImpl(h);
    }
  }

  Future<void> closeAll() async {
    final list = List<Object?>.from(handles.values);
    handles.clear();
    for (final h in list) {
      await closeRandomAccessWriterImpl(h);
    }
  }
}

class RoomTorrent {
  final String torrentId;
  final String fileName;
  final int fileSize;
  final int pieceSize;
  final int totalPieces;
  final String fileSha256;
  final String ownerHandle;
  final String ownerClientId;
  bool createdByMe;
  final List<RoomTorrentFileEntry> files;
  final DateTime createdAt;

  String? localPath;
  Uint8List? inMemorySeedBytes;
  final Map<int, Uint8List> inMemoryReceiveChunks = {};
  final Set<int> completedPieces = {};
  final Set<String> seederClientIds = {};
  RoomTorrentState state;
  String? errorMessage;

  RoomTorrent({
    required this.torrentId,
    required this.fileName,
    required this.fileSize,
    required this.pieceSize,
    required this.totalPieces,
    required this.fileSha256,
    required this.ownerHandle,
    required this.ownerClientId,
    this.createdByMe = false,
    List<RoomTorrentFileEntry>? files,
    this.localPath,
    this.inMemorySeedBytes,
    this.state = RoomTorrentState.available,
    DateTime? createdAt,
  })  : files = List<RoomTorrentFileEntry>.unmodifiable(files ?? const []),
        createdAt = createdAt ?? DateTime.now();

  bool get isFolder => files.isNotEmpty;
  int get fileCount => isFolder ? files.length : 1;

  double get progress {
    if (state == RoomTorrentState.seeding || state == RoomTorrentState.completed) {
      return 1.0;
    }
    if (totalPieces <= 0) return 0.0;
    return (completedPieces.length / totalPieces).clamp(0.0, 1.0);
  }

  String get shortHash =>
      torrentId.length >= 10 ? torrentId.substring(0, 10) : torrentId;

  String buildMagnetUri([List<String>? trackers]) {
    final tr = (trackers != null && trackers.isNotEmpty)
        ? trackers
        : ChatLogic.defaultSwarmTrackers;
    final params = <String>[
      'xt=urn:btih:$torrentId',
      'dn=${Uri.encodeQueryComponent(fileName)}',
      'xl=$fileSize',
      for (final t in tr) 'tr=${Uri.encodeQueryComponent(t)}',
    ];
    return 'magnet:?${params.join('&')}';
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

/// Manages room-scoped file torrents: streaming disk-to-disk piece transfer,
/// multi-seeder swarming over LAN TCP / WebRTC DataChannels, and SHA-256 verification.
class RoomTorrentManager extends ChangeNotifier {
  static const int defaultPieceSize = 65536; // 64 KB raw binary pieces
  static const int autoTorrentThresholdBytes = 0; // Torrent every file & folder regardless of size
  static const int downloadWindowSize = 4;

  final List<RoomTorrent> _torrents = [];
  final Map<String, RoomTorrent> _byId = {};
  final Map<String, Object?> _writerHandles = {};
  final Map<String, Future<void>> _writeChains = {};
  final Map<String, Set<int>> _inFlightPieces = {};
  final Map<String, int> _seederCursor = {};
  final Map<String, Timer> _stallTimers = {};
  final Map<String, DateTime> _lastNotifyAt = {};
  final Map<String, Map<String, dynamic>> _deletedTorrents = {};
  final List<String>? candidateRootsOverride;
  final bool usePersistedPaths;
  final Future<bool> Function(String fileName, Uint8List bytes)? browserSaveOverride;
  bool _disposed = false;

  static const String _localPathsPrefsKey = 'tt_torrent_local_paths_v1';

  static String _roomTorrentsPrefsKey(String roomPin) {
    final hash = sha1.convert(utf8.encode(roomPin)).toString();
    return 'tt_room_torrents_v1_$hash';
  }

  static String _deletedTorrentsPrefsKey(String roomPin) {
    final hash = sha1.convert(utf8.encode(roomPin)).toString();
    return 'tt_room_deleted_torrents_v1_$hash';
  }

  RoomTorrentManager({
    this.candidateRootsOverride,
    bool? usePersistedPaths,
    this.browserSaveOverride,
  }) : usePersistedPaths = usePersistedPaths ?? (candidateRootsOverride == null);

  Future<void> _enqueueWrite(String torrentId, Future<void> Function() task) {
    final prev = _writeChains[torrentId] ?? Future<void>.value();
    final next = prev.then((_) => task()).catchError((_) {});
    _writeChains[torrentId] = next;
    return next;
  }

  String _roomPin = '';
  String _localClientId = '';
  String _myHandle = '';
  Future<bool> Function(Map<String, dynamic> packet)? _sendDirectPacket;
  Future<bool> Function(Map<String, dynamic> packet)? _sendControlPacket;
  void Function(RoomTorrent torrent)? onTorrentAddedFromPeer;
  void Function(String torrentId)? onTorrentDeletedFromRoom;

  List<RoomTorrent> get torrents => List<RoomTorrent>.unmodifiable(_torrents);
  String get roomPin => _roomPin;
  bool get hasBoundSession => _roomPin.isNotEmpty && _localClientId.isNotEmpty;

  /// True only for the device/uploader that originally seeded [torrent].
  bool isOriginalUploader(RoomTorrent torrent) {
    if (torrent.createdByMe) return true;
    return hasBoundSession &&
        torrent.ownerClientId.isNotEmpty &&
        torrent.ownerClientId == _localClientId;
  }

  bool isTorrentDeleted(String torrentId) => _deletedTorrents.containsKey(torrentId);

  int get activeTransferCount => _torrents
      .where((t) =>
          t.state == RoomTorrentState.seeding ||
          t.state == RoomTorrentState.downloading ||
          t.state == RoomTorrentState.available)
      .length;

  RoomTorrent? getById(String torrentId) => _byId[torrentId];

  void bindSession({
    required String roomPin,
    required String localClientId,
    required String myHandle,
    required Future<bool> Function(Map<String, dynamic> packet) sendDirectPacket,
    required Future<bool> Function(Map<String, dynamic> packet) sendControlPacket,
    void Function(RoomTorrent torrent)? onPeerTorrentAdded,
    void Function(String torrentId)? onTorrentDeleted,
  }) {
    if (_roomPin.isNotEmpty && _roomPin != roomPin) {
      unawaited(clearSession());
    }
    _roomPin = roomPin;
    _localClientId = localClientId;
    _myHandle = myHandle;
    _sendDirectPacket = sendDirectPacket;
    _sendControlPacket = sendControlPacket;
    onTorrentAddedFromPeer = onPeerTorrentAdded;
    onTorrentDeletedFromRoom = onTorrentDeleted;
    if (usePersistedPaths && roomPin.isNotEmpty) {
      unawaited(_restoreRoomStateFromPrefs(roomPin));
    }
  }

  Future<Map<String, String>> _loadPersistedLocalPaths() async {
    if (!usePersistedPaths) return const {};
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_localPathsPrefsKey);
      if (raw == null || raw.isEmpty) return const {};
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
      }
    } catch (_) {}
    return const {};
  }

  Future<void> _rememberLocalPath(String torrentId, String? localPath) async {
    if (!usePersistedPaths ||
        torrentId.isEmpty ||
        localPath == null ||
        localPath.trim().isEmpty ||
        localPath.startsWith('web-memory://')) {
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final current = Map<String, String>.from(await _loadPersistedLocalPaths());
      current.remove(torrentId);
      current[torrentId] = localPath.trim();
      while (current.length > 200) {
        current.remove(current.keys.first);
      }
      await prefs.setString(_localPathsPrefsKey, jsonEncode(current));
    } catch (_) {}
  }

  Future<void> _forgetPersistedTorrent(String torrentId, {String? roomPin}) async {
    if (!usePersistedPaths || torrentId.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final current = Map<String, String>.from(await _loadPersistedLocalPaths());
      if (current.remove(torrentId) != null) {
        await prefs.setString(_localPathsPrefsKey, jsonEncode(current));
      }
      if (roomPin != null && roomPin.isNotEmpty) {
        final key = _roomTorrentsPrefsKey(roomPin);
        final raw = prefs.getString(key);
        if (raw != null && raw.isNotEmpty) {
          final decoded = jsonDecode(raw);
          if (decoded is List) {
            final filtered = decoded
                .whereType<Map>()
                .where((m) => (m['torrent_id'] ?? '').toString() != torrentId)
                .toList();
            await prefs.setString(key, jsonEncode(filtered));
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _saveRoomTorrentsToPrefs() async {
    if (!usePersistedPaths || _disposed || _roomPin.isEmpty) return;
    final roomPinSnapshot = _roomPin;
    try {
      final existingEntries = <String, Map<String, dynamic>>{};
      final prefs = await SharedPreferences.getInstance();
      final key = _roomTorrentsPrefsKey(roomPinSnapshot);
      final raw = prefs.getString(key);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              final map = Map<String, dynamic>.from(item);
              final id = (map['torrent_id'] ?? '').toString();
              if (id.isNotEmpty) existingEntries[id] = map;
            }
          }
        }
      }
      for (final t in _torrents) {
        if (t.state != RoomTorrentState.seeding &&
            t.state != RoomTorrentState.completed) {
          continue;
        }
        existingEntries[t.torrentId] = {
          'torrent_id': t.torrentId,
          'file_name': t.fileName,
          'file_size': t.fileSize,
          'piece_size': t.pieceSize,
          'total_pieces': t.totalPieces,
          'file_sha256': t.fileSha256,
          'owner_handle': t.ownerHandle,
          'owner_client_id': t.ownerClientId,
          'created_by_me': t.createdByMe,
          'created_at_ms': t.createdAt.millisecondsSinceEpoch,
          if (t.isFolder) 'files': t.files.map((e) => e.toJson()).toList(),
        };
      }
      final serialized = existingEntries.values.toList();
      if (serialized.length > 50) {
        serialized.removeRange(0, serialized.length - 50);
      }
      await prefs.setString(key, jsonEncode(serialized));
    } catch (_) {}
  }

  Future<void> _saveDeletedTorrentsToPrefs([String? roomPinOverride]) async {
    final targetPin = roomPinOverride ?? _roomPin;
    if (!usePersistedPaths || _disposed || targetPin.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = _deletedTorrentsPrefsKey(targetPin);
      final list = _deletedTorrents.values.toList();
      if (list.length > 200) {
        list.removeRange(0, list.length - 200);
      }
      await prefs.setString(key, jsonEncode(list));
    } catch (_) {}
  }

  Future<void> _restoreRoomStateFromPrefs(String expectedRoomPin) async {
    await _loadDeletedTorrentsFromPrefs(expectedRoomPin);
    await _restoreRoomTorrentsFromPrefs(expectedRoomPin);
  }

  Future<void> _loadDeletedTorrentsFromPrefs(String expectedRoomPin) async {
    if (!usePersistedPaths || kIsWeb || _disposed || expectedRoomPin.isEmpty) {
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_deletedTorrentsPrefsKey(expectedRoomPin));
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      if (_disposed || !hasBoundSession || _roomPin != expectedRoomPin) return;
      for (final item in decoded) {
        if (item is Map) {
          final map = Map<String, dynamic>.from(item);
          final id = (map['torrent_id'] ?? '').toString().trim();
          if (id.isNotEmpty) {
            _deletedTorrents[id] = map;
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _restoreRoomTorrentsFromPrefs(String expectedRoomPin) async {
    if (!usePersistedPaths || kIsWeb || _disposed || expectedRoomPin.isEmpty) {
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_roomTorrentsPrefsKey(expectedRoomPin));
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;

      for (final item in decoded.reversed) {
        if (_disposed || !hasBoundSession || _roomPin != expectedRoomPin) {
          return;
        }
        if (item is! Map) continue;
        final map = Map<String, dynamic>.from(item);
        final torrentId = (map['torrent_id'] ?? '').toString().trim();
        if (torrentId.isEmpty || _byId.containsKey(torrentId)) continue;

        final fileName =
            ChatLogic.sanitizeFileName((map['file_name'] ?? 'file.bin').toString());
        final fileSize = map['file_size'] is int
            ? map['file_size'] as int
            : int.tryParse('${map['file_size'] ?? 0}') ?? 0;
        final pieceSize = map['piece_size'] is int
            ? map['piece_size'] as int
            : int.tryParse('${map['piece_size'] ?? defaultPieceSize}') ??
                defaultPieceSize;
        final totalPieces = map['total_pieces'] is int
            ? map['total_pieces'] as int
            : (fileSize > 0 ? (fileSize / pieceSize).ceil() : 0);
        final fileSha256 = (map['file_sha256'] ?? '').toString();
        final ownerHandle = (map['owner_handle'] ?? _myHandle).toString();
        final ownerClientId =
            (map['owner_client_id'] ?? _localClientId).toString();
        final createdAtMs = map['created_at_ms'] is int
            ? map['created_at_ms'] as int
            : int.tryParse('${map['created_at_ms'] ?? 0}') ?? 0;
        final deletedRec = _deletedTorrents[torrentId];
        if (deletedRec != null) {
          final deletedAtMs = deletedRec['deleted_at_ms'] is int
              ? deletedRec['deleted_at_ms'] as int
              : int.tryParse('${deletedRec['deleted_at_ms'] ?? 0}') ?? 0;
          if (createdAtMs <= deletedAtMs) {
            continue;
          }
        }
        final createdByMe = map['created_by_me'] == true;
        final parsedFiles = <RoomTorrentFileEntry>[];
        final rawFiles = map['files'];
        if (rawFiles is List) {
          for (final entry in rawFiles) {
            if (entry is Map) {
              final parsed =
                  RoomTorrentFileEntry.fromJson(Map<String, dynamic>.from(entry));
              if (parsed.relativePath.isNotEmpty) parsedFiles.add(parsed);
            }
          }
        }
        if (fileSize <= 0 || totalPieces <= 0) continue;

        final candidate = RoomTorrent(
          torrentId: torrentId,
          fileName: fileName,
          fileSize: fileSize,
          pieceSize: pieceSize,
          totalPieces: totalPieces,
          fileSha256: fileSha256,
          ownerHandle: ownerHandle,
          ownerClientId: ownerClientId,
          createdByMe: createdByMe,
          files: parsedFiles,
          state: RoomTorrentState.available,
          createdAt: createdAtMs > 0
              ? DateTime.fromMillisecondsSinceEpoch(createdAtMs)
              : null,
        );

        final verified = await recheckExistingOnDisk(
          candidate,
          notifyAndBroadcast: false,
        );
        if (!verified ||
            _disposed ||
            !hasBoundSession ||
            _roomPin != expectedRoomPin ||
            _byId.containsKey(torrentId)) {
          continue;
        }
        _byId[torrentId] = candidate;
        _torrents.add(candidate);
        notifyListeners();
        unawaited(announceTorrent(candidate));
      }
    } catch (_) {}
  }

  /// Sanitizes a multi-file relative path so peers can never escape the target download folder.
  static String sanitizeRelativePath(String rawPath) {
    final normalized = rawPath.replaceAll('\\', '/');
    final cleanParts = <String>[];
    for (final rawSeg in normalized.split('/')) {
      final trimmed = rawSeg.trim();
      if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') continue;
      final safe = ChatLogic.sanitizeFileName(trimmed);
      if (safe.isNotEmpty && safe != '.' && safe != '..') {
        cleanParts.add(safe);
      }
    }
    return cleanParts.join('/');
  }

  /// Creates and registers a BEP-3 style multi-file folder torrent without loading files into RAM.
  Future<RoomTorrent?> createLocalFolderSeed({
    required String dirPath,
  }) async {
    if (!hasBoundSession || dirPath.trim().isEmpty) return null;
    final scan = await scanDirectoryTreeImpl(dirPath);
    if (scan == null || scan.files.isEmpty) return null;

    final safeFolderName = ChatLogic.sanitizeFileName(scan.folderName);
    final entries = <RoomTorrentFileEntry>[];
    int offsetCursor = 0;
    final manifestBuffer = StringBuffer();

    for (final f in scan.files) {
      final rel = sanitizeRelativePath(f.relativePath);
      if (rel.isEmpty) continue;
      entries.add(RoomTorrentFileEntry(
        relativePath: rel,
        size: f.size,
        offset: offsetCursor,
        sha256Hex: f.sha256Hex,
        diskPath: f.fullPath,
      ));
      manifestBuffer.write('$rel:${f.size}:${f.sha256Hex};');
      offsetCursor += f.size;
    }

    if (entries.isEmpty || offsetCursor <= 0) return null;

    final manifestHash = sha256.convert(utf8.encode(manifestBuffer.toString())).toString();
    final torrentId = sha1
        .convert(utf8.encode('tt_folder_v1:$_roomPin:$manifestHash:$safeFolderName:$offsetCursor'))
        .toString();

    final prevDeleted = _deletedTorrents.remove(torrentId);
    if (prevDeleted != null) {
      unawaited(_saveDeletedTorrentsToPrefs());
    }
    final prevDeletedAtMs = prevDeleted == null
        ? 0
        : (prevDeleted['deleted_at_ms'] is int
            ? prevDeleted['deleted_at_ms'] as int
            : int.tryParse('${prevDeleted['deleted_at_ms'] ?? 0}') ?? 0);

    final existing = _byId[torrentId];
    if (existing != null) {
      existing.createdByMe = true;
      existing.localPath = dirPath;
      existing.state = RoomTorrentState.seeding;
      existing.seederClientIds.add(_localClientId);
      notifyListeners();
      unawaited(_rememberLocalPath(torrentId, dirPath));
      unawaited(_saveRoomTorrentsToPrefs());
      unawaited(announceTorrent(existing));
      return existing;
    }

    final totalPieces = (offsetCursor / defaultPieceSize).ceil();
    final createdAt = DateTime.fromMillisecondsSinceEpoch(
      max(DateTime.now().millisecondsSinceEpoch, prevDeletedAtMs + 1),
    );
    final torrent = RoomTorrent(
      torrentId: torrentId,
      fileName: safeFolderName,
      fileSize: offsetCursor,
      pieceSize: defaultPieceSize,
      totalPieces: totalPieces,
      fileSha256: manifestHash,
      ownerHandle: _myHandle,
      ownerClientId: _localClientId,
      createdByMe: true,
      files: entries,
      localPath: dirPath,
      state: RoomTorrentState.seeding,
      createdAt: createdAt,
    );
    torrent.seederClientIds.add(_localClientId);
    for (int i = 0; i < totalPieces; i++) {
      torrent.completedPieces.add(i);
    }

    _byId[torrentId] = torrent;
    _torrents.insert(0, torrent);
    notifyListeners();
    unawaited(_rememberLocalPath(torrentId, dirPath));
    unawaited(_saveRoomTorrentsToPrefs());
    await announceTorrent(torrent);
    return torrent;
  }

  /// Creates and registers a local file torrent without loading huge files into RAM,
  /// then announces its magnet metadata to the room swarm.
  Future<RoomTorrent?> createLocalSeed({
    required String fileName,
    int? fileSize,
    String? filePath,
    Uint8List? bytes,
  }) async {
    if (!hasBoundSession) return null;
    final safeName = ChatLogic.sanitizeFileName(fileName);
    int resolvedSize = fileSize ?? 0;
    if (resolvedSize <= 0 && filePath != null && filePath.isNotEmpty) {
      resolvedSize = await getFileSizeImpl(filePath);
    }
    if (resolvedSize <= 0 && bytes != null) {
      resolvedSize = bytes.length;
    }
    if (resolvedSize <= 0) return null;

    String digestHex = '';
    if (filePath != null && filePath.isNotEmpty) {
      digestHex = await computeFileSha256Impl(filePath);
    }
    if (digestHex.isEmpty && bytes != null) {
      digestHex = sha256.convert(bytes).toString();
    }
    if (digestHex.isEmpty) return null;

    final torrentId = sha1
        .convert(utf8.encode('tt_torrent_v1:$_roomPin:$digestHex:$safeName:$resolvedSize'))
        .toString();

    final prevDeleted = _deletedTorrents.remove(torrentId);
    if (prevDeleted != null) {
      unawaited(_saveDeletedTorrentsToPrefs());
    }
    final prevDeletedAtMs = prevDeleted == null
        ? 0
        : (prevDeleted['deleted_at_ms'] is int
            ? prevDeleted['deleted_at_ms'] as int
            : int.tryParse('${prevDeleted['deleted_at_ms'] ?? 0}') ?? 0);

    final existing = _byId[torrentId];
    if (existing != null) {
      existing.createdByMe = true;
      existing.localPath = filePath ?? existing.localPath;
      existing.inMemorySeedBytes = bytes ?? existing.inMemorySeedBytes;
      existing.state = RoomTorrentState.seeding;
      existing.seederClientIds.add(_localClientId);
      notifyListeners();
      unawaited(_rememberLocalPath(torrentId, existing.localPath));
      unawaited(_saveRoomTorrentsToPrefs());
      unawaited(announceTorrent(existing));
      return existing;
    }

    final totalPieces = (resolvedSize / defaultPieceSize).ceil();
    final createdAt = DateTime.fromMillisecondsSinceEpoch(
      max(DateTime.now().millisecondsSinceEpoch, prevDeletedAtMs + 1),
    );
    final torrent = RoomTorrent(
      torrentId: torrentId,
      fileName: safeName,
      fileSize: resolvedSize,
      pieceSize: defaultPieceSize,
      totalPieces: totalPieces,
      fileSha256: digestHex,
      ownerHandle: _myHandle,
      ownerClientId: _localClientId,
      createdByMe: true,
      localPath: filePath,
      inMemorySeedBytes: bytes,
      state: RoomTorrentState.seeding,
      createdAt: createdAt,
    );
    torrent.seederClientIds.add(_localClientId);
    for (int i = 0; i < totalPieces; i++) {
      torrent.completedPieces.add(i);
    }

    _byId[torrentId] = torrent;
    _torrents.insert(0, torrent);
    notifyListeners();
    unawaited(_rememberLocalPath(torrentId, filePath));
    unawaited(_saveRoomTorrentsToPrefs());
    await announceTorrent(torrent);
    return torrent;
  }

  Future<void> announceTorrent(RoomTorrent torrent) async {
    if (!hasBoundSession || _sendControlPacket == null) return;
    await _sendControlPacket!({
      'type': '_torrent_announce',
      'torrent_id': torrent.torrentId,
      'file_name': torrent.fileName,
      'file_size': torrent.fileSize,
      'piece_size': torrent.pieceSize,
      'total_pieces': torrent.totalPieces,
      'file_sha256': torrent.fileSha256,
      'owner_handle': torrent.ownerHandle,
      'owner_client_id': torrent.ownerClientId,
      'created_at_ms': torrent.createdAt.millisecondsSinceEpoch,
      if (torrent.isFolder) 'files': torrent.files.map((e) => e.toJson()).toList(),
      'is_seeding': torrent.state == RoomTorrentState.seeding ||
          torrent.state == RoomTorrentState.completed,
      'client_id': _localClientId,
    });
  }

  void broadcastLoadedTorrents() {
    for (final t in _torrents) {
      if (t.state == RoomTorrentState.seeding || t.state == RoomTorrentState.completed) {
        unawaited(announceTorrent(t));
      }
    }
    if (hasBoundSession && _sendControlPacket != null && _deletedTorrents.isNotEmpty) {
      for (final rec in _deletedTorrents.values) {
        unawaited(_sendControlPacket!({
          'type': '_torrent_delete',
          'torrent_id': rec['torrent_id'],
          'owner_client_id': rec['owner_client_id'] ?? '',
          'deleted_at_ms': rec['deleted_at_ms'] ?? 0,
          'client_id': _localClientId,
        }));
      }
    }
  }

  Future<bool> recheckExistingOnDisk(
    RoomTorrent torrent, {
    String? targetPathOverride,
    bool notifyAndBroadcast = true,
  }) async {
    if (!hasBoundSession || torrent.fileSize <= 0 || torrent.totalPieces <= 0) {
      return false;
    }

    String? rememberedPath;
    if ((targetPathOverride == null || targetPathOverride.trim().isEmpty) &&
        usePersistedPaths) {
      final persisted = await _loadPersistedLocalPaths();
      final candidate = persisted[torrent.torrentId]?.trim();
      if (candidate != null && candidate.isNotEmpty) {
        rememberedPath = candidate;
      }
    }

    final candidates = <String>[
      if (targetPathOverride != null && targetPathOverride.trim().isNotEmpty)
        targetPathOverride.trim(),
      if (rememberedPath != null) rememberedPath,
      ...?(candidateRootsOverride),
    ];
    if (candidateRootsOverride == null &&
        (targetPathOverride == null || targetPathOverride.trim().isEmpty)) {
      for (final root in await getCandidateDownloadRootsImpl()) {
        if (!candidates.contains(root)) {
          candidates.add(root);
        }
      }
    }

    if (torrent.isFolder) {
      final exactRoots = <String>{
        if (targetPathOverride != null && targetPathOverride.trim().isNotEmpty)
          targetPathOverride.trim(),
        if (rememberedPath != null) rememberedPath,
      };
      for (final rootCandidate in candidates) {
        final sep = rootCandidate.contains('\\') ? '\\' : '/';
        final candidateDirs = <String>[
          if (exactRoots.contains(rootCandidate))
            rootCandidate
          else ...[
            '$rootCandidate$sep${torrent.fileName}',
            if (rootCandidate.endsWith(torrent.fileName)) rootCandidate,
          ],
        ];
        for (final dirRoot in candidateDirs) {
          if (dirRoot.startsWith('web-memory://')) continue;
          final dSep = dirRoot.contains('\\') ? '\\' : '/';
          bool allMatched = true;
          final resolvedPaths = <String>[];
          for (final entry in torrent.files) {
            final safeRel = sanitizeRelativePath(entry.relativePath);
            if (safeRel.isEmpty) {
              allMatched = false;
              break;
            }
            final fPath = '$dirRoot$dSep${safeRel.replaceAll('/', dSep)}';
            if (!await fileExistsImpl(fPath)) {
              allMatched = false;
              break;
            }
            if (entry.size > 0) {
              final actualSize = await getFileSizeImpl(fPath);
              if (actualSize != entry.size) {
                allMatched = false;
                break;
              }
              if (entry.sha256Hex.isNotEmpty) {
                final actualHash = await computeFileSha256Impl(fPath);
                if (actualHash != entry.sha256Hex) {
                  allMatched = false;
                  break;
                }
              }
            }
            resolvedPaths.add(fPath);
          }
          if (allMatched && resolvedPaths.length == torrent.files.length) {
            torrent.localPath = dirRoot;
            for (int i = 0; i < torrent.files.length; i++) {
              torrent.files[i].diskPath = resolvedPaths[i];
            }
            return _markVerifiedCompleteAndSeed(
              torrent,
              notifyAndBroadcast: notifyAndBroadcast,
            );
          }
        }
      }
      return false;
    }

    final exactFiles = <String>{
      if (targetPathOverride != null && targetPathOverride.trim().isNotEmpty)
        targetPathOverride.trim(),
      if (rememberedPath != null) rememberedPath,
    };
    for (final candidate in candidates) {
      if (candidate.startsWith('web-memory://')) continue;
      final sep = candidate.contains('\\') ? '\\' : '/';
      final candidatePaths = <String>[
        if (exactFiles.contains(candidate))
          candidate
        else
          '$candidate$sep${torrent.fileName}',
      ];
      for (final filePath in candidatePaths) {
        if (!await fileExistsImpl(filePath)) continue;
        final actualSize = await getFileSizeImpl(filePath);
        if (actualSize != torrent.fileSize) continue;
        if (torrent.fileSha256.isNotEmpty) {
          final actualHash = await computeFileSha256Impl(filePath);
          if (actualHash != torrent.fileSha256) continue;
        }
        torrent.localPath = filePath;
        return _markVerifiedCompleteAndSeed(
          torrent,
          notifyAndBroadcast: notifyAndBroadcast,
        );
      }
    }
    return false;
  }

  Future<bool> _markVerifiedCompleteAndSeed(
    RoomTorrent torrent, {
    bool notifyAndBroadcast = true,
  }) async {
    for (int i = 0; i < torrent.totalPieces; i++) {
      torrent.completedPieces.add(i);
    }
    torrent.errorMessage = null;
    torrent.state = RoomTorrentState.completed;
    torrent.seederClientIds.add(_localClientId);
    unawaited(_rememberLocalPath(torrent.torrentId, torrent.localPath));
    if (notifyAndBroadcast) {
      notifyListeners();
      unawaited(_saveRoomTorrentsToPrefs());
      if (hasBoundSession && _sendControlPacket != null) {
        await _sendControlPacket!({
          'type': '_torrent_have',
          'torrent_id': torrent.torrentId,
          'is_seeding': true,
          'client_id': _localClientId,
        });
      }
    }
    return true;
  }

  Future<void> startDownload(String torrentId, {String? targetPathOverride}) async {
    final torrent = _byId[torrentId];
    if (torrent == null || !hasBoundSession) return;
    if (torrent.state == RoomTorrentState.seeding ||
        torrent.state == RoomTorrentState.completed) {
      return;
    }

    // Standard BitTorrent recheck: verify whether complete file/folder already exists before allocating or pulling.
    if (await recheckExistingOnDisk(torrent, targetPathOverride: targetPathOverride)) {
      return;
    }

    if (torrent.isFolder) {
      if (torrent.localPath == null || torrent.localPath!.isEmpty) {
        final rootDir = await createDownloadFolderRootImpl(
          torrent.fileName,
          rootOverride: targetPathOverride,
        );
        if (rootDir.isEmpty) {
          torrent.state = RoomTorrentState.error;
          torrent.errorMessage = 'Could not create target folder';
          notifyListeners();
          return;
        }
        torrent.localPath = rootDir;
        if (!rootDir.startsWith('web-memory://')) {
          final sep = rootDir.contains('\\') ? '\\' : '/';
          for (final entry in torrent.files) {
            final safeRel = sanitizeRelativePath(entry.relativePath);
            entry.diskPath = '$rootDir$sep${safeRel.replaceAll('/', sep)}';
            if (entry.size == 0) {
              await createEmptyFileImpl(entry.diskPath!);
            }
          }
          _writerHandles[torrentId] = _MultiFileWriterPool(rootDir);
        }
      } else if (!_writerHandles.containsKey(torrentId) &&
          !torrent.localPath!.startsWith('web-memory://')) {
        torrent.completedPieces.clear();
        _writerHandles[torrentId] = _MultiFileWriterPool(torrent.localPath!);
      }
    } else if (torrent.localPath == null || torrent.localPath!.isEmpty) {
      final targetPath = (targetPathOverride != null && targetPathOverride.isNotEmpty)
          ? targetPathOverride
          : await createDownloadTargetFileImpl(torrent.fileName);
      if (targetPath.isEmpty) {
        torrent.state = RoomTorrentState.error;
        torrent.errorMessage = 'Could not allocate output file';
        notifyListeners();
        return;
      }
      torrent.localPath = targetPath;
      if (!targetPath.startsWith('web-memory://')) {
        final writer = await openRandomAccessWriterImpl(targetPath);
        if (writer != null) {
          _writerHandles[torrentId] = writer;
        }
      }
    } else if (!_writerHandles.containsKey(torrentId) &&
        !torrent.localPath!.startsWith('web-memory://')) {
      torrent.completedPieces.clear();
      final writer = await openRandomAccessWriterImpl(torrent.localPath!);
      if (writer != null) {
        _writerHandles[torrentId] = writer;
      }
    }

    torrent.errorMessage = null;
    torrent.state = RoomTorrentState.downloading;
    notifyListeners();
    await _requestNextWindow(torrent);
  }

  void pauseDownload(String torrentId) {
    final torrent = _byId[torrentId];
    if (torrent == null || torrent.state != RoomTorrentState.downloading) return;
    _stallTimers.remove(torrentId)?.cancel();
    _inFlightPieces.remove(torrentId);
    torrent.state = RoomTorrentState.paused;
    notifyListeners();
  }

  Future<void> _removeLocalOnly(String torrentId) async {
    _stallTimers.remove(torrentId)?.cancel();
    _inFlightPieces.remove(torrentId);
    final handle = _writerHandles.remove(torrentId);
    if (handle is _MultiFileWriterPool) {
      await handle.closeAll();
    } else if (handle != null) {
      await closeRandomAccessWriterImpl(handle);
    }
    final removed = _byId.remove(torrentId);
    if (removed != null) {
      _torrents.remove(removed);
      removed.inMemoryReceiveChunks.clear();
      notifyListeners();
    }
    await _forgetPersistedTorrent(torrentId, roomPin: _roomPin);
  }

  Future<void> removeTorrent(String torrentId) async {
    await _removeLocalOnly(torrentId);
  }

  /// Deletes [torrentId] for the entire room (uploader only), removing it locally
  /// and broadcasting `_torrent_delete` + storing a room tombstone so peers purge it.
  Future<bool> deleteTorrentForRoom(String torrentId) async {
    final torrent = _byId[torrentId];
    if (torrent == null || !hasBoundSession || !isOriginalUploader(torrent)) {
      return false;
    }
    final deletedAtMs = max(
      DateTime.now().millisecondsSinceEpoch,
      torrent.createdAt.millisecondsSinceEpoch + 1,
    );
    _deletedTorrents[torrentId] = {
      'torrent_id': torrentId,
      'owner_client_id': torrent.ownerClientId,
      'deleted_at_ms': deletedAtMs,
    };
    await _saveDeletedTorrentsToPrefs();
    await _removeLocalOnly(torrentId);
    onTorrentDeletedFromRoom?.call(torrentId);

    if (_sendControlPacket != null) {
      await _sendControlPacket!({
        'type': '_torrent_delete',
        'torrent_id': torrentId,
        'owner_client_id': torrent.ownerClientId,
        'deleted_at_ms': deletedAtMs,
        'client_id': _localClientId,
      });
    }
    return true;
  }

  Future<void> _requestNextWindow(RoomTorrent torrent) async {
    if (!hasBoundSession ||
        _sendControlPacket == null ||
        torrent.state != RoomTorrentState.downloading) {
      return;
    }

    if (torrent.completedPieces.length >= torrent.totalPieces) {
      await _finalizeDownload(torrent);
      return;
    }

    final candidates = torrent.seederClientIds
        .where((id) => id != _localClientId)
        .toList();
    if (candidates.isEmpty && torrent.ownerClientId != _localClientId) {
      candidates.add(torrent.ownerClientId);
    }
    if (candidates.isEmpty) {
      _armStallTimer(torrent);
      return;
    }

    final inFlight = _inFlightPieces.putIfAbsent(torrent.torrentId, () => {});
    if (inFlight.length >= downloadWindowSize) {
      _armStallTimer(torrent);
      return;
    }

    int? nextIdx;
    for (int i = 0; i < torrent.totalPieces; i++) {
      if (!torrent.completedPieces.contains(i) && !inFlight.contains(i)) {
        nextIdx = i;
        break;
      }
    }
    if (nextIdx == null) {
      _armStallTimer(torrent);
      return;
    }

    int batchCount = 0;
    for (int idx = nextIdx; idx < torrent.totalPieces && batchCount < downloadWindowSize - inFlight.length; idx++) {
      if (torrent.completedPieces.contains(idx) || inFlight.contains(idx)) break;
      inFlight.add(idx);
      batchCount++;
    }

    final cursor = _seederCursor[torrent.torrentId] ?? 0;
    final chosenSeeder = candidates[cursor % candidates.length];
    _seederCursor[torrent.torrentId] = cursor + 1;

    _armStallTimer(torrent);
    await _sendControlPacket!({
      'type': '_torrent_req',
      'torrent_id': torrent.torrentId,
      'target_id': chosenSeeder,
      'start_idx': nextIdx,
      'count': batchCount,
      'client_id': _localClientId,
    });
  }

  void _armStallTimer(RoomTorrent torrent) {
    _stallTimers.remove(torrent.torrentId)?.cancel();
    if (torrent.state != RoomTorrentState.downloading) return;
    _stallTimers[torrent.torrentId] = Timer(const Duration(seconds: 4), () {
      if (torrent.state != RoomTorrentState.downloading) return;
      _inFlightPieces.remove(torrent.torrentId);
      unawaited(_requestNextWindow(torrent));
    });
  }

  Future<bool> handleIncomingPacket(Map<String, dynamic> packet) async {
    final type = (packet['type'] ?? '').toString();
    if (!type.startsWith('_torrent_')) return false;
    final senderId = (packet['client_id'] ?? '').toString();
    if (senderId.isNotEmpty && senderId == _localClientId) return true;

    final targetId = (packet['target_id'] ?? '').toString();
    if (targetId.isNotEmpty && targetId != _localClientId) return true;

    final torrentId = (packet['torrent_id'] ?? '').toString().trim();
    if (torrentId.isEmpty) return true;

    if (type == '_torrent_delete') {
      final packetOwnerClientId = (packet['owner_client_id'] ?? '').toString();
      final deletedAtMs = packet['deleted_at_ms'] is int
          ? packet['deleted_at_ms'] as int
          : int.tryParse('${packet['deleted_at_ms'] ?? 0}') ?? 0;
      final existing = _byId[torrentId];
      if (existing != null) {
        final owner = existing.ownerClientId;
        final matchesOwner = owner.isEmpty ||
            senderId == owner ||
            (packetOwnerClientId.isNotEmpty && packetOwnerClientId == owner);
        if (!matchesOwner) return true;
      }

      final effectiveDeletedAtMs = deletedAtMs > 0
          ? deletedAtMs
          : DateTime.now().millisecondsSinceEpoch;
      final prevDeleted = _deletedTorrents[torrentId];
      final prevAt = prevDeleted == null
          ? 0
          : (prevDeleted['deleted_at_ms'] is int
              ? prevDeleted['deleted_at_ms'] as int
              : int.tryParse('${prevDeleted['deleted_at_ms'] ?? 0}') ?? 0);
      if (prevDeleted == null || effectiveDeletedAtMs > prevAt) {
        _deletedTorrents[torrentId] = {
          'torrent_id': torrentId,
          'owner_client_id': packetOwnerClientId.isNotEmpty
              ? packetOwnerClientId
              : (existing?.ownerClientId ?? senderId),
          'deleted_at_ms': effectiveDeletedAtMs,
        };
        await _saveDeletedTorrentsToPrefs();
      }
      if (existing != null) {
        await _removeLocalOnly(torrentId);
      } else {
        await _forgetPersistedTorrent(torrentId, roomPin: _roomPin);
      }
      onTorrentDeletedFromRoom?.call(torrentId);
      return true;
    }

    if (type == '_torrent_announce') {
      final ownerClientId = (packet['owner_client_id'] ?? senderId).toString();
      final createdAtMs = packet['created_at_ms'] is int
          ? packet['created_at_ms'] as int
          : int.tryParse('${packet['created_at_ms'] ?? 0}') ?? 0;
      final deletedRec = _deletedTorrents[torrentId];
      if (deletedRec != null) {
        final deletedAtMs = deletedRec['deleted_at_ms'] is int
            ? deletedRec['deleted_at_ms'] as int
            : int.tryParse('${deletedRec['deleted_at_ms'] ?? 0}') ?? 0;
        final deletedOwner = (deletedRec['owner_client_id'] ?? '').toString();
        final isNewerReseedFromOwner = createdAtMs > 0 &&
            createdAtMs > deletedAtMs &&
            (deletedOwner.isEmpty ||
                ownerClientId == deletedOwner ||
                senderId == deletedOwner);
        if (isNewerReseedFromOwner) {
          _deletedTorrents.remove(torrentId);
          unawaited(_saveDeletedTorrentsToPrefs());
        } else {
          if (_sendControlPacket != null && senderId.isNotEmpty) {
            unawaited(_sendControlPacket!({
              'type': '_torrent_delete',
              'torrent_id': torrentId,
              'target_id': senderId,
              'owner_client_id': deletedOwner,
              'deleted_at_ms': deletedAtMs,
              'client_id': _localClientId,
            }));
          }
          return true;
        }
      }

      final isSeeding = packet['is_seeding'] == true;
      final existing = _byId[torrentId];
      if (existing != null) {
        if (isSeeding && senderId.isNotEmpty) {
          existing.seederClientIds.add(senderId);
          notifyListeners();
        }
        return true;
      }

      final fileName = ChatLogic.sanitizeFileName((packet['file_name'] ?? 'file.bin').toString());
      final fileSize = packet['file_size'] is int
          ? packet['file_size'] as int
          : int.tryParse('${packet['file_size'] ?? 0}') ?? 0;
      final pieceSize = packet['piece_size'] is int
          ? packet['piece_size'] as int
          : int.tryParse('${packet['piece_size'] ?? defaultPieceSize}') ?? defaultPieceSize;
      final totalPieces = packet['total_pieces'] is int
          ? packet['total_pieces'] as int
          : (fileSize > 0 ? (fileSize / pieceSize).ceil() : 0);
      final fileSha256 = (packet['file_sha256'] ?? '').toString();
      final ownerHandle = (packet['owner_handle'] ?? 'Peer').toString();
      final rawFiles = packet['files'];
      final parsedFiles = <RoomTorrentFileEntry>[];
      if (rawFiles is List) {
        for (final item in rawFiles) {
          if (item is Map) {
            final entry = RoomTorrentFileEntry.fromJson(Map<String, dynamic>.from(item));
            if (entry.relativePath.isNotEmpty) {
              parsedFiles.add(entry);
            }
          }
        }
      }
      if (fileSize <= 0 || totalPieces <= 0) return true;

      final added = RoomTorrent(
        torrentId: torrentId,
        fileName: fileName,
        fileSize: fileSize,
        pieceSize: pieceSize,
        totalPieces: totalPieces,
        fileSha256: fileSha256,
        ownerHandle: ownerHandle,
        ownerClientId: ownerClientId,
        files: parsedFiles,
        state: RoomTorrentState.available,
        createdAt: createdAtMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(createdAtMs)
            : null,
      );
      if (isSeeding && senderId.isNotEmpty) {
        added.seederClientIds.add(senderId);
      } else if (ownerClientId.isNotEmpty) {
        added.seederClientIds.add(ownerClientId);
      }

      _byId[torrentId] = added;
      _torrents.insert(0, added);
      notifyListeners();
      await recheckExistingOnDisk(added);
      onTorrentAddedFromPeer?.call(added);
      return true;
    }

    if (type == '_torrent_have') {
      final deletedRec = _deletedTorrents[torrentId];
      if (deletedRec != null) {
        if (_sendControlPacket != null && senderId.isNotEmpty) {
          unawaited(_sendControlPacket!({
            'type': '_torrent_delete',
            'torrent_id': torrentId,
            'target_id': senderId,
            'owner_client_id': deletedRec['owner_client_id'] ?? '',
            'deleted_at_ms': deletedRec['deleted_at_ms'] ?? 0,
            'client_id': _localClientId,
          }));
        }
        return true;
      }
      final torrent = _byId[torrentId];
      if (torrent != null && senderId.isNotEmpty) {
        final added = torrent.seederClientIds.add(senderId);
        if (added) notifyListeners();
      }
      return true;
    }

    if (type == '_torrent_req') {
      final torrent = _byId[torrentId];
      if (torrent == null || _sendDirectPacket == null) return true;
      final canServe = torrent.state == RoomTorrentState.seeding ||
          torrent.state == RoomTorrentState.completed;
      if (!canServe) return true;

      final startIdx = packet['start_idx'] is int
          ? packet['start_idx'] as int
          : int.tryParse('${packet['start_idx'] ?? 0}') ?? 0;
      final count = (packet['count'] is int
              ? packet['count'] as int
              : int.tryParse('${packet['count'] ?? 1}') ?? 1)
          .clamp(1, 8);

      for (int idx = startIdx; idx < min(torrent.totalPieces, startIdx + count); idx++) {
        final slice = await _readPieceSlice(torrent, idx);
        if (slice == null) break;
        await _sendDirectPacket!({
          'type': '_torrent_piece',
          'torrent_id': torrentId,
          'target_id': senderId,
          'piece_idx': idx,
          'total_pieces': torrent.totalPieces,
          'file_bytes': slice,
          'client_id': _localClientId,
        });
      }
      return true;
    }

    if (type == '_torrent_piece') {
      final torrent = _byId[torrentId];
      if (torrent == null || torrent.state != RoomTorrentState.downloading) {
        return true;
      }

      final pieceIdx = packet['piece_idx'] is int
          ? packet['piece_idx'] as int
          : int.tryParse('${packet['piece_idx'] ?? -1}') ?? -1;
      if (pieceIdx < 0 || pieceIdx >= torrent.totalPieces) return true;

      final rawBytes = packet['file_bytes'];
      final Uint8List? sliceBytes = rawBytes is Uint8List
          ? rawBytes
          : (rawBytes is List ? Uint8List.fromList(rawBytes.cast<int>()) : null);
      if (sliceBytes == null) return true;

      // Serialize only the disk write per torrent so fast LAN TCP bursts never overlap RandomAccessFile async I/O
      // while never holding the write lock across subsequent _requestNextWindow() calls.
      bool wroteOk = true;
      await _enqueueWrite(torrentId, () async {
        if (torrent.state != RoomTorrentState.downloading) return;
        final offset = pieceIdx * torrent.pieceSize;
        final writer = _writerHandles[torrentId];
        if (torrent.isFolder && writer is _MultiFileWriterPool) {
          wroteOk = await _writeMultiFilePiece(torrent, writer, pieceIdx, offset, sliceBytes);
        } else if (writer != null) {
          wroteOk = await writeRandomAccessSliceImpl(writer, offset, sliceBytes);
        } else {
          torrent.inMemoryReceiveChunks[pieceIdx] = sliceBytes;
        }
      });

      if (!wroteOk) {
        torrent.state = RoomTorrentState.error;
        torrent.errorMessage = 'Disk write failed';
        notifyListeners();
        return true;
      }
      if (torrent.state != RoomTorrentState.downloading) return true;

      torrent.completedPieces.add(pieceIdx);
      _inFlightPieces[torrentId]?.remove(pieceIdx);

      if (torrent.completedPieces.length >= torrent.totalPieces) {
        await _enqueueWrite(torrentId, () => _finalizeDownload(torrent));
        return true;
      }

      final now = DateTime.now();
      final last = _lastNotifyAt[torrentId];
      if (last == null || now.difference(last).inMilliseconds >= 120) {
        _lastNotifyAt[torrentId] = now;
        notifyListeners();
      }

      final remainingInFlight = _inFlightPieces[torrentId]?.length ?? 0;
      if (remainingInFlight == 0) {
        await _requestNextWindow(torrent);
      } else {
        _armStallTimer(torrent);
      }
      return true;
    }

    return true;
  }

  Future<bool> _writeMultiFilePiece(
    RoomTorrent torrent,
    _MultiFileWriterPool pool,
    int pieceIdx,
    int pieceOffset,
    Uint8List sliceBytes,
  ) async {
    final pieceEnd = pieceOffset + sliceBytes.length;
    for (final entry in torrent.files) {
      if (entry.size <= 0 || entry.diskPath == null) continue;
      final fileStart = entry.offset;
      final fileEnd = entry.offset + entry.size;
      if (fileEnd <= pieceOffset || fileStart >= pieceEnd) continue;

      final overlapStart = max(pieceOffset, fileStart);
      final overlapEnd = min(pieceEnd, fileEnd);
      final len = overlapEnd - overlapStart;
      if (len <= 0) continue;

      final handle = await pool.getHandle(entry.diskPath!);
      if (handle == null) return false;

      final localOffset = overlapStart - fileStart;
      final srcOffset = overlapStart - pieceOffset;
      final sub = Uint8List.sublistView(sliceBytes, srcOffset, srcOffset + len);
      final ok = await writeRandomAccessSliceImpl(handle, localOffset, sub);
      if (!ok) return false;

      // Once every piece covering this file has arrived, release its descriptor cleanly.
      final firstPiece = fileStart ~/ torrent.pieceSize;
      final lastPiece = (fileEnd - 1) ~/ torrent.pieceSize;
      bool allPiecesForFileDone = true;
      for (int p = firstPiece; p <= lastPiece; p++) {
        if (p != pieceIdx && !torrent.completedPieces.contains(p)) {
          allPiecesForFileDone = false;
          break;
        }
      }
      if (allPiecesForFileDone) {
        await pool.releaseHandle(entry.diskPath!);
      }
    }
    return true;
  }

  Future<Uint8List?> _readPieceSlice(RoomTorrent torrent, int pieceIdx) async {
    final offset = pieceIdx * torrent.pieceSize;
    if (torrent.isFolder) {
      final pieceLen = min(torrent.pieceSize, torrent.fileSize - offset);
      if (pieceLen <= 0) return null;
      final pieceEnd = offset + pieceLen;
      final builder = BytesBuilder(copy: false);
      for (final entry in torrent.files) {
        if (entry.size <= 0 || entry.diskPath == null) continue;
        final fileStart = entry.offset;
        final fileEnd = entry.offset + entry.size;
        if (fileEnd <= offset || fileStart >= pieceEnd) continue;

        final overlapStart = max(offset, fileStart);
        final overlapEnd = min(pieceEnd, fileEnd);
        final take = overlapEnd - overlapStart;
        if (take <= 0) continue;
        final slice = await readFileSliceImpl(entry.diskPath!, overlapStart - fileStart, take);
        if (slice == null || slice.length != take) return null;
        builder.add(slice);
      }
      return builder.takeBytes();
    }

    if (torrent.localPath != null &&
        torrent.localPath!.isNotEmpty &&
        !torrent.localPath!.startsWith('web-memory://')) {
      final slice = await readFileSliceImpl(torrent.localPath!, offset, torrent.pieceSize);
      if (slice != null) return slice;
    }
    final mem = torrent.inMemorySeedBytes;
    if (mem != null && offset < mem.length) {
      final end = min(offset + torrent.pieceSize, mem.length);
      return Uint8List.sublistView(mem, offset, end);
    }
    return null;
  }

  Future<void> _finalizeDownload(RoomTorrent torrent) async {
    _stallTimers.remove(torrent.torrentId)?.cancel();
    _inFlightPieces.remove(torrent.torrentId);

    final handle = _writerHandles.remove(torrent.torrentId);
    if (handle is _MultiFileWriterPool) {
      await handle.closeAll();
    } else if (handle != null) {
      await closeRandomAccessWriterImpl(handle);
    }

    if (torrent.isFolder) {
      if (torrent.localPath != null && !torrent.localPath!.startsWith('web-memory://')) {
        for (final entry in torrent.files) {
          if (entry.size <= 0 || entry.diskPath == null || entry.sha256Hex.isEmpty) continue;
          final actual = await computeFileSha256Impl(entry.diskPath!);
          if (actual != entry.sha256Hex) {
            torrent.state = RoomTorrentState.error;
            torrent.errorMessage = 'SHA-256 mismatch: ${entry.relativePath}';
            notifyListeners();
            return;
          }
        }
      } else if (torrent.inMemoryReceiveChunks.isNotEmpty) {
        final fullBytes = _assembleReceiveChunks(torrent);
        for (final entry in torrent.files) {
          if (entry.size <= 0 || entry.sha256Hex.isEmpty) continue;
          if (entry.offset < 0 || entry.offset + entry.size > fullBytes.length) {
            torrent.state = RoomTorrentState.error;
            torrent.errorMessage = 'Size mismatch: ${entry.relativePath}';
            notifyListeners();
            return;
          }
          final slice = Uint8List.sublistView(fullBytes, entry.offset, entry.offset + entry.size);
          final actual = sha256.convert(slice).toString();
          if (actual != entry.sha256Hex) {
            torrent.state = RoomTorrentState.error;
            torrent.errorMessage = 'SHA-256 mismatch: ${entry.relativePath}';
            notifyListeners();
            return;
          }
        }
        torrent.inMemorySeedBytes = fullBytes;
        torrent.inMemoryReceiveChunks.clear();
        torrent.localPath ??= 'web-memory://${torrent.fileName}';
        await _triggerBrowserSaveForTorrent(torrent);
      }
    } else if (torrent.localPath != null && !torrent.localPath!.startsWith('web-memory://')) {
      final actualHash = await computeFileSha256Impl(torrent.localPath!);
      if (torrent.fileSha256.isNotEmpty &&
          actualHash.isNotEmpty &&
          actualHash != torrent.fileSha256) {
        torrent.state = RoomTorrentState.error;
        torrent.errorMessage = 'SHA-256 verification failed';
        notifyListeners();
        return;
      }
    } else if (torrent.inMemoryReceiveChunks.isNotEmpty) {
      final fullBytes = _assembleReceiveChunks(torrent);
      final actualHash = sha256.convert(fullBytes).toString();
      if (torrent.fileSha256.isNotEmpty && actualHash != torrent.fileSha256) {
        torrent.state = RoomTorrentState.error;
        torrent.errorMessage = 'SHA-256 verification failed';
        notifyListeners();
        return;
      }
      torrent.inMemorySeedBytes = fullBytes;
      torrent.inMemoryReceiveChunks.clear();
      if (torrent.localPath?.startsWith('web-memory://') == true ||
          browserSaveOverride != null) {
        torrent.localPath ??= 'web-memory://${torrent.fileName}';
        await _triggerBrowserSaveForTorrent(torrent);
      } else {
        torrent.localPath =
            await ChatLogic.saveReceivedFileBytes(torrent.fileName, fullBytes);
      }
    }

    torrent.state = RoomTorrentState.completed;
    torrent.seederClientIds.add(_localClientId);
    unawaited(_rememberLocalPath(torrent.torrentId, torrent.localPath));
    unawaited(_saveRoomTorrentsToPrefs());
    notifyListeners();

    if (hasBoundSession && _sendControlPacket != null) {
      await _sendControlPacket!({
        'type': '_torrent_have',
        'torrent_id': torrent.torrentId,
        'is_seeding': true,
        'client_id': _localClientId,
      });
    }
  }

  Uint8List _assembleReceiveChunks(RoomTorrent torrent) {
    final builder = BytesBuilder(copy: false);
    for (int i = 0; i < torrent.totalPieces; i++) {
      final chunk = torrent.inMemoryReceiveChunks[i];
      if (chunk != null) builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<int> _triggerBrowserSaveForTorrent(RoomTorrent torrent) async {
    final bytes = torrent.inMemorySeedBytes;
    if (bytes == null) return 0;
    final saver = browserSaveOverride ?? triggerBrowserDownload;
    if (!torrent.isFolder) {
      final ok = await saver(torrent.fileName, bytes);
      return ok ? 1 : 0;
    }
    int savedCount = 0;
    for (final entry in torrent.files) {
      if (entry.size < 0 || entry.offset + entry.size > bytes.length) continue;
      final slice = Uint8List.sublistView(bytes, entry.offset, entry.offset + entry.size);
      final name = ChatLogic.sanitizeFileName(entry.relativePath.split('/').last);
      if (name.isEmpty) continue;
      if (await saver(name, slice)) savedCount++;
    }
    return savedCount;
  }

  /// Triggers browser download for an in-memory completed/seeded torrent (Web).
  Future<int> saveTorrentInBrowser(String torrentId) async {
    final torrent = _byId[torrentId];
    if (torrent == null) return 0;
    return _triggerBrowserSaveForTorrent(torrent);
  }

  Future<void> clearSession() async {
    for (final timer in _stallTimers.values) {
      timer.cancel();
    }
    _stallTimers.clear();
    _writeChains.clear();
    _inFlightPieces.clear();
    _seederCursor.clear();
    _lastNotifyAt.clear();
    for (final handle in _writerHandles.values) {
      if (handle is _MultiFileWriterPool) {
        await handle.closeAll();
      } else {
        await closeRandomAccessWriterImpl(handle);
      }
    }
    _writerHandles.clear();
    for (final t in _torrents) {
      t.inMemoryReceiveChunks.clear();
    }
    _torrents.clear();
    _byId.clear();
    _deletedTorrents.clear();
    _roomPin = '';
    _localClientId = '';
    _myHandle = '';
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final timer in _stallTimers.values) {
      timer.cancel();
    }
    _stallTimers.clear();
    for (final handle in _writerHandles.values) {
      if (handle is _MultiFileWriterPool) {
        unawaited(handle.closeAll());
      } else {
        unawaited(closeRandomAccessWriterImpl(handle));
      }
    }
    _writerHandles.clear();
    super.dispose();
  }
}
