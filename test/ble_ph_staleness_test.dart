import 'package:aqua_sense/services/ble_ph_freshness_tracker.dart';
import 'package:aqua_sense/services/ble_ph_monitor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'valid notifications become stale after the configured timeout',
    () async {
      var staleTransitions = 0;
      final tracker = BlePhFreshnessTracker(
        timeout: const Duration(milliseconds: 40),
        onStale: () => staleTransitions++,
      );
      addTearDown(tracker.dispose);

      tracker.recordValidNotification(DateTime.now());
      expect(tracker.isStale, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(tracker.isStale, isTrue);
      expect(staleTransitions, 1);
    },
  );

  test(
    'a new valid notification restores current status and restarts timeout',
    () async {
      final tracker = BlePhFreshnessTracker(
        timeout: const Duration(milliseconds: 50),
        onStale: () {},
      );
      addTearDown(tracker.dispose);

      tracker.recordValidNotification(DateTime.now());
      await Future<void>.delayed(const Duration(milliseconds: 30));
      tracker.recordValidNotification(DateTime.now());
      expect(tracker.isStale, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(tracker.isStale, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(tracker.isStale, isTrue);
    },
  );

  test('clearing on disconnect cancels stale transition', () async {
    var staleTransitions = 0;
    final tracker = BlePhFreshnessTracker(
      timeout: const Duration(milliseconds: 30),
      onStale: () => staleTransitions++,
    );
    addTearDown(tracker.dispose);

    tracker.recordValidNotification(DateTime.now());
    tracker.clear();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(tracker.lastValidAt, isNull);
    expect(tracker.isStale, isFalse);
    expect(staleTransitions, 0);
  });

  test('stale link is treated as connected and is not auto-reconnected', () {
    expect(
      BlePhMonitor.shouldReconnect(
        hasSavedDevice: true,
        manuallyDisconnected: false,
        connected: true,
        connecting: false,
      ),
      isFalse,
    );
    expect(
      BlePhMonitor.shouldReconnect(
        hasSavedDevice: true,
        manuallyDisconnected: false,
        connected: false,
        connecting: false,
      ),
      isTrue,
    );
  });
}
