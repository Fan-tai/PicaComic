abstract final class RecSource {
  static const picacg = 'picacg';
  static const jm = 'jm';
  static const ehentai = 'ehentai';
  static const htmanga = 'htmanga';
  static const nhentai = 'nhentai';
  static const active = {picacg, jm, ehentai, htmanga, nhentai};
}

final class RecComicSnapshot {
  final String source;
  final String id;
  final String title;
  final String author;
  final String cover;
  final List<String> tags;

  RecComicSnapshot({
    required this.source,
    required this.id,
    required this.title,
    this.author = '',
    this.cover = '',
    Iterable<String> tags = const [],
  }) : tags = List.unmodifiable(tags);

  String get key => '$source:$id';
}

enum RecEventType {
  favorite,
  imageFavorite,
  like,
  ehRating,
  watchLater,
  readingComplete,
  notInterested,
  earlyExitDislike,
  dislikeTag,
  dislikeArtist,
}

final class RecEvent {
  final String source;
  final String comicId;
  final RecEventType type;
  final DateTime createdAt;
  final double weight;
  final double? rating;

  /// Only the named tag or artist is affected by a targeted dislike.
  final String? target;

  RecEvent({
    required this.source,
    required this.comicId,
    required this.type,
    DateTime? createdAt,
    this.weight = 1,
    this.rating,
    this.target,
  }) : createdAt = createdAt ?? DateTime.now();

  String get key => '$source:$comicId';
}

bool _atLeastThreeQuarters(int page, int? maxPage) =>
    maxPage != null && maxPage > 0 && page * 4 >= maxPage * 3;

/// A projection of History that doesn't require starting the app.
final class LegacyHistoryRow {
  final RecComicSnapshot comic;
  final int page;
  final int? maxPage;

  const LegacyHistoryRow(
      {required this.comic, required this.page, this.maxPage});

  bool get finished => _atLeastThreeQuarters(page, maxPage);
  bool get isPositive => page > 3 && finished;
}

final class ReadingSessionRecord {
  final String source;
  final String comicId;
  final DateTime createdAt;
  final int page;
  final int? maxPage;
  final int dwellSeconds;
  final int turns;
  final bool reachedEnd;

  ReadingSessionRecord({
    required this.source,
    required this.comicId,
    DateTime? createdAt,
    this.page = 0,
    this.maxPage,
    this.dwellSeconds = 0,
    this.turns = 0,
    this.reachedEnd = false,
  }) : createdAt = createdAt ?? DateTime.now();

  String get key => '$source:$comicId';
  bool get isPositive =>
      reachedEnd ||
      _atLeastThreeQuarters(page, maxPage) ||
      (dwellSeconds >= 60 && turns >= 8);
}

final class WatchLaterItem {
  final RecComicSnapshot comic;
  final DateTime addedAt;

  WatchLaterItem(this.comic, {DateTime? addedAt})
      : addedAt = addedAt ?? DateTime.now();
}

enum AiFilterMode { downrank, normal, hide }

enum TagHighlightLevel { preferred, neutral, softAvoid }

final class RecCandidate {
  final RecComicSnapshot comic;
  const RecCandidate(this.comic);
}

final class ScoredCandidate {
  final RecCandidate candidate;
  final double score;
  final List<String> reasons;

  ScoredCandidate(this.candidate, this.score, Iterable<String> reasons)
      : reasons = List.unmodifiable(reasons);
}
