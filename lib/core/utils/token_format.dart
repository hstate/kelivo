String formatTokenCount(int tokens, {bool round = false}) {
  if (tokens < 1000) return '$tokens';
  if (tokens < 1000000) return '${_oneDecimal(tokens / 1000, round)}k';
  return '${_oneDecimal(tokens / 1000000, round)}M';
}

/// Only a complete miss or hit should read as 0% or 100%.
String formatCacheHitRate(double ratio) {
  if (!ratio.isFinite || ratio < 0 || ratio > 1) return '—';
  if (ratio > 0 && ratio < 0.001) return '<0.1%';
  if (ratio > 0.999 && ratio < 1) return '>99.9%';

  // Compare against the midpoint before scaling can shift a tie down
  // (e.g. 29 / 400 should round from 7.25% to 7.3%).
  final lower = (ratio * 1000).floor();
  final tenths = ratio >= (lower + 0.5) / 1000 ? lower + 1 : lower;
  return '${_formatTenths(tenths)}%';
}

String _oneDecimal(double value, bool round) {
  final scaled = value * 10;
  return _formatTenths(round ? scaled.round() : scaled.truncate());
}

String _formatTenths(int tenths) =>
    tenths % 10 == 0 ? '${tenths ~/ 10}' : (tenths / 10).toStringAsFixed(1);
