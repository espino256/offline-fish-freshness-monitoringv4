import 'package:aqua_sense/models/fish_sample.dart';
import 'package:aqua_sense/models/inspection_entry.dart';
import 'package:aqua_sense/models/visual_inspection.dart';
import 'package:aqua_sense/screens/dashboard_screen.dart';
import 'package:aqua_sense/screens/history_screen.dart';
import 'package:aqua_sense/services/report_service.dart';
import 'package:flutter_test/flutter_test.dart';

InspectionEntry _entry(String id, VisualFreshness result) => InspectionEntry(
  id: id,
  fishId: id,
  part: FishPart.gills,
  result: result,
  timestamp: DateTime.utc(2026),
  confidence: .73,
  model: 'Experimental TFLite',
);

void main() {
  test('dashboard totals and percentages exclude unclassified records', () {
    final stats = dashboardFreshnessStats([
      _entry('f', VisualFreshness.fresh),
      _entry('m', VisualFreshness.moderate),
      _entry('s', VisualFreshness.spoiled),
      _entry('u', VisualFreshness.inconclusive),
    ]);
    expect(stats.counts, {
      VisualFreshness.fresh: 1,
      VisualFreshness.moderate: 1,
      VisualFreshness.spoiled: 1,
    });
    expect(stats.classifiedTotal, 3);
    expect(stats.unclassified, 1);
    expect(stats.percentage(VisualFreshness.moderate), '33.3%');
  });

  test('empty dashboard percentages are finite zeros', () {
    final stats = dashboardFreshnessStats(const []);
    expect(stats.classifiedTotal, 0);
    expect(stats.percentage(VisualFreshness.fresh), '0%');
  });

  test('history result filter lists exactly the three official classes', () {
    expect(officialHistoryClassifications, [
      VisualFreshness.fresh,
      VisualFreshness.moderate,
      VisualFreshness.spoiled,
    ]);
  });

  test('history CSV labels inconclusive separately and retains confidence', () {
    final row = HistoryRow(
      kind: HistoryKind.ai,
      id: 'inspection-1',
      time: DateTime.utc(2026),
      fishId: 'fish-1',
      part: 'Gills',
      ph: null,
      result: VisualFreshness.inconclusive,
      modelDevice: 'Experimental TFLite',
      local: false,
      entry: _entry('inspection-1', VisualFreshness.inconclusive),
      confidence: .73,
    );
    final csv = historyRowsCsv([row]);
    expect(csv, contains('Unable to classify'));
    expect(csv, contains('73.0'));
    expect(csv, isNot(contains('Inconclusive')));
  });

  test('report CSV does not expose legacy labels as official classes', () {
    final csv = const ReportService().toCsv(
      [],
      analyses: [
        VisualAnalysisRecord(
          id: 'old',
          sampleId: 'fish-1',
          meanHue: 12,
          classification: 'Inconclusive',
          timestamp: DateTime.utc(2026),
        ),
        VisualAnalysisRecord(
          id: 'new',
          sampleId: 'fish-2',
          meanHue: 30,
          classification: 'Moderate',
          timestamp: DateTime.utc(2026),
        ),
      ],
    );
    expect(csv, contains('Unable to classify'));
    expect(csv, contains('Moderate'));
    expect(csv, isNot(contains('Inconclusive')));
  });
}
