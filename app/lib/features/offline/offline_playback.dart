import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/jellyfin/item_models.dart';
import '../../core/jellyfin/json_fields.dart';
import '../../core/jellyfin/playback_models.dart';
import '../../core/offline/offline_models.dart';
import '../../core/video/video_engine.dart';
import '../player/playback_service.dart';

/// I titoli scaricati visti da chi li riproduce: solo lettura, dalla memoria
/// (nessun metodo aspetta il disco o la rete).
abstract class OfflineLibrary {
  /// La copia completa di [itemId] dell'utente attuale, o `null`. Gli id
  /// valgono con e senza trattini.
  OfflineEntry? readyEntry(String itemId);

  /// Percorso assoluto di [name] nella cartella di [entry]. Lancia
  /// [ArgumentError] se [name] non è un nome semplice.
  String filePath(OfflineEntry entry, String name);

  /// Episodio pronto dopo [entry], della stessa serie e dello stesso utente
  /// (vedi [offlineNeighbors]).
  OfflineEntry? nextEpisode(OfflineEntry entry);

  OfflineEntry? previousEpisode(OfflineEntry entry);

  /// Percorso assoluto dell'immagine salvata per l'indirizzo [url] (senza
  /// token, come in [OfflineEntry.assets]) da un titolo pronto dell'utente
  /// attuale, o `null`. Si chiede a ogni immagine disegnata: deve costare
  /// quanto una mappa.
  String? assetPath(String url);
}

/// Nessun titolo scaricato (il web, la TV, i test).
class EmptyOfflineLibrary implements OfflineLibrary {
  const EmptyOfflineLibrary();

  @override
  OfflineEntry? readyEntry(String itemId) => null;

  @override
  String filePath(OfflineEntry entry, String name) =>
      throw ArgumentError.value(name, 'name', 'nessun titolo scaricato');

  @override
  OfflineEntry? nextEpisode(OfflineEntry entry) => null;

  @override
  OfflineEntry? previousEpisode(OfflineEntry entry) => null;

  @override
  String? assetPath(String url) => null;
}

/// I titoli scaricati. Chi lo sostituisce tenga lo stesso oggetto mentre un
/// download avanza: tutte le immagini a schermo seguono questo provider.
final offlineLibraryProvider =
    Provider<OfflineLibrary>((ref) => const EmptyOfflineLibrary());

/// Indirizzo `file://` di un percorso assoluto. Va bene a tutti i motori:
/// - media_kit lo riporta a un percorso (su Windows con `\\?\`);
/// - `sub-add` di mpv lo decodifica da sé;
/// - Media3 legge `Uri.path` già decodificato: un percorso nudo con `#` o `%`
///   si romperebbe.
String localFileUrl(String path, {@visibleForTesting bool? windows}) =>
    Uri.file(path, windows: windows).toString();

/// Come riprodurre [entry] dal disco: lo stesso piano di
/// [PlaybackService.prepare] in direct play, senza header né sessione del
/// server. Gli indici delle tracce valgono come lì.
///
/// Nel piano il `DeliveryUrl` di un sottotitolo salvato è già l'indirizzo del
/// suo file. Un sottotitolo che non si può mostrare dal disco
/// ([playsLocally]) non viene scelto.
///
/// Lancia se [entry] non è preparata o se i suoi dati non sono validi.
PlaybackPlan offlinePlaybackPlan(
  OfflineLibrary library,
  OfflineEntry entry, {
  Duration start = Duration.zero,
  int? audioIndex,
  int? subtitleIndex,
}) {
  final json = entry.sourceJson;
  final video = entry.videoFile;
  if (json == null || video == null) {
    throw StateError('titolo scaricato non preparato');
  }
  final source = MediaSourceInfo.fromJson({
    ...json,
    'MediaStreams': [
      for (final stream in json['MediaStreams'] as List? ?? const [])
        if (stream is Map<String, dynamic>)
          stream['DeliveryUrl'] == null
              ? stream
              : {
                  ...stream,
                  'DeliveryUrl':
                      _savedFileUrl(library, entry, stream['DeliveryUrl']),
                },
    ],
  });
  PlaybackPlan plan(int? subtitle) => PlaybackPlan(
        itemId: entry.itemId,
        method: PlayMethod.directPlay,
        mediaSource: source,
        playSessionId: null,
        source: VideoSource(
          url: localFileUrl(library.filePath(entry, video)),
          start: start,
        ),
        audioIndex: chosenTrack(audioIndex, source.defaultAudioStreamIndex),
        subtitleIndex: subtitle,
      );
  final wanted = plan(
      chosenTrack(subtitleIndex, source.defaultSubtitleStreamIndex));
  return playsLocally(wanted, wanted.subtitleIndex) ? wanted : plan(null);
}

