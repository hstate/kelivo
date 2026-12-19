/// One raw timeline position from a trusted, committed read. The storage
/// adapter must classify the selected user revision and apply its authorization
/// rules before handing text to this selector. Uncertainty is a read failure,
/// not a reason to create an excluded row.
final class MemoryWriterTimelineRow {
  const MemoryWriterTimelineRow.user({
    required this.position,
    required String this.messageId,
    required String this.sourceRevision,
    required String this.text,
  }) : tooLarge = false;

  const MemoryWriterTimelineRow.excluded({required this.position})
    : messageId = null,
      sourceRevision = null,
      text = null,
      tooLarge = false;

  const MemoryWriterTimelineRow.oversized({required this.position})
    : messageId = null,
      sourceRevision = null,
      text = null,
      tooLarge = true;

  final bool tooLarge;

  final int position;
  final String? messageId;
  final String? sourceRevision;
  final String? text;
}

enum MemoryWriterWindowStatus {
  ready,
  empty,
  noEvidence,
  oversized,
  unavailable,
}

typedef MemoryWriterSource = ({
  String alias,
  int position,
  String messageId,
  String sourceRevision,
  String text,
});

typedef MemoryWriterWindow = ({
  MemoryWriterWindowStatus status,
  int endPosition,
  bool hasTail,
  List<MemoryWriterSource> sources,
});

/// Chooses a contiguous prefix of a single committed raw timeline snapshot.
/// This only plans a window; it never writes a watermark. A future submitter
/// must revalidate the original snapshot, positions, selected versions, and
/// permissions in the same transaction as its write.
MemoryWriterWindow selectMemoryWriterWindow({
  required int watermark,
  required int committedEnd,
  required int characterBudget,
  required Iterable<MemoryWriterTimelineRow> rows,
}) {
  MemoryWriterWindow unchanged(MemoryWriterWindowStatus status) => (
    status: status,
    endPosition: watermark,
    hasTail: committedEnd > watermark,
    sources: const <MemoryWriterSource>[],
  );
  if (watermark < -1 || committedEnd < watermark || characterBudget < 0) {
    return unchanged(MemoryWriterWindowStatus.unavailable);
  }
  if (watermark == committedEnd) {
    return unchanged(MemoryWriterWindowStatus.empty);
  }

  var end = watermark;
  var remaining = characterBudget > 6000 ? 6000 : characterBudget;
  final sources = <MemoryWriterSource>[];
  final sourceIds = <String>{};
  try {
    final iterator = rows.iterator;
    for (
      var visited = 0;
      visited < 48 && end < committedEnd && sources.length < 12;
      visited++
    ) {
      if (!iterator.moveNext()) {
        return unchanged(MemoryWriterWindowStatus.unavailable);
      }
      final row = iterator.current;
      if (row.position != end + 1) {
        return unchanged(MemoryWriterWindowStatus.unavailable);
      }
      if (row.tooLarge) {
        if (end == watermark) {
          return unchanged(MemoryWriterWindowStatus.oversized);
        }
        break;
      }
      final text = row.text;
      if (text != null) {
        final id = row.messageId;
        final revision = row.sourceRevision;
        if (id == null ||
            id.isEmpty ||
            revision == null ||
            revision.isEmpty ||
            !sourceIds.add(id)) {
          return unchanged(MemoryWriterWindowStatus.unavailable);
        }
        if (text.length > remaining) {
          if (end == watermark) {
            return unchanged(MemoryWriterWindowStatus.oversized);
          }
          break;
        }
        if (text.trim().isEmpty) {
          return unchanged(MemoryWriterWindowStatus.unavailable);
        }
        sources.add((
          alias: 'u${sources.length + 1}',
          position: row.position,
          messageId: id,
          sourceRevision: revision,
          text: text,
        ));
        remaining -= text.length;
      }
      end = row.position;
    }
  } catch (_) {
    return unchanged(MemoryWriterWindowStatus.unavailable);
  }
  return (
    status: sources.isEmpty
        ? MemoryWriterWindowStatus.noEvidence
        : MemoryWriterWindowStatus.ready,
    endPosition: end,
    hasTail: end < committedEnd,
    sources: List.unmodifiable(sources),
  );
}
