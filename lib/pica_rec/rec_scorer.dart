import 'dart:math' as math;

import 'rec_models.dart';
import 'tag_normalizer.dart';

typedef _Vector = Map<String, double>;

/// Built once per feedback change. IDF depends on the candidate pool and
/// is computed at ranking time, so highlights do not depend on that pool.
final class RecProfile {
  final _documents = <String, Set<String>>{};
  final _weights = <String, double>{};
  final _positive = <String, double>{};
  final _negative = <String, double>{};

  RecProfile._();

  void _like(String key, Set<String> terms, double weight) {
    _documents[key] = terms;
    _increment(_weights, key, weight);
    for (final term in terms) {
      _increment(_positive, term, weight);
    }
  }

  TagHighlightLevel _highlight(String key) {
    final p = _positive[key] ?? 0;
    final n = _negative[key] ?? 0;
    if (n > p) return TagHighlightLevel.softAvoid;
    if (p > n) return TagHighlightLevel.preferred;
    return TagHighlightLevel.neutral;
  }

  // Beta(4,4) prior. Measure the increase in dislike probability over
  // the same positive evidence with zero explicit dislikes.
  double _penalty(String term) {
    final n = _negative[term] ?? 0;
    if (n == 0) return 0;
    final total = 8 + (_positive[term] ?? 0);
    return (4 + n) / (total + n) - 4 / total;
  }
}

void _increment(_Vector counts, String key, double amount) {
  counts[key] = (counts[key] ?? 0) + amount;
}

final class RecScorer {
  final TagNormalizer normalizer;

  const RecScorer(this.normalizer);

  RecProfile buildProfile({
    Iterable<RecComicSnapshot> snapshots = const [],
    Iterable<RecEvent> events = const [],
    Iterable<ReadingSessionRecord> sessions = const [],
    Iterable<LegacyHistoryRow> history = const [],
  }) {
    final profile = RecProfile._();
    final lookup = {
      for (final row in history) row.comic.key: row.comic,
      for (final comic in snapshots) comic.key: comic,
    };
    final cache = <String, Set<String>>{};
    Set<String> terms(String key) => cache.putIfAbsent(key, () {
          final comic = lookup[key];
          return comic == null ? <String>{} : normalizer.features(comic);
        });

    void like(String key, double weight) {
      if (terms(key).isNotEmpty) profile._like(key, terms(key), weight);
    }

    for (final row in history) {
      if (row.isPositive) like(row.comic.key, 1);
    }
    for (final session in sessions) {
      if (session.isPositive) like(session.key, 1);
    }
    for (final event in events) {
      final weight = event.weight.abs();
      if (weight == 0 || !weight.isFinite) continue;
      switch (event.type) {
        case RecEventType.favorite:
        case RecEventType.imageFavorite:
        case RecEventType.like:
        case RecEventType.watchLater:
        case RecEventType.readingComplete:
          like(event.key, weight);
        case RecEventType.ehRating:
          if ((event.rating ?? 0) >= 4) like(event.key, weight);
        case RecEventType.notInterested:
        case RecEventType.earlyExitDislike:
          for (final term in terms(event.key)) {
            _increment(profile._negative, term, weight);
          }
        case RecEventType.dislikeTag:
        case RecEventType.dislikeArtist:
          var target = normalizeText(event.target ?? '');
          if (target.isEmpty) continue;
          if (event.type == RecEventType.dislikeArtist &&
              !target.startsWith('artist:')) {
            target = 'artist:$target';
          }
          _increment(
              profile._negative, normalizer.normalizeTag(target), weight);
      }
    }
    return profile;
  }

  /// Keys preserve the caller's MyTags labels for display.
  Map<String, TagHighlightLevel> classifyTagHighlights(
    Iterable<String> tags,
    RecProfile profile,
  ) {
    return {
      for (final tag in tags)
        tag: profile._highlight(normalizer.normalizeTag(tag))
    };
  }

