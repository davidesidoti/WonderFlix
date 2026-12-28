import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'local_file_image.dart';
import 'offline_playback.dart';

/// L'immagine salvata con un titolo scaricato per un indirizzo del server
/// (senza token), o `null`: allora si usa la rete.
final offlineImageProvider =
    Provider<ImageProvider? Function(String url)>((ref) {
  final library = ref.watch(offlineLibraryProvider);
  return (url) {
    final path = library.assetPath(url);
    return path == null ? null : localFileImage(path);
  };
});
