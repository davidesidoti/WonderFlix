import 'package:flutter/foundation.dart';

import '../../../core/jellyfin/item_models.dart';
import '../../../core/jellyfin/json_fields.dart';
import '../../../core/offline/offline_models.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../offline_playback.dart';
import 'offline_labels.dart';

/// I dati già letti, per oggetto JSON: durante un download lo stato cambia più
/// volte al secondo, ma i dati dei titoli restano gli stessi oggetti.
final _parsed = Expando<({JellyfinItem? item})>();

/// `null` se manca o non si legge.
JellyfinItem? _read(Map<String, dynamic>? json) {
  if (json == null) return null;
  final known = _parsed[json];
  if (known != null) return known.item;
  JellyfinItem? item;
  try {
    item = JellyfinItem.fromJson(json);
  } on Object {
    item = null;
  }
  _parsed[json] = (item: item);
  return item;
}

/// Una voce con i suoi dati: una illeggibile si vede e si cancella lo stesso.
class DownloadedTitle {
  DownloadedTitle(this.entry)
      : item = _read(entry.itemJson),
        series = _read(entry.seriesJson);

  final OfflineEntry entry;

  /// `null`: dati illeggibili, il titolo non si può guardare da qui.
  final JellyfinItem? item;
  final JellyfinItem? series;

  /// "The Wrestler", o "Chernobyl · 5. Memoria perpetua".
  String get name {
    final item = this.item;
    if (item != null) return offlineTitle(item);
    final name = entry.itemJson['Name'];
    return name is String && name.isNotEmpty ? name : entry.itemId;
  }

  /// Chiave della serie; `null` per un film.
  String? get seriesKey {
    final item = this.item;
    final seriesId = item?.seriesId;
    return item?.kind == ItemKind.episode && seriesId != null
        ? jellyfinIdKey(seriesId)
        : null;
  }

  DateTime get _since => entry.completedAt ?? entry.addedAt;
}

/// Una riga di "Pronti": un film, o una serie con i suoi episodi in ordine.
class DownloadedGroup {
  DownloadedGroup._(this.seriesKey, this.titles);

  /// `null`: un titolo solo.
  final String? seriesKey;
  final List<DownloadedTitle> titles;

  DownloadedTitle get first => titles.first;

  List<OfflineEntry> get entries => [for (final title in titles) title.entry];

  int get bytes => titles.fold(0, (sum, title) => sum + title.entry.totalBytes);

  /// Il titolo del film o della serie.
  String get name {
    if (seriesKey == null) return first.name;
    for (final title in titles) {
      final name = title.item?.seriesName ?? title.series?.name;
      if (name != null && name.isNotEmpty) return name;
    }
    return first.name;
  }

  DateTime get _latest => titles
      .map((title) => title._since)
      .reduce((a, b) => a.isAfter(b) ? a : b);

  /// Gli episodi per stagione: le normali in ordine, poi quelli senza
  /// stagione, poi gli speciali.
  List<DownloadedSeason> get seasons {
    final bySeason = <int?, List<DownloadedTitle>>{};
    for (final title in titles) {
      (bySeason[title.item?.parentIndexNumber] ??= []).add(title);
    }
    int rank(int? number) => switch (number) { null => 1, 0 => 2, _ => 0 };
    final numbers = bySeason.keys.toList()
      ..sort((a, b) {
        final order = rank(a).compareTo(rank(b));
        return order != 0 ? order : (a ?? 0).compareTo(b ?? 0);
      });
    return [
      for (final number in numbers) DownloadedSeason(number, bySeason[number]!),
    ];
  }
}

class DownloadedSeason {
  const DownloadedSeason(this.number, this.titles);

  /// 0: speciali; `null`: non si sa.
  final int? number;
  final List<DownloadedTitle> titles;

  List<OfflineEntry> get entries => [for (final title in titles) title.entry];

  String label(AppLocalizations l) {
    final name = titles.first.entry.itemJson['SeasonName'];
    if (name is String && name.isNotEmpty) return name;
    return switch (number) {
      null => l.detailEpisodes(titles.length),
      0 => l.ratingSpecials,
      final number => l.ratingSeason(number),
    };
  }
}

/// I titoli dell'utente come li mostrano le pagine. Due valori sono uguali se
/// cambia solo quanto è arrivato: quello lo seguono le righe in corso.
@immutable
class DownloadedView {
  const DownloadedView(this.entries);

  final List<OfflineEntry> entries;

  static bool _same(OfflineEntry a, OfflineEntry b) =>
      identical(a, b) ||
      a.id == b.id &&
          a.status == b.status &&
          a.failure == b.failure &&
          a.totalBytes == b.totalBytes &&
          identical(a.itemJson, b.itemJson) &&
          identical(a.seriesJson, b.seriesJson);

