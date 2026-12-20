import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'rec_database.dart';
import 'rec_models.dart';
import 'rec_scorer.dart';
import 'tag_normalizer.dart';
import 'watch_later_store.dart';

bool shouldPromptEarlyExit({
  required int maxPageSeen,
  required int dwellSec,
  required bool reachedEnd,
  required bool fav,
  required bool watchLater,
}) =>
    maxPageSeen >= 1 &&
    maxPageSeen <= 5 &&
    dwellSec >= 3 &&
    !reachedEnd &&
    !fav &&
    !watchLater;

/// A read-only projection. Never replay legacy data into the events table.
class RecLibrary {
  final List<LegacyHistoryRow> history;
  final List<RecComicSnapshot> favorites;
  final List<RecComicSnapshot> imageFavorites;

  const RecLibrary(
      {this.history = const [],
      this.favorites = const [],
      this.imageFavorites = const []});

  factory RecLibrary.read() {
    final history = HistoryManager();
    final favorites = LocalFavoritesManager();
    return RecLibrary(
      history: [
        if (history.isInitialized)
          for (final h in history.getAll())
            if (RecSource.active.contains(h.type.name))
              LegacyHistoryRow(
                  comic: RecComicSnapshot(
                    source: h.type.name,
                    id: h.target,
                    title: h.title,
                    cover: h.cover,
                    author: h.type == HistoryType.picacg ||
                            h.type == HistoryType.jmComic
                        ? h.subtitle
                        : '',
                  ),
                  page: h.page,
                  maxPage: h.maxPage)
      ],
      favorites: [
        if (favorites.isInitialized)
          for (final item in favorites.allComics().map((e) => e.comic).toSet())
            if (RecSource.active
                .contains(item.type.comicType.name.toLowerCase()))
              RecComicSnapshot(
                  source: item.type.comicType.name.toLowerCase(),
                  id: item.target,
                  title: item.name,
                  author: item.author,
                  cover: item.coverPath,
                  tags: item.tags)
      ],
      imageFavorites: [
        if (history.isInitialized)
          for (final image in ImageFavoriteManager.getAll())
            if (image.id.indexOf('-') > 0 &&
                RecSource.active
                    .contains(image.id.split('-').first.toLowerCase()))
              RecComicSnapshot(
                  source: image.id.split('-').first.toLowerCase(),
                  id: image.id.substring(image.id.indexOf('-') + 1),
                  title: image.title)
      ],
    );
  }
}

typedef RecTaste = ({
  RecProfile profile,
  List<RecComicSnapshot> seeds,
  Set<String> excluded,
});

class RecRuntime {
  static final instance = RecRuntime(
    database: RecDatabase.openPath('${App.dataPath}/pica_rec.db'),
    readLibrary: RecLibrary.read,
    preferences: SharedPreferences.getInstance,
  );

  RecRuntime(
      {required this.database,
      TagNormalizer? normalizer,
      this.readLibrary = _empty,
      this.preferences})
      : watchLater = WatchLaterStore(database),
        _normalizer = normalizer;

  static RecLibrary _empty() => const RecLibrary();
  static const _prefKey = 'pica_rec.aiMode';
  final RecDatabase database;
  final WatchLaterStore watchLater;
  final RecLibrary Function() readLibrary;
  final Future<SharedPreferences> Function()? preferences;
  final version = ValueNotifier(0);
  AiFilterMode _aiMode = AiFilterMode.downrank;
  AiFilterMode get aiMode => _aiMode;
  TagNormalizer? _normalizer;
  late final RecScorer scorer;
  late final Future<void> ready = _initialize();

  Future<void> _initialize() async {
    final name = (await preferences?.call())?.getString(_prefKey);
    _aiMode = AiFilterMode.values.where((m) => m.name == name).firstOrNull ??
        AiFilterMode.downrank;
    _normalizer ??= await compute(TagNormalizer.fromJsonString,
        await rootBundle.loadString('assets/tags.json'));
    scorer = RecScorer(_normalizer!);
  }

  Future<void> setAiMode(AiFilterMode mode) async {
    await ready;
    if (_aiMode == mode) return;
    _aiMode = mode;
    version.value++;
    await (await preferences?.call())?.setString(_prefKey, mode.name);
  }

  void toggleWatchLater(RecComicSnapshot comic) {
    watchLater.toggle(database.getSnapshot(comic.source, comic.id) ?? comic);
    version.value++;
  }