/// `null` se [name] non è il nome di un file della cartella (per esempio un
/// indirizzo del server rimasto lì).
String? _savedFileUrl(OfflineLibrary library, OfflineEntry entry, Object? name) {
  if (name is! String) return null;
  try {
    return localFileUrl(library.filePath(entry, name));
  } on ArgumentError {
    return null;
  }
}

/// `true` se il sottotitolo [index] di un piano locale si mostra senza
/// passare allo streaming: è nel file, oppure ha un indirizzo suo. Quelli che
/// il server può solo bruciare nel video no.
bool playsLocally(PlaybackPlan plan, int? index) {
  if (index == null) return true;
  final stream = plan.mediaSource.stream(index);
  if (stream == null) return true;
  if (plan.burnsIn(index)) return false;
  return !stream.isExternal || stream.deliveredExternally;
}

/// Gli episodi pronti prima e dopo [current] fra [entries], stessa serie e
/// stesso utente:
/// - ordine per stagione e poi per numero; i buchi si saltano;
/// - gli speciali (stagione 0) e gli episodi senza stagione stanno ognuno per
///   conto proprio: da un episodio normale non ci si arriva mai;
/// - un episodio senza numero va in fondo alla sua stagione, per data;
/// - un'altra copia dello stesso episodio non è un vicino.
({OfflineEntry? previous, OfflineEntry? next}) offlineNeighbors(
    Iterable<OfflineEntry> entries, OfflineEntry current) {
  const none = (previous: null, next: null);
  final here = _Episode.of(current);
  if (here == null) return none;
  _Episode? previous;
  _Episode? next;
  for (final entry in entries) {
    if (!entry.ready || entry.id == current.id) continue;
    if (jellyfinIdKey(entry.userId) != jellyfinIdKey(current.userId)) continue;
    final other = _Episode.of(entry);
    if (other == null ||
        other.seriesId != here.seriesId ||
        other.group != here.group ||
        other.sameNumber(here)) {
      continue;
    }
    if (other.compareTo(here) > 0) {
      if (next == null || other.compareTo(next) < 0) next = other;
    } else {
      if (previous == null || other.compareTo(previous) > 0) previous = other;
    }
  }
  return (previous: previous?.entry, next: next?.entry);
}

enum _SeasonGroup { regular, specials, unknown }

/// Un episodio scaricato con quello che serve a metterlo in ordine.
class _Episode implements Comparable<_Episode> {
  _Episode._(this.entry, this.item, this.seriesId);

  /// `null` se non è un episodio di una serie, o se i dati non si leggono.
  static _Episode? of(OfflineEntry entry) {
    try {
      final item = entry.item;
      final seriesId = item.seriesId;
      if (item.kind != ItemKind.episode || seriesId == null) return null;
      return _Episode._(entry, item, jellyfinIdKey(seriesId));
    } on Object {
      return null;
    }
  }

  final OfflineEntry entry;
  final JellyfinItem item;
  final String seriesId;

  int? get _season => item.parentIndexNumber;

  int? get _number => item.indexNumber;

  _SeasonGroup get group => switch (_season) {
        null => _SeasonGroup.unknown,
        0 => _SeasonGroup.specials,
        _ => _SeasonGroup.regular,
      };

  bool sameNumber(_Episode other) =>
      _number != null && _season == other._season && _number == other._number;

  @override
  int compareTo(_Episode other) {
    final order = compareEpisodes(item, other.item);
    // Un ordine sempre uguale anche senza nessun dato.
    return order != 0 ? order : entry.id.compareTo(other.entry.id);
  }
}

int _nullsLast<T extends Comparable<Object?>>(T? a, T? b) {
  if (a == null) return b == null ? 0 : 1;
  if (b == null) return -1;
  return a.compareTo(b);
}

/// L'ordine degli episodi di una serie: stagione, numero, data, nome.
int compareEpisodes(JellyfinItem a, JellyfinItem b) {
  for (final order in [
    _nullsLast<num>(a.parentIndexNumber, b.parentIndexNumber),
    _nullsLast<num>(a.indexNumber, b.indexNumber),
    _nullsLast(a.premiereDate, b.premiereDate),
    a.name.compareTo(b.name),
  ]) {
    if (order != 0) return order;
  }
  return 0;
}
