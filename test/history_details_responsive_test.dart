import 'package:aqua_sense/core/app_theme.dart';
import 'package:aqua_sense/models/fish_sample.dart';
import 'package:aqua_sense/models/telemetry.dart';
import 'package:aqua_sense/models/visual_inspection_history.dart';
import 'package:aqua_sense/screens/history_screen.dart';
import 'package:aqua_sense/services/workspace_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/browser_test_assets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  configureBrowserTestAssets();
  setUpAll(() async {
    await (FontLoader('AquaSans')
          ..addFont(rootBundle.load('assets/fonts/Roboto-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/Roboto-Bold.ttf')))
        .load();
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets(
    'history details wrap Inconclusive result on compact phones with enlarged text',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      for (final width in [320.0, 360.0, 390.0]) {
        tester.view.physicalSize = Size(width, 850);
        final data = WorkspaceData(
          live: const Stream<List<Telemetry>>.empty(),
          readings: const Stream<List<Telemetry>>.empty(),
          visual: Stream.value([
            VisualInspectionHistoryRecord.fromFirebase('software-ui-fixture', {
              'part': 'gills',
              'timestamp': DateTime.utc(2026, 11, 30).millisecondsSinceEpoch,
              'classification': 'Unable to classify',
              'imageUsable': true,
              'width': 1920,
              'height': 1280,
              'experimentalModel': 'aquasense_gills_v3_model.tflite',
              'inferenceStatus': 'completed',
              'sessionId': 'UI-FIXTURE',
              'notes':
                  'AQUASENSE_AI_V1\n{"experimentalPrediction":"Fresh","topClass":"Fresh","modelScore":0.8,"officialClassificationEnabled":false,"independentValidationCompleted":false,"classProbabilities":[0.8,0.15,0.05]}\n---\n',
            }),
          ]),
          analyses: Stream.value([
            VisualAnalysisRecord(
              id: 'legacy-ui-fixture',
              sampleId: 'OLD-FIXTURE',
              meanHue: 12,
              classification: 'Fresh',
              timestamp: DateTime.utc(2026, 11, 29),
            ),
          ]),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.15)),
              child: child!,
            ),
            home: Scaffold(body: HistoryScreen(data: data)),
          ),
        );
        await tester.pumpAndSettle();
        expect(data.inspections, hasLength(2));
        expect(find.text('AI Image Inspections'), findsOneWidget);
        expect(find.text('Legacy Image Analysis'), findsNothing);
        expect(find.text('Legacy Analysis'), findsNothing);
        final record = find.text('UI-FIXTURE · Gills');
        await tester.scrollUntilVisible(
          record,
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(record);
        await tester.pumpAndSettle();
        await tester.tap(record);
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('Experimental AI'), findsOneWidget);
        expect(find.text('Fresh probability'), findsOneWidget);
        expect(find.text('80.0%'), findsOneWidget);
        expect(find.text('Moderate probability'), findsOneWidget);
        expect(find.text('Spoiled probability'), findsOneWidget);
        expect(
          tester.takeException(),
          isNull,
          reason: 'History details overflow at $width',
        );
        await tester.pumpWidget(const SizedBox());
        data.dispose();
      }
    },
  );
}