  void like(RecComicSnapshot comic) {
    database.addEvent(RecEvent(
        source: comic.source, comicId: comic.id, type: RecEventType.like));
    version.value++;
  }

  Future<void> dismiss(RecComicSnapshot comic, String reason,
      {bool earlyExit = false}) async {
    await ready;
    final full = database.getSnapshot(comic.source, comic.id) ?? comic;
    database.upsertSnapshot(full);
    final isNeutralSeen = !earlyExit && reason == '看过';
    if (!isNeutralSeen) {
      database.addEvent(RecEvent(
          source: full.source,
          comicId: full.id,
          type: earlyExit
              ? RecEventType.earlyExitDislike
              : RecEventType.notInterested,
          target: reason));
    }
    final expires = DateTime.now()
        .add(Duration(days: isNeutralSeen ? 90 : 14));
    for (final key in {
      ...scorer.normalizer.fingerprints(full).all,
      ...scorer.normalizer.fingerprints(comic).all
    }) {
      database.setCooldown(key, expires);
    }
    version.value++;
  }

  List<RecComicSnapshot> dustyHistory() {
    final library = readLibrary();
    final rows = watchLater.findDustyHistoryCandidates(library.history,
        saved: {...library.favorites, ...library.imageFavorites}
            .map((c) => c.key)
            .toSet(),
        dismissed: database.activeFingerprints(),
        finished: {
          for (final s in database.getSessions())
            if (s.isPositive) s.key
        });
    return rows.map((r) => r.comic).toList();
  }

  RecTaste taste() {
    final library = readLibrary();
    final sessions = database.getSessions();
    final events = database.recentEvents();
    final saved = <String, RecComicSnapshot>{
      for (final c in library.imageFavorites) c.key: c,
      for (final c in library.favorites) c.key: c,
    };
    final read = library.history.where((row) => row.page > 3).toList();
    final excluded = <String>{
      ...saved.keys,
      for (final row in read) row.comic.key,
      for (final s in sessions)
        if (s.isPositive || s.page > 3) s.key,
    };
    final positive = <String>{
      for (final e in events)
        if (e.type == RecEventType.like ||
            e.type == RecEventType.readingComplete ||
            e.type == RecEventType.watchLater ||
            e.type == RecEventType.favorite ||
            e.type == RecEventType.imageFavorite ||
            (e.type == RecEventType.ehRating && (e.rating ?? 0) >= 4))
          e.key,
      for (final s in sessions)
        if (s.isPositive) s.key,
      ...saved.keys,
      for (final row in read)
        if (row.isPositive) row.comic.key,
    };
    final snapshots = <String, RecComicSnapshot>{
      for (final row in read) row.comic.key: row.comic,
      ...saved,
    };
    final keys = {...excluded, ...positive, for (final e in events) e.key};
    for (final source in RecSource.active) {
      final ids = keys
          .where((k) => k.startsWith('$source:'))
          .map((k) => k.substring(source.length + 1));
      for (final c in database.getSnapshots(source, ids)) {
        // Quick reading can leave a title-only snapshot. Preserve any
        // richer metadata still available from the legacy library.
        final old = snapshots[c.key];
        snapshots[c.key] = old == null
            ? c
            : RecComicSnapshot(
                source: c.source,
                id: c.id,
                title: c.title,
                author: c.author.isEmpty ? old.author : c.author,
                cover: c.cover.isEmpty ? old.cover : c.cover,
                tags: c.tags.isEmpty ? old.tags : c.tags,
              );
      }
    }
    for (final (items, type) in [
      (library.favorites, RecEventType.favorite),
      (library.imageFavorites, RecEventType.imageFavorite),
    ]) {
      final seen = <String>{};
      for (final c in items) {
        if (seen.add(c.key)) {
          events.add(RecEvent(source: c.source, comicId: c.id, type: type));
        }
      }
    }
    final profile = scorer.buildProfile(
        snapshots: snapshots.values,
        events: events,
        sessions: sessions,
        history: read);
    return (
      profile: profile,
      seeds: positive
          .map((k) => snapshots[k])
          .whereType<RecComicSnapshot>()
          .toList(),
      excluded: {
        ...excluded,
        ...database.activeFingerprints(),
        for (final key in excluded)
          if (snapshots[key] case final c?)
            ...scorer.normalizer.fingerprints(c).all
      }
    );
  }

  void dispose() {
    version.dispose();
    database.dispose();
  }
}
