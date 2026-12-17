import 'package:aqua_sense/models/experimental_ai.dart';
import 'package:aqua_sense/services/ai/ai_runtime.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('active inspection models and contracts load from bundled assets', () async {
    for (final model in [
      ExperimentalFishModel.gills,
      ExperimentalFishModel.eyes,
      ExperimentalFishModel.scales,
    ]) {
      final bytes = await loadModelBytes(model);
      expect(bytes, isNotEmpty, reason: model.name);
      expect(model.experimentalInferenceEnabled, isTrue, reason: model.name);
      expect(model.officialClassificationEnabled, isFalse, reason: model.name);
      expect(model.experimentalThreshold, 0.85, reason: model.name);
      expect(
        [for (var index = 0; index < 3; index++) model.classNameForOutput(index)],
        ['Fresh', 'Moderate', 'Spoiled'],
        reason: model.name,
      );
    }
  });
}
