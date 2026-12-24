import 'dart:typed_data';

/// Non-web stub; browser implementation saves bytes into the user's Downloads folder.
Future<bool> triggerBrowserDownload(String fileName, Uint8List bytes) async => false;