  @override
  bool operator ==(Object other) {
    if (other is! DownloadedView) return false;
    if (identical(other.entries, entries)) return true;
    if (other.entries.length != entries.length) return false;
    for (var i = 0; i < entries.length; i++) {
      if (!_same(entries[i], other.entries[i])) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll([for (final entry in entries) entry.id]);

  /// Quelli da finire, nell'ordine in cui si scaricano; in fondo i falliti.
  List<OfflineEntry> get active => [
        for (final entry in entries)
          if (!entry.ready && entry.status != OfflineStatus.failed) entry,
        for (final entry in entries)
          if (!entry.ready && entry.status == OfflineStatus.failed) entry,
      ];

  /// I titoli pronti, dall'ultimo arrivato; una serie conta per il suo
  /// episodio più recente.
  List<DownloadedGroup> get ready {
    final groups = <String, List<DownloadedTitle>>{};
    for (final entry in entries) {
      if (!entry.ready) continue;
      final title = DownloadedTitle(entry);
      (groups[title.seriesKey ?? 'title/${entry.id}'] ??= []).add(title);
    }
    return [
      for (final titles in groups.values)
        DownloadedGroup._(
            titles.first.seriesKey,
            titles.length == 1
                ? titles
                : (titles
                  ..sort((a, b) {
                    final order = compareEpisodes(a.item!, b.item!);
                    return order != 0
                        ? order
                        : a.entry.id.compareTo(b.entry.id);
                  }))),
    ]..sort((a, b) {
        final order = b._latest.compareTo(a._latest);
        return order != 0
            ? order
            : a.first.entry.id.compareTo(b.first.entry.id);
      });
  }

  /// La serie [seriesId], se ha episodi pronti.
  DownloadedGroup? series(String seriesId) {
    final key = jellyfinIdKey(seriesId);
    return ready.where((group) => group.seriesKey == key).firstOrNull;
  }
}

/// Un titolo di "Continua a guardare"; [next]: il prossimo episodio di una
/// serie iniziata, non ancora aperto.
typedef ContinueTitle = ({DownloadedTitle title, bool next});

/// Tra i titoli pronti [groups]: quelli iniziati, dal più recente, poi il
/// prossimo episodio delle serie iniziate che non ne hanno uno a metà.
List<ContinueTitle> continueWatching(
  List<DownloadedGroup> groups,
  UserItemData Function(JellyfinItem item) dataOf,
) {
  final started = <(DateTime?, ContinueTitle)>[];
  final next = <(DateTime?, ContinueTitle)>[];
  for (final group in groups) {
    var halfway = false;
    for (final title in group.titles) {
      final item = title.item;
      if (item == null) continue;
      final data = dataOf(item);
      if (data.playbackPositionTicks <= 0) continue;
      halfway = true;
      started.add((data.lastPlayedDate, (title: title, next: false)));
    }
    if (halfway || group.seriesKey == null) continue;
    final found = _nextEpisode(group, dataOf);
    if (found != null) next.add((found.$1, (title: found.$2, next: true)));
  }
  int latestFirst((DateTime?, ContinueTitle) a, (DateTime?, ContinueTitle) b) {
    final (x, y) = (a.$1, b.$1);
    if (x == null || y == null) return x == y ? 0 : (x == null ? 1 : -1);
    return y.compareTo(x);
  }

  mergeSort(started, compare: latestFirst);
  mergeSort(next, compare: latestFirst);
  return [for (final (_, title) in started.followedBy(next)) title];
}

/// Il primo non visto dopo l'ultimo guardato. Se i visti non sono qui, ma il
/// server aveva detto che la serie è iniziata, il primo non visto. Gli
/// speciali non contano.
(DateTime?, DownloadedTitle)? _nextEpisode(
    DownloadedGroup group, UserItemData Function(JellyfinItem item) dataOf) {
  final episodes = [
    for (final title in group.titles)
      if (title.item case final item? when item.parentIndexNumber != 0)
        (title, dataOf(item)),
  ];
  var last = -1;
  DateTime? watchedAt;
  for (final (index, (_, data)) in episodes.indexed) {
    if (!data.played) continue;
    final at = data.lastPlayedDate;
    if (last < 0 ||
        watchedAt == null ||
        (at != null && !at.isBefore(watchedAt))) {
      last = index;
      watchedAt = at ?? watchedAt;
    }
  }
  if (last < 0) {
    final data = group.titles
        .map((title) => title.series)
        .nonNulls
        .map(dataOf)
        .where((data) => (data.playedPercentage ?? 0) > 0)
        .firstOrNull;
    if (data == null) return null;
    watchedAt = data.lastPlayedDate;
  }
  for (final (title, data) in episodes.skip(last + 1)) {
    if (!data.played) return (watchedAt, title);
  }
  return null;
}
