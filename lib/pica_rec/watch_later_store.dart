import 'rec_database.dart';
import 'rec_models.dart';

final class WatchLaterStore {
  final RecDatabase _db;

  const WatchLaterStore(this._db);

  void add(RecComicSnapshot comic) =>
      _db.upsertWatchLater(WatchLaterItem(comic), logAddition: true);

  void remove(String source, String id) => _db.removeWatchLater(source, id);

  bool contains(String source, String id) => _db.isWatchLater(source, id);

  /// Returns the new membership.
  bool toggle(RecComicSnapshot comic) {
    if (contains(comic.source, comic.id)) {
      remove(comic.source, comic.id);
      return false;
    }
    add(comic);
    return true;
  }

  List<WatchLaterItem> listAll() => _db.listWatchLater();

  /// Keys use source:id. Recovery is opt-in and never writes feedback.
  List<LegacyHistoryRow> findDustyHistoryCandidates(
    Iterable<LegacyHistoryRow> history, {
    Set<String> saved = const {},
    Set<String> dismissed = const {},
    Set<String> finished = const {},
  }) {
    final excluded = {
      ...saved,
      ...dismissed,
      ...finished,
      for (final item in listAll()) item.comic.key,
      for (final row in history)
        if (row.finished) row.comic.key,
    };
    return [
      for (final row in history)
        if (row.page >= 0 && row.page <= 3 && excluded.add(row.comic.key)) row,
    ];
  }
}