  List<ScoredCandidate> rank(
    Iterable<RecCandidate> candidates, {
    required RecProfile profile,
    AiFilterMode aiMode = AiFilterMode.downrank,
    int limit = 20,
    Set<String> cooldowns = const {},
  }) {
    if (limit <= 0) return [];
    final docs = {...profile._documents};
    final pool = <String, _Entry>{};
    for (final candidate in candidates) {
      final comic = candidate.comic;
      if (pool.containsKey(comic.key)) continue;
      final flags =
          detectAiOrCompilation([comic.title, ...comic.tags].join(' '));
      if (aiMode == AiFilterMode.hide && flags.isAi) continue;
      final metadata = normalizer.analyzeComic(comic);
      if (cooldowns.isNotEmpty &&
          metadata.fingerprints.all.any(cooldowns.contains)) {
        continue;
      }
      final penalty = aiMode == AiFilterMode.downrank
          ? math.min(0.65,
              (flags.isAi ? 0.45 : 0.0) + (flags.isCompilation ? 0.35 : 0.0))
          : 0.0;
      final terms = metadata.terms;
      pool[comic.key] = _Entry(candidate, terms, penalty);
      // A refreshed listing may differ from its historical snapshot.
      docs[comic.key] = {...?docs[comic.key], ...terms};
    }
    if (pool.isEmpty) return [];

    final df = <String, int>{};
    for (final terms in docs.values) {
      for (final term in terms) {
        df[term] = (df[term] ?? 0) + 1;
      }
    }
    final idf = {
      for (final e in df.entries)
        e.key: (1 + math.log((docs.length + 1) / (e.value + 1))) *
            (e.key.startsWith('artist:') ? 2.0 : 1.0),
    };
    _Vector vector(Set<String> terms) =>
        _unit({for (final term in terms) term: idf[term]!});

    final taste = <String, double>{};
    profile._documents.forEach((key, terms) {
      final weight = profile._weights[key]!;
      vector(terms).forEach((term, v) => _increment(taste, term, weight * v));
    });
    _unit(taste);

    for (final entry in pool.values) {
      entry.vector = vector(entry.terms);
      // Only the strongest matching dislike counts. Extra unrelated tags
      // cannot amplify it, and no dislike removes a candidate.
      final dislike = entry.terms.map(profile._penalty).fold(0.0, math.max);
      entry.score = _dot(taste, entry.vector) - dislike - entry.contentPenalty;
    }
    // Do not describe a neutral or avoided MyTag as a preference.
    taste.removeWhere(
        (key, _) => profile._highlight(key) != TagHighlightLevel.preferred);
    return _greedy(pool.values.toList(), taste, limit);
  }
}

_Vector _unit(_Vector vector) {
  final length = math.sqrt(_dot(vector, vector));
  if (length > 0) vector.updateAll((key, v) => v / length);
  return vector;
}

double _dot(_Vector a, _Vector b) {
  if (a.length > b.length) return _dot(b, a);
  double sum = 0;
  for (final term in a.entries) {
    sum += term.value * (b[term.key] ?? 0);
  }
  return sum;
}

final class _Entry {
  final RecCandidate candidate;
  final Set<String> terms;
  final double contentPenalty;
  late final _Vector vector;
  late final double score;
  double maxSimilarity = 0;
  late final artists = terms.where((t) => t.startsWith('artist:')).toList();

  _Entry(this.candidate, this.terms, this.contentPenalty);

  List<String> reasons(_Vector taste) {
    final matches = terms.where(taste.containsKey).toList();
    double contribution(String t) => taste[t]! * vector[t]!;
    matches.sort((a, b) => contribution(b).compareTo(contribution(a)));
    final result = <String>{};
    for (final term in matches) {
      if (term.startsWith('artist:')) {
        result.add('偏好作者 · ${term.substring(7)}');
      } else if (term.startsWith('字/')) {
        result.add('标题相似');
      } else {
        result.add('偏好标签 · ${term.split(':').last}');
      }
      if (result.length == 2) break;
    }
    return result.isEmpty ? ['探索新作品'] : result.toList();
  }
}

/// Incremental MMR. Each remaining vector is compared only with the latest
/// selection. Ties preserve input order. Report relevance before diversity.
List<ScoredCandidate> _greedy(List<_Entry> pool, _Vector taste, int limit) {
  final selected = <ScoredCandidate>[];
  final counts = <String, int>{};
  while (pool.isNotEmpty && selected.length < limit) {
    double best = double.negativeInfinity;
    _Entry? next;
    for (final entry in pool) {
      if (selected.length < 20 &&
          entry.artists.any((a) => (counts[a] ?? 0) >= 2)) {
        continue;
      }
      final mmr = 0.8 * entry.score - 0.2 * entry.maxSimilarity;
      if (mmr > best) {
        best = mmr;
        next = entry;
      }
    }
    if (next == null) break;
    pool.remove(next);
    selected
        .add(ScoredCandidate(next.candidate, next.score, next.reasons(taste)));
    for (final artist in next.artists) {
      counts[artist] = (counts[artist] ?? 0) + 1;
    }
    if (selected.length == limit) break;
    for (final entry in pool) {
      entry.maxSimilarity =
          math.max(entry.maxSimilarity, _dot(entry.vector, next.vector));
    }
  }
  return selected;
}
