/// A whole request uses these per-million prices when its input exceeds
/// [threshold]. All tiers share the base price's currency.
final class ContextPriceTier {
  const ContextPriceTier({
    required this.threshold,
    required this.input,
    required this.output,
    this.cacheRead,
    this.cacheWrite,
  });

  final int threshold;
  final double input;
  final double output;
  final double? cacheRead;
  final double? cacheWrite;

  Map<String, dynamic> toJson() => {
    'threshold': threshold,
    'input': input,
    'output': output,
    if (cacheRead != null) 'cacheRead': cacheRead,
    if (cacheWrite != null) 'cacheWrite': cacheWrite,
  };

  static List<ContextPriceTier> parseList(Object? raw) {
    if (raw is! List || raw.isEmpty) return const [];
    final byThreshold = <int, ContextPriceTier>{};
    for (final item in raw) {
      if (item is! Map) continue;
      final threshold = item['threshold'];
      final input = _rate(item['input']);
      final output = _rate(item['output']);
      if (threshold is! int ||
          threshold <= 0 ||
          input == null ||
          output == null) {
        continue;
      }
      byThreshold[threshold] = ContextPriceTier(
        threshold: threshold,
        input: input,
        output: output,
        cacheRead: _rate(item['cacheRead']),
        cacheWrite: _rate(item['cacheWrite']),
      );
    }
    return byThreshold.values.toList()
      ..sort((a, b) => a.threshold.compareTo(b.threshold));
  }

  static double? _rate(Object? value) =>
      value is num && value.isFinite && value >= 0 ? value.toDouble() : null;

  @override
  bool operator ==(Object other) =>
      other is ContextPriceTier &&
      threshold == other.threshold &&
      input == other.input &&
      output == other.output &&
      cacheRead == other.cacheRead &&
      cacheWrite == other.cacheWrite;

  @override
  int get hashCode =>
      Object.hash(threshold, input, output, cacheRead, cacheWrite);
}
