import 'dart:js_interop';
import 'dart:typed_data';
import 'package:web/web.dart' as web;

/// Triggers a browser Blob download so received torrent bytes land in the browser's Downloads folder.
Future<bool> triggerBrowserDownload(String fileName, Uint8List bytes) async {
  try {
    final parts = <web.BlobPart>[bytes.toJS].toJS;
    final blob = web.Blob(
      parts,
      web.BlobPropertyBag(type: 'application/octet-stream'),
    );
    final url = web.URL.createObjectURL(blob);
    final anchor = web.document.createElement('a') as web.HTMLAnchorElement;
    anchor.href = url;
    anchor.download = fileName;
    anchor.style.display = 'none';
    web.document.body?.append(anchor);
    anchor.click();
    anchor.remove();
    Future<void>.delayed(const Duration(seconds: 2), () {
      try {
        web.URL.revokeObjectURL(url);
      } catch (_) {}
    });
    return true;
  } catch (_) {
    return false;
  }
}
