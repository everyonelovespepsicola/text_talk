import 'dart:typed_data';
import 'browser_save.dart';

/// Web stub for IO HttpOverrides setup.
void setupHttpOverrides() {}

/// Web stub for raw UDP DNS packet transmission (unsupported in browsers).
Future<void> sendRawDnsPacketImpl(
  List<int> packet,
  String dnsQueryHost,
  List<String> ipv4Servers,
  List<String> ipv6Servers,
) async {}

/// Web stub for DNS lookup probe (unsupported in browsers).
Future<bool> probeDnsLookupImpl(String host) async => false;

/// Web stub for raw TCP reachability probe (unsupported in browsers).
Future<bool> testTcpReachabilityImpl(String host, int port) async => false;

/// Web stub for saving received files; triggers browser Blob download and returns virtual path identifier.
Future<String> saveFileBytesImpl(String safeFileName, Uint8List bytes) async {
  await triggerBrowserDownload(safeFileName, bytes);
  return "web-memory://$safeFileName";
}

/// Web stub for reading local file paths.
Future<Uint8List?> readFileBytesFromPathImpl(String path) async => null;

/// Web stub for querying disk file byte length.
Future<int> getFileSizeImpl(String path) async => 0;

/// Web stub for disk slice read.
Future<Uint8List?> readFileSliceImpl(String path, int offset, int length) async => null;

/// Web stub for streaming SHA-256 hash computation.
Future<String> computeFileSha256Impl(String path) async => '';

/// Web stub for preparing a virtual download target path.
Future<String> createDownloadTargetFileImpl(String safeFileName) async => 'web-memory://$safeFileName';

/// Web stub for opening a disk writer handle.
Future<Object?> openRandomAccessWriterImpl(String path) async => null;

/// Web stub for writing a slice to a disk writer handle.
Future<bool> writeRandomAccessSliceImpl(Object? handle, int offset, Uint8List bytes) async => false;

/// Web stub for closing a disk writer handle.
Future<void> closeRandomAccessWriterImpl(Object? handle) async {}

/// Web stub for recursive folder scan.
Future<({String folderName, List<({String relativePath, String fullPath, int size, String sha256Hex})> files})?>
    scanDirectoryTreeImpl(String dirPath) async => null;

/// Web stub for creating a multi-file download root folder.
Future<String> createDownloadFolderRootImpl(
  String safeFolderName, {
  String? rootOverride,
}) async =>
    'web-memory://$safeFolderName';

/// Web stub for writing an empty 0-byte file.
Future<bool> createEmptyFileImpl(String path) async => true;

/// Web stub for checking file existence.
Future<bool> fileExistsImpl(String path) async => false;

/// Web stub for candidate download roots.
Future<List<String>> getCandidateDownloadRootsImpl() async => const [];

/// Web stub for writing test reports.
Future<void> writeReportFileImpl(String path, String contents) async {}

/// Web stub for process exit.
void exitProcessImpl(int code) {}

/// Web stub for opening local file explorer.
Future<bool> openFileInExplorerImpl(String filePath) async => false;
