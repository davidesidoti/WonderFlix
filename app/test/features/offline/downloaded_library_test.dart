import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/jellyfin/item_models.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/features/offline/ui/downloaded_library.dart';
import 'package:wonderflix/l10n/gen/app_localizations.dart';

import '../../support/offline_pages_fakes.dart';

DateTime _day(int day) => DateTime.utc(2026, 12, day);

UserItemData _saved(JellyfinItem item) => item.userData;

void main() {
  final l = lookupAppLocalizations(const Locale('it'));

  List<(String, bool)> resume(List<OfflineEntry> entries) => [
        for (final (:title, :next)
            in continueWatching(DownloadedView(entries).ready, _saved))
          (title.entry.itemId, next),
      ];

  test('pronti: le serie raggruppate, prima gli ultimi arrivati', () {
    final ready = DownloadedView([
      pageEntry('m1', ready: _day(10)),
      pageEntry('e2', seriesId: 's1', episode: 2, ready: _day(9)),
      pageEntry('m2', ready: _day(12)),
      pageEntry('e1', seriesId: 's1', episode: 1, ready: _day(11)),
      pageEntry('e3', seriesId: 's1', episode: 3, status: OfflineStatus.queued),
    ]).ready;

    expect([for (final group in ready) group.name],
        ['Titolo m2', 'Chernobyl', 'Titolo m1']);
    // Gli episodi in ordine, solo quelli pronti.
    expect([for (final title in ready[1].titles) title.entry.itemId],
        ['e1', 'e2']);
    expect(ready[1].bytes, 2 * gb);
  });

  test('stagioni in ordine, in fondo gli speciali', () {
    final series = DownloadedView([
      pageEntry('sp', seriesId: 's1', season: 0, episode: 1),
      pageEntry('b1', seriesId: 's1', season: 2, episode: 1),
      pageEntry('x', seriesId: 's1', season: null),
      pageEntry('a10', seriesId: 's1', season: 1, episode: 10),
      pageEntry('a9', seriesId: 's1', season: 1, episode: 9),
    ]).series('s1')!;

    expect([for (final season in series.seasons) season.label(l)],
        ['Stagione 1', 'Stagione 2', '1 episodio', 'Speciali']);
    expect([for (final t in series.seasons.first.titles) t.entry.itemId],
        ['a9', 'a10']);
  });

  test('la serie si trova con e senza trattini', () {
    const id = '0123456789abcdef0123456789abcdef';
    final view =
        DownloadedView([pageEntry('e1', seriesId: id, episode: 1)]);
    expect(view.series('01234567-89ab-cdef-0123-456789abcdef'), isNotNull);
    expect(view.series('altra'), isNull);
  });

  test('in corso: nell\'ordine della coda, i falliti in fondo', () {
    final view = DownloadedView([
      pageEntry('a', status: OfflineStatus.failed),
      pageEntry('b', status: OfflineStatus.running),
      pageEntry('c'),
      pageEntry('d', status: OfflineStatus.paused),
    ]);
    expect([for (final entry in view.active) entry.itemId], ['b', 'd', 'a']);
  });

  test('due viste sono uguali se cambia solo quanto è arrivato', () {
    final entry = pageEntry('a', status: OfflineStatus.running);
    final other = pageEntry('b');
    final view = DownloadedView([entry, other]);
    expect(DownloadedView([entry.copyWith(receivedBytes: 5), other]), view);
    expect(
        DownloadedView([entry.copyWith(status: OfflineStatus.paused), other]),
        isNot(view));
    expect(DownloadedView([entry]), isNot(view));
  });

  test('una voce illeggibile resta nell\'elenco, con il nome che ha', () {
    final ready = DownloadedView([
      brokenEntry('x', name: 'Rotto'),
      brokenEntry('y'),
      pageEntry('m1'),
    ]).ready;
    expect({for (final group in ready) group.name},
        {'Rotto', 'y', 'Titolo m1'});
    expect(continueWatching(ready, _saved), isEmpty);
  });

  group('continua a guardare', () {
    test('prima gli iniziati, dal più recente, poi i prossimi episodi', () {
      expect(
        resume([
          pageEntry('m1', position: 30, lastPlayed: _day(1)),
          pageEntry('m2', position: 30, lastPlayed: _day(5)),
          pageEntry('m3'),
          pageEntry('e1',
              seriesId: 's1', episode: 1, played: true, lastPlayed: _day(9)),
          pageEntry('e2', seriesId: 's1', episode: 2),
        ]),
        [('m2', false), ('m1', false), ('e2', true)],
      );
    });

    test('il prossimo è il primo non visto dopo l\'ultimo guardato', () {
      expect(
        resume([
          pageEntry('e1', seriesId: 's1', episode: 1),
          pageEntry('e2',
              seriesId: 's1', episode: 2, played: true, lastPlayed: _day(2)),
          pageEntry('e3',
              seriesId: 's1', episode: 3, played: true, lastPlayed: _day(1)),
          pageEntry('e4', seriesId: 's1', episode: 4),
        ]),
        [('e4', true)],
      );
    });

    test('con un episodio a metà niente prossimo; finita, niente', () {
      expect(
        resume([
          pageEntry('e1', seriesId: 's1', episode: 1, played: true),
          pageEntry('e2', seriesId: 's1', episode: 2, position: 20),
          pageEntry('e3', seriesId: 's1', episode: 3),
          pageEntry('f1', seriesId: 's2', episode: 1, played: true),
        ]),
        [('e2', false)],
      );
    });

    test('visti non scaricati: vale quello che aveva detto il server', () {
      OfflineEntry episode(String id, String series, int number,
              [double? percentage]) =>
          pageEntry(id, seriesId: series, episode: number, seriesUserData: {
            'PlayedPercentage': ?percentage,
          });
      expect(
        resume([
          episode('e3', 's1', 3, 40),
          episode('e4', 's1', 4, 40),
          episode('f1', 's2', 1),
        ]),
        [('e3', true)],
      );
    });

    test('uno speciale non è mai il prossimo', () {
      expect(
        resume([
          pageEntry('e1', seriesId: 's1', episode: 1, played: true),
          pageEntry('sp', seriesId: 's1', season: 0, episode: 1),
        ]),
        isEmpty,
      );
    });
  });
}
