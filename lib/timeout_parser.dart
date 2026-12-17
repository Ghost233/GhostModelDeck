const Duration maxClientTimeout = Duration(hours: 24);

Duration? parseClientTimeoutSeconds(
  String raw, {
  Duration max = maxClientTimeout,
}) {
  final seconds = double.tryParse(raw.trim());
  if (seconds == null || !seconds.isFinite || seconds <= 0) return null;
  final micros = seconds * Duration.microsecondsPerSecond;
  if (!micros.isFinite || micros < 1 || micros > max.inMicroseconds) {
    return null;
  }
  return Duration(microseconds: micros.round());
}
