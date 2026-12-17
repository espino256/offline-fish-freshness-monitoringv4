import 'dart:typed_data';

import 'guest_inspection_store_web.dart';

Future<Uint8List?> readLocalImageFile(String path) =>
    readGuestImageFromIndexedDbPath(path);
