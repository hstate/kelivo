/// Pure text token estimation shared by memory and request-size heuristics.
/// Four UTF-8 bytes per token, rounded up, as in the Codex text estimator.
/// Count scalars in place so a large attachment needs no encoded byte buffer.
int estimateTokens(String text) =>
    estimateTokensFromBytes(utf8ByteLength(text));

int estimateTokensFromBytes(int bytes) => (bytes + 3) ~/ 4;

int utf8ByteLength(String text) {
  var bytes = 0;
  for (final rune in text.runes) {
    bytes += switch (rune) {
      <= 0x7F => 1,
      <= 0x7FF => 2,
      <= 0xFFFF => 3,
      _ => 4,
    };
  }
  return bytes;
}
