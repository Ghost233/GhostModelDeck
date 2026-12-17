/// Formats a byte count into human-readable units.
String formatByteSize(
  int bytes, {
  bool binaryLabels = true,
  int gibDecimals = 2,
  bool includeTib = false,
  int tibDecimals = 1,
}) {
  if (bytes < 1024) return '$bytes B';
  final kibUnit = binaryLabels ? 'KiB' : 'KB';
  final mibUnit = binaryLabels ? 'MiB' : 'MB';
  final gibUnit = binaryLabels ? 'GiB' : 'GB';
  final tibUnit = binaryLabels ? 'TiB' : 'TB';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} $kibUnit';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} $mibUnit';
  }
  if (includeTib && bytes >= 1024 * 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024 * 1024 * 1024)).toStringAsFixed(tibDecimals)} $tibUnit';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(gibDecimals)} $gibUnit';
}
