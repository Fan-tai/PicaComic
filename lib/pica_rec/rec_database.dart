import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:sqlite3/sqlite3.dart';

import 'rec_models.dart';

int _time(DateTime value) => value.microsecondsSinceEpoch;
DateTime _date(Object? value) =>
    DateTime.fromMicrosecondsSinceEpoch(value as int);

final class RecDatabase {
  final Database _db;

  RecDatabase._(this._db);

  factory RecDatabase.inMemory() => RecDatabase.openPath(':memory:');

  factory RecDatabase.openPath(String path) {
    final db = sqlite3.open(path);
    try {
      if (path != ':memory:') db.execute('PRAGMA journal_mode = WAL');
      db.execute('PRAGMA foreign_keys = ON');
      db.execute('''
        CREATE TABLE IF NOT EXISTS comic_snapshots (
          source TEXT NOT NULL, comic_id TEXT NOT NULL, title TEXT NOT NULL,
          author TEXT NOT NULL, cover TEXT NOT NULL, tags TEXT NOT NULL,
          PRIMARY KEY(source, comic_id)
        );
        CREATE TABLE IF NOT EXISTS rec_events (
          id INTEGER PRIMARY KEY, source TEXT NOT NULL, comic_id TEXT NOT NULL,
          type TEXT NOT NULL, created_at INTEGER NOT NULL, weight REAL NOT NULL,
          rating REAL, target TEXT
        );
        CREATE INDEX IF NOT EXISTS events_time ON rec_events(created_at, id);
        CREATE TABLE IF NOT EXISTS reading_sessions (
          id INTEGER PRIMARY KEY, source TEXT NOT NULL, comic_id TEXT NOT NULL,
          created_at INTEGER NOT NULL, page INTEGER NOT NULL, max_page INTEGER,
          dwell_seconds INTEGER NOT NULL, turns INTEGER NOT NULL, reached_end INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS sessions_comic
          ON reading_sessions(source, comic_id, created_at, id);
        CREATE TABLE IF NOT EXISTS watch_later (
          source TEXT NOT NULL, comic_id TEXT NOT NULL, added_at INTEGER NOT NULL,
          PRIMARY KEY(source, comic_id),
          FOREIGN KEY(source, comic_id) REFERENCES comic_snapshots(source, comic_id)
        );
        CREATE TABLE IF NOT EXISTS rec_cooldowns (
          fingerprint TEXT PRIMARY KEY NOT NULL, expires_at INTEGER NOT NULL
        );
      ''');
      return RecDatabase._(db);
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  void _transaction(void Function() write) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      write();
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  static const _upsert = '''
    INSERT INTO comic_snapshots(source, comic_id, title, author, cover, tags)
    VALUES (?, ?, ?, ?, ?, ?)
    ON CONFLICT(source, comic_id) DO UPDATE SET
      title=excluded.title, author=excluded.author, cover=excluded.cover, tags=excluded.tags
  ''';

  List<Object?> _fields(RecComicSnapshot c) =>
      [c.source, c.id, c.title, c.author, c.cover, jsonEncode(c.tags)];

  void upsertSnapshot(RecComicSnapshot comic) =>
      _db.execute(_upsert, _fields(comic));

  void upsertSnapshots(Iterable<RecComicSnapshot> comics) {
    _transaction(() {
      final statement = _db.prepare(_upsert);
      try {
        for (final c in comics) {
          statement.execute(_fields(c));
        }
      } finally {
        statement.dispose();
      }
    });
  }

  RecComicSnapshot _snapshot(Row row) => RecComicSnapshot(
        source: row['source'] as String,
        id: row['comic_id'] as String,
        title: row['title'] as String,
        author: row['author'] as String,
        cover: row['cover'] as String,
        tags: (jsonDecode(row['tags'] as String) as List).cast<String>(),
      );

  RecComicSnapshot? getSnapshot(String source, String id) => _db
      .select('SELECT * FROM comic_snapshots WHERE source=? AND comic_id=?',
          [source, id])
      .map(_snapshot)
      .firstOrNull;

  /// Bounded parameter count even on SQLite builds with a 999 variable limit.
  List<RecComicSnapshot> getSnapshots(String source, Iterable<String> ids) {
    final result = <RecComicSnapshot>[];
    for (final batch in ids.toSet().slices(900)) {
      final marks = List.filled(batch.length, '?').join(',');
      result.addAll(_db.select(
          'SELECT * FROM comic_snapshots WHERE source=? AND comic_id IN ($marks)',
          [source, ...batch]).map(_snapshot));
    }
    return result;
  }

  void addEvent(RecEvent event) {
    _db.execute('''INSERT INTO rec_events
      (source, comic_id, type, created_at, weight, rating, target)
      VALUES (?, ?, ?, ?, ?, ?, ?)''', [
      event.source,
      event.comicId,
      event.type.name,
      _time(event.createdAt),
      event.weight,
      event.rating,
      event.target,
    ]);
  }

  List<RecEvent> recentEvents({int limit = 1000}) => _db
      .select(
          'SELECT * FROM rec_events ORDER BY created_at DESC, id DESC LIMIT ?',
          [limit])
      .map((r) => RecEvent(
            source: r['source'] as String,
            comicId: r['comic_id'] as String,
            type: RecEventType.values.byName(r['type'] as String),
            createdAt: _date(r['created_at']),
            weight: r['weight'] as double,
            rating: r['rating'] as double?,
            target: r['target'] as String?,
          ))
      .toList();

  void logSession(ReadingSessionRecord session) {
    _db.execute('''INSERT INTO reading_sessions
      (source, comic_id, created_at, page, max_page, dwell_seconds, turns, reached_end)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)''', [
      session.source,
      session.comicId,
      _time(session.createdAt),
      session.page,
      session.maxPage,
      session.dwellSeconds,
      session.turns,
      session.reachedEnd ? 1 : 0,
    ]);
  }

  List<ReadingSessionRecord> getSessions({String? source, String? comicId}) {
    final conditions = [
      if (source != null) 'source=?',
      if (comicId != null) 'comic_id=?'
    ];
    final where = conditions.isEmpty ? '' : 'WHERE ${conditions.join(" AND ")}';
    return _db
        .select(
            'SELECT * FROM reading_sessions $where ORDER BY created_at DESC, id DESC',
            [if (source != null) source, if (comicId != null) comicId])
        .map((r) => ReadingSessionRecord(
              source: r['source'] as String,
              comicId: r['comic_id'] as String,
              createdAt: _date(r['created_at']),
              page: r['page'] as int,
              maxPage: r['max_page'] as int?,
              dwellSeconds: r['dwell_seconds'] as int,
              turns: r['turns'] as int,
              reachedEnd: r['reached_end'] == 1,
            ))
        .toList();
  }

  /// Store the snapshot, membership and optional first-save event atomically.
  void upsertWatchLater(WatchLaterItem item, {bool logAddition = false}) {
    _transaction(() {
      final comic = item.comic;
      final newlySaved = logAddition && !isWatchLater(comic.source, comic.id);
      upsertSnapshot(comic);
      _db.execute('''INSERT INTO watch_later(source, comic_id, added_at)
        VALUES (?, ?, ?) ON CONFLICT(source, comic_id) DO UPDATE SET added_at=excluded.added_at''',
          [comic.source, comic.id, _time(item.addedAt)]);
      if (newlySaved) {
        addEvent(RecEvent(
            source: comic.source,
            comicId: comic.id,
            type: RecEventType.watchLater,
            weight: 1.2,
            createdAt: item.addedAt));
      }
    });
  }

  void removeWatchLater(String source, String id) => _db.execute(
      'DELETE FROM watch_later WHERE source=? AND comic_id=?', [source, id]);

  bool isWatchLater(String source, String id) => _db.select(
      'SELECT 1 FROM watch_later WHERE source=? AND comic_id=?',
      [source, id]).isNotEmpty;

  List<WatchLaterItem> listWatchLater() => _db
      .select('''
    SELECT c.*, w.added_at FROM watch_later w JOIN comic_snapshots c USING(source, comic_id)
    ORDER BY w.added_at DESC, w.rowid DESC
  ''')
      .map((r) => WatchLaterItem(_snapshot(r), addedAt: _date(r['added_at'])))
      .toList();

  void setCooldown(String fingerprint, DateTime expiresAt) {
    _db.execute('''INSERT INTO rec_cooldowns(fingerprint, expires_at)
      VALUES (?, ?) ON CONFLICT(fingerprint) DO UPDATE SET expires_at=excluded.expires_at''',
        [fingerprint, _time(expiresAt)]);
  }

  Set<String> activeFingerprints({DateTime? now}) => _db
      .select('SELECT fingerprint FROM rec_cooldowns WHERE expires_at > ?',
          [_time(now ?? DateTime.now())])
      .map((r) => r['fingerprint'] as String)
      .toSet();

  void dispose() => _db.dispose();
}
