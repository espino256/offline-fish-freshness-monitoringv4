import 'dart:convert';

import 'package:aqua_sense/models/experimental_ai.dart';
import 'package:aqua_sense/services/ai/model_registry.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryAssetBundle extends CachingAssetBundle {
  _MemoryAssetBundle(this.assets);

  final Map<String, Uint8List> assets;

  @override
  Future<ByteData> load(String key) async {
    final bytes = assets[key];
    if (bytes == null) throw FlutterError('Unable to load asset: $key');
    return ByteData.sublistView(bytes);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('active V8 metadata paths resolve to their matching model', () async {
    for (final model in [
      ExperimentalFishModel.eyes,
      ExperimentalFishModel.scales,
    ]) {
      expect(model.v8MetadataPath, isNotNull);
      await expectLater(
        V8ModelMetadata.load(model),
        completion(isA<V8ModelMetadata>()),
      );
    }
  });

  test(
    'missing, empty, and malformed V8 metadata fail with asset context',
    () async {
      const model = ExperimentalFishModel.eyes;
      final path = model.v8MetadataPath!;
      final cases = <(Uint8List?, String)>[
        (null, 'could not be loaded'),
        (Uint8List(0), 'is empty'),
        (Uint8List.fromList(utf8.encode('{not-json')), 'malformed JSON'),
      ];

      for (final (bytes, message) in cases) {
        final assets = <String, Uint8List>{};
        if (bytes != null) assets[path] = bytes;
        final bundle = _MemoryAssetBundle(assets);
        await expectLater(
          V8ModelMetadata.load(model, bundle: bundle),
          throwsA(
            isA<ModelMetadataException>()
                .having((error) => error.assetPath, 'assetPath', path)
                .having(
                  (error) => error.toString(),
                  'message',
                  contains(message),
                ),
          ),
        );
      }
    },
  );

  test('metadata copied from another anatomy is rejected', () async {
    const eyes = ExperimentalFishModel.eyes;
    const scales = ExperimentalFishModel.scales;
    final eyesMetadata = await rootBundle.loadString(eyes.v8MetadataPath!);
    final bundle = _MemoryAssetBundle({
      scales.v8MetadataPath!: Uint8List.fromList(utf8.encode(eyesMetadata)),
    });

    await expectLater(
      V8ModelMetadata.load(scales, bundle: bundle),
      throwsA(
        isA<ModelMetadataException>().having(
          (error) => error.toString(),
          'message',
          contains('does not match the selected model'),
        ),
      ),
    );
  });

  test(
    'Gills V3 pinned manifest remains intact and empty data fails closed',
    () async {
      expect(await GillsModelManifest.load(), isA<GillsModelManifest>());
      await expectLater(
        GillsModelManifest.load(
          bundle: _MemoryAssetBundle({
            GillsModelManifest.assetPath: Uint8List(0),
          }),
        ),
        throwsA(
          isA<ModelMetadataException>().having(
            (error) => error.assetPath,
            'assetPath',
            GillsModelManifest.assetPath,
          ),
        ),
      );
    },
  );
}
