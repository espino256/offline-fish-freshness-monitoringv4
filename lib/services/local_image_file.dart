import 'dart:typed_data';

import 'local_image_file_stub.dart'
    if (dart.library.io) 'local_image_file_io.dart'
    if (dart.library.js_interop) 'local_image_file_web.dart'
    as implementation;

Future<Uint8List?> readLocalImageFile(String path) =>
    implementation.readLocalImageFile(path);
