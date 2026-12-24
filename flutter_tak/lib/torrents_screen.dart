import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'chat_logic.dart';
import 'room_torrent_manager.dart';
import 'theme_engine.dart';

/// Displays and controls all loaded P2P file torrents inside the active chat room.
class TorrentsScreen extends StatelessWidget {
  final RoomTorrentManager manager;
  final String activeRoomPin;
  final bool inActiveSession;
  final Future<void> Function(RoomTorrent torrent)? onSeedAdded;
  final VoidCallback? onBack;

  const TorrentsScreen({
    super.key,
    required this.manager,
    required this.activeRoomPin,
    required this.inActiveSession,
    this.onSeedAdded,
    this.onBack,
  });

  Future<void> _pickAndSeedFile(BuildContext context) async {
    if (!inActiveSession || !manager.hasBoundSession) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Join a chat room first to seed files into the swarm.')),
      );
      return;
    }
    try {
      final result = await FilePicker.platform.pickFiles(withData: kIsWeb);
      if (result == null || result.files.isEmpty) return;
      final picked = result.files.single;
      final torrent = await manager.createLocalSeed(
        fileName: picked.name,
        fileSize: picked.size,
        filePath: kIsWeb ? null : picked.path,
        bytes: picked.bytes,
      );
      if (!context.mounted) return;
      if (torrent == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not read file for seeding.')),
        );
        return;
      }
      await onSeedAdded?.call(torrent);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '🧲 Seeding "${torrent.fileName}" (${RoomTorrent.formatBytes(torrent.fileSize)})',
          ),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Seed error: $e')),
      );
    }
  }

  Future<void> _pickAndSeedFolder(BuildContext context) async {
    if (!inActiveSession || !manager.hasBoundSession) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Join a chat room first to seed folders into the swarm.')),
      );
      return;
    }
    if (kIsWeb) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Directory seeding is supported on Windows and Android.')),
      );
      return;
    }
    try {
      final dirPath = await FilePicker.platform.getDirectoryPath(
        dialogTitle: 'Select Folder to Seed',
      );
      if (dirPath == null || dirPath.trim().isEmpty) return;
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('📁 Scanning & hashing folder files...')),
      );
      final torrent = await manager.createLocalFolderSeed(dirPath: dirPath);
      if (!context.mounted) return;
      if (torrent == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Folder had no readable files (or access was denied).')),
        );
        return;
      }
      await onSeedAdded?.call(torrent);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '📁 Seeding "${torrent.fileName}/" (${torrent.fileCount} files • ${RoomTorrent.formatBytes(torrent.fileSize)})',
          ),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Folder seed error: $e')),
      );
    }
  }

  Color _stateColor(RoomTorrentState state) {
    switch (state) {
      case RoomTorrentState.seeding:
        return const Color(0xFF00FF66);
      case RoomTorrentState.completed:
        return const Color(0xFF4CAF50);
      case RoomTorrentState.downloading:
        return const Color(0xFF4DEAEA);
      case RoomTorrentState.paused:
        return const Color(0xFFFFB74D);
      case RoomTorrentState.available:
        return const Color(0xFF2196F3);
      case RoomTorrentState.error:
        return const Color(0xFFFF5252);
    }
  }

  String _stateLabel(RoomTorrentState state) {
    switch (state) {
      case RoomTorrentState.seeding:
        return 'SEEDING';
      case RoomTorrentState.completed:
        return 'COMPLETED + SEEDING';
      case RoomTorrentState.downloading:
        return 'DOWNLOADING';
      case RoomTorrentState.paused:
        return 'PAUSED';
      case RoomTorrentState.available:
        return 'AVAILABLE';
      case RoomTorrentState.error:
        return 'ERROR';
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primaryAccent = theme.colorScheme.primary;
    final secondaryAccent = theme.colorScheme.secondary;
    final onPrimary = theme.colorScheme.onPrimary;
    final cardBg = theme.cardColor;
    final nestedBg = ThemeEngine.nestedSurface(context);
    final inputBg = ThemeEngine.inputSurface(context);
    final borderAccent = ThemeEngine.accentBorder(context);

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      body: SafeArea(
        child: ListenableBuilder(
          listenable: manager,
          builder: (context, _) {
            final items = manager.torrents;
            final seedingCount = items
                .where((t) =>
                    t.state == RoomTorrentState.seeding ||
                    t.state == RoomTorrentState.completed)
                .length;
            final downloadingCount =
                items.where((t) => t.state == RoomTorrentState.downloading).length;

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LayoutBuilder(
                  builder: (context, constraints) {
                    final isCompact = constraints.maxWidth < 650;
                    final titleWidget = Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (onBack != null)
                          IconButton(
                            tooltip: 'Back to Chat',
                            padding: const EdgeInsets.only(right: 6),
                            constraints: const BoxConstraints(),
                            icon: Icon(Icons.arrow_back, color: secondaryAccent, size: 22),
                            onPressed: onBack,
                          ),
                        Text(
                          'Shared Files',
                          style: TextStyle(
                            color: secondaryAccent,
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    );
                    const subtitleWidget = Text(
                      'On-demand P2P files & folders shared inside the current room',
                      style: TextStyle(color: Color(0xFF8090A0), fontSize: 11),
                    );
                    final buttonsWrap = Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: primaryAccent,
                            foregroundColor: onPrimary,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                          ),
                          onPressed: inActiveSession ? () => _pickAndSeedFile(context) : null,
                          icon: const Icon(Icons.upload_file, size: 15),
                          label: const Text(
                            'Seed File',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11),
                          ),
                        ),
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF00897B),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                          ),
                          onPressed: inActiveSession ? () => _pickAndSeedFolder(context) : null,
                          icon: const Icon(Icons.create_new_folder, size: 15),
                          label: const Text(
                            'Seed Folder',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11),
                          ),
                        ),
                      ],
                    );

                    return Padding(
                      padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
                      child: isCompact
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                titleWidget,
                                const SizedBox(height: 6),
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    const Expanded(flex: 35, child: subtitleWidget),
                                    const SizedBox(width: 8),
                                    Flexible(
                                      flex: 65,
                                      child: Align(
                                        alignment: Alignment.centerRight,
                                        child: buttonsWrap,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            )
                          : Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      titleWidget,
                                      const SizedBox(height: 2),
                                      subtitleWidget,
                                    ],
                                  ),
                                ),
                                buttonsWrap,
                              ],
                            ),
                    );
                  },
                ),

                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: cardBg,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        flex: 4,
                        child: Text(
                          inActiveSession
                              ? 'Room: ${ChatLogic.formatRoomDisplay(activeRoomPin)}'
                              : 'Not connected to a room',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        flex: 6,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: Text(
                            'Loaded: ${items.length}  •  Seed: $seedingCount  •  DL: $downloadingCount',
                            style: TextStyle(
                              color: secondaryAccent,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                Expanded(
                  child: items.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24.0),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.cloud_download_outlined,
                                  size: 56,
                                  color: Color(0xFF3A4A60),
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  inActiveSession
                                      ? 'No room torrents loaded yet'
                                      : 'Join a room to load or seed file torrents',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                const Text(
                                  'Tap "Seed File" / "Seed Folder" above, or attach any file or folder in Chat to publish a clickable Room Torrent card.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: Color(0xFF708090), fontSize: 12),
                                ),
                              ],
                            ),
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                          itemCount: items.length,
                          itemBuilder: (ctx, idx) {
                            final t = items[idx];
                            final badgeColor = _stateColor(t.state);
                            final pct = (t.progress * 100).toInt();

                            return Container(
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: nestedBg,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: badgeColor.withAlpha(80),
                                  width: 1,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          t.isFolder ? '📁 ${t.fileName}/ (${t.fileCount} files)' : t.fileName,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontWeight: FontWeight.bold,
                                            fontSize: 14,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: badgeColor.withAlpha(36),
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                        child: Text(
                                          _stateLabel(t.state),
                                          style: TextStyle(
                                            color: badgeColor,
                                            fontSize: 10,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    '${RoomTorrent.formatBytes(t.fileSize)}  •  From: ${t.ownerHandle}  •  Seeders: ${t.seederClientIds.length}  •  btih:${t.shortHash}',
                                    style: const TextStyle(color: Color(0xFF90A0B0), fontSize: 11),
                                  ),
                                  const SizedBox(height: 8),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(4),
                                    child: LinearProgressIndicator(
                                      value: t.progress,
                                      minHeight: 6,
                                      backgroundColor: inputBg,
                                      valueColor: AlwaysStoppedAnimation<Color>(badgeColor),
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        '$pct%  (${t.completedPieces.length}/${t.totalPieces} pieces)',
                                        style: const TextStyle(color: Color(0xFFB0C0D0), fontSize: 11),
                                      ),
                                      if (t.errorMessage != null)
                                        Text(
                                          t.errorMessage!,
                                          style: const TextStyle(color: Color(0xFFFF5252), fontSize: 11),
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 6,
                                    children: [
                                      if (t.state == RoomTorrentState.available ||
                                          t.state == RoomTorrentState.paused ||
                                          t.state == RoomTorrentState.error)
                                        ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: const Color(0xFF4CAF50),
                                            foregroundColor: Colors.white,
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                          ),
                                          onPressed: () => manager.startDownload(t.torrentId),
                                          icon: const Icon(Icons.download, size: 15),
                                          label: Text(
                                            t.state == RoomTorrentState.paused ? 'Resume' : 'Download',
                                            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                                          ),
                                        ),
                                      if (t.state == RoomTorrentState.downloading)
                                        ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: const Color(0xFFFF9800),
                                            foregroundColor: Colors.white,
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                          ),
                                          onPressed: () => manager.pauseDownload(t.torrentId),
                                          icon: const Icon(Icons.pause, size: 15),
                                          label: const Text(
                                            'Pause',
                                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                                          ),
                                        ),
                                      if ((t.state == RoomTorrentState.completed ||
                                              t.state == RoomTorrentState.seeding) &&
                                          (t.localPath?.isNotEmpty ?? false) &&
                                          !t.localPath!.startsWith('web-memory://'))
                                        ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: primaryAccent,
                                            foregroundColor: onPrimary,
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                          ),
                                          onPressed: () => ChatLogic.openFileInExplorer(t.localPath!),
                                          icon: const Icon(Icons.folder_open, size: 15),
                                          label: const Text(
                                            'Open Folder',
                                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                                          ),
                                        )
                                      else if ((t.state == RoomTorrentState.completed ||
                                              t.state == RoomTorrentState.seeding) &&
                                          t.inMemorySeedBytes != null &&
                                          (t.localPath == null ||
                                              t.localPath!.isEmpty ||
                                              t.localPath!.startsWith('web-memory://')))
                                        ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: primaryAccent,
                                            foregroundColor: onPrimary,
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                          ),
                                          onPressed: () async {
                                            final count = await manager.saveTorrentInBrowser(t.torrentId);
                                            if (!context.mounted) return;
                                            ScaffoldMessenger.of(context).showSnackBar(
                                              SnackBar(
                                                content: Text(
                                                  count > 0
                                                      ? '⬇️ Saved ${t.fileName} to browser Downloads'
                                                      : 'Could not trigger browser download for ${t.fileName}',
                                                ),
                                              ),
                                            );
                                          },
                                          icon: const Icon(Icons.download, size: 15),
                                          label: Text(
                                            t.isFolder ? 'Save Files' : 'Save File',
                                            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                                          ),
                                        ),
                                      OutlinedButton.icon(
                                        style: OutlinedButton.styleFrom(
                                          foregroundColor: secondaryAccent,
                                          side: BorderSide(color: borderAccent),
                                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                        ),
                                        onPressed: () {
                                          Clipboard.setData(ClipboardData(text: t.buildMagnetUri()));
                                          ScaffoldMessenger.of(context).showSnackBar(
                                            SnackBar(content: Text('🧲 Magnet copied for ${t.fileName}')),
                                          );
                                        },
                                        icon: const Icon(Icons.link, size: 14),
                                        label: const Text('Magnet', style: TextStyle(fontSize: 11)),
                                      ),
                                      if (manager.isOriginalUploader(t))
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: const Color(0xFFFF5252),
                                            side: const BorderSide(color: Color(0xFF6E2323)),
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                          ),
                                          onPressed: () async {
                                            final ok = await manager.deleteTorrentForRoom(t.torrentId);
                                            if (!context.mounted || !ok) return;
                                            ScaffoldMessenger.of(context).showSnackBar(
                                              SnackBar(
                                                content: Text('🗑️ Deleted ${t.fileName} from room'),
                                              ),
                                            );
                                          },
                                          icon: const Icon(Icons.delete_outline, size: 14),
                                          label: const Text(
                                            'Delete',
                                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                                          ),
                                        )
                                      else
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: const Color(0xFFFF7043),
                                            side: const BorderSide(color: Color(0xFF4A2A2A)),
                                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                                          ),
                                          onPressed: () => manager.removeTorrent(t.torrentId),
                                          icon: const Icon(Icons.remove_circle_outline, size: 13),
                                          label: const Text('Remove', style: TextStyle(fontSize: 10)),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
