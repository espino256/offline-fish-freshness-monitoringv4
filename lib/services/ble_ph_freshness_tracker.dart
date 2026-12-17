import 'dart:async';

/// Expires the live status of a reading without changing or removing the record.
class BlePhFreshnessTracker {
  BlePhFreshnessTracker({
    required this.timeout,
    required this.onStale,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'Must be positive.');
    }
  }

  final Duration timeout;
  final void Function() onStale;
  final DateTime Function() _clock;

  Timer? _timer;
  DateTime? _lastValidAt;
  bool _isStale = false;
  bool _disposed = false;

  DateTime? get lastValidAt => _lastValidAt;
  bool get isStale => _isStale;

  void recordValidNotification(DateTime receivedAt) {
    if (_disposed) return;
    _lastValidAt = receivedAt;
    _isStale = false;
    _timer?.cancel();
    _scheduleExpiry(receivedAt);
  }

  void clear() {
    _timer?.cancel();
    _timer = null;
    _lastValidAt = null;
    _isStale = false;
  }

  void _scheduleExpiry(DateTime receivedAt) {
    final elapsed = _clock().difference(receivedAt);
    final remaining = timeout - elapsed;
    if (remaining <= Duration.zero) {
      _expire(receivedAt);
      return;
    }
    _timer = Timer(remaining, () => _expire(receivedAt));
  }

  void _expire(DateTime receivedAt) {
    if (_disposed || _lastValidAt != receivedAt || _isStale) return;
    final elapsed = _clock().difference(receivedAt);
    if (elapsed < timeout) {
      _scheduleExpiry(receivedAt);
      return;
    }
    _timer = null;
    _isStale = true;
    onStale();
  }

  void dispose() {
    _disposed = true;
    clear();
  }
}
