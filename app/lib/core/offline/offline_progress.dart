import '../jellyfin/item_models.dart';

/// Dove si è arrivati in un titolo guardato dal dispositivo, da mandare al
/// server quando risponde (spec offline §7).
class OfflineProgress {
  const OfflineProgress({
    required this.itemId,
    required this.positionTicks,
    required this.played,
    required this.at,
    this.percentage,
  });

  /// Le stesse regole di Jellyfin (`UserDataManager.UpdatePlayState`, valori
  /// predefiniti): sotto il 5% nessun punto di ripresa, oltre il 90% visto.
  /// [watched]: segnato come visto da chi guarda, a qualunque punto.
  factory OfflineProgress.of(
    String itemId, {
    required Duration position,
    required Duration? runtime,
    required DateTime at,
    bool watched = false,
  }) {
    final total = runtime?.inMicroseconds ?? 0;
    final percentage =
        total <= 0 ? null : position.inMicroseconds / total * 100;
    final played = watched || (percentage != null && percentage > 90);
    final resumable =
        !played && position > Duration.zero && (percentage ?? 100) >= 5;
    return OfflineProgress(
      itemId: itemId,
      positionTicks: resumable ? durationToTicks(position) : 0,
      percentage: resumable ? percentage : null,
      played: played,
      at: at.toUtc(),
    );
  }

  factory OfflineProgress.fromJson(Map<String, dynamic> json) =>
      OfflineProgress(
        itemId: json['itemId'] as String,
        positionTicks: json['positionTicks'] as int,
        percentage: (json['percentage'] as num?)?.toDouble(),
        played: json['played'] as bool,
        at: DateTime.parse(json['at'] as String),
      );

  final String itemId;

  /// 0: nessun punto di ripresa.
  final int positionTicks;
  final double? percentage;

  /// `false` vuol dire "non finito questa volta", non "da vedere": un titolo
  /// già visto lo resta.
  final bool played;

  /// Quando lo si guardava.
  final DateTime at;

  /// [current] dopo questa visione.
  UserItemData applyTo(UserItemData current) => UserItemData(
        played: played || current.played,
        isFavorite: current.isFavorite,
        playbackPositionTicks: positionTicks,
        playedPercentage: percentage,
        unplayedItemCount: current.unplayedItemCount,
        lastPlayedDate: at,
        playCount: current.playCount,
      );

  Map<String, dynamic> toJson() => {
        'itemId': itemId,
        'positionTicks': positionTicks,
        'percentage': ?percentage,
        'played': played,
        'at': at.toIso8601String(),
      };
}
