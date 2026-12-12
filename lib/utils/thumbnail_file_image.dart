import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// Loads a single frame at the size requested by the wrapping SafeResizeImage.
/// Use for static tiles that may have to read a large original file.
final class ThumbnailFileImage extends FileImage {
  const ThumbnailFileImage(
    super.file, {
    this.revision,
    this.allowAnimatedSource = false,
  });

  /// Mutable files need a fresh cache key when the entry is overwritten.
  final ({DateTime modified, int size})? revision;
  final bool allowAnimatedSource;

  static const int maxSourcePixels = 16 * 1024 * 1024;
  static const int maxSourceBytes = 64 * 1024 * 1024;

  // Serialize thumbnail decoding, including source buffers, so a newly visible
  // page of images cannot multiply the per-image intermediate memory budget.
  static Future<void>? _pendingDecode;

  @override
  ImageStreamCompleter loadImage(FileImage key, ImageDecoderCallback decode) {
    final previous = _pendingDecode;
    final frame = previous == null
        ? _firstFrame(decode)
        : previous.then((_) => _firstFrame(decode));
    late final Future<void> pending;
    void release() {
      if (identical(_pendingDecode, pending)) _pendingDecode = null;
    }

    pending = frame.then<void>(
      (_) => release(),
      onError: (Object _, StackTrace _) => release(),
    );
    _pendingDecode = pending;
    return OneFrameImageStreamCompleter(frame);
  }

  Future<ImageInfo> _firstFrame(ImageDecoderCallback decode) async {
    final length = await file.length();
    if (length <= 0 || length > maxSourceBytes) {
      throw StateError('Image is outside the thumbnail input size limit');
    }
    final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
    try {
      // Read metadata only: creating a codec can already start pixel decoding.
      // Check the same immutable bytes that will be handed to the decoder.
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        if (descriptor.width <= 0 ||
            descriptor.height <= 0 ||
            descriptor.width * descriptor.height > maxSourcePixels) {
          throw StateError('Image exceeds the thumbnail source pixel limit');
        }
      } finally {
        descriptor.dispose();
      }
    } catch (_) {
      buffer.dispose();
      rethrow;
    }
    // After validation, SafeResizeImage supplies the output target and its
    // decoder takes ownership of the buffer. Only the codec remains ours.
    final codec = await decode(buffer);
    try {
      // Multi-frame codecs ignore the resize target. A creation already
      // has a static preview, so avoid allocating an original-size frame.
      if (!allowAnimatedSource && codec.frameCount > 1) {
        throw StateError('Animated image requires its saved thumbnail');
      }
      final frame = await codec.getNextFrame();
      return ImageInfo(image: frame.image);
    } finally {
      codec.dispose();
    }
  }

  @override
  bool operator ==(Object other) =>
      other is ThumbnailFileImage &&
      other.file.path == file.path &&
      other.revision == revision &&
      other.allowAnimatedSource == allowAnimatedSource;

  @override
  int get hashCode => Object.hash(file.path, revision, allowAnimatedSource);
}
