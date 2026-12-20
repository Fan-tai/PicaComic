import 'dart:async';
import 'dart:math';

import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart' show isBlocked;
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_models.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/nhentai_network/tag_settings.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';

import 'multi_search_service.dart';
import 'rec_models.dart';
import 'rec_runtime.dart';
import 'rec_scorer.dart';
import 'tag_normalizer.dart';

enum RecallChannel { radar, tags, watched, explore }

class RecallRequest {
  final String source;
  final RecallChannel channel;
  final String keyword;
  final bool highLikes;

  const RecallRequest(this.source, this.channel,
      {this.keyword = '', this.highLikes = false});

  int? get minStars => source == RecSource.ehentai ? 4 : null;
  String get path => channel == RecallChannel.watched ? '/watched' : '/';
  Uri ehUri(String base) =>
      Uri.parse(base).replace(path: path, queryParameters: {
        if (keyword.isNotEmpty) 'f_search': keyword,
        'f_srdd': '$minStars',
      });
}

typedef RecallFetcher = Future<List<RecComicSnapshot>> Function(
    RecallRequest request);

class RecRecaller {
  RecRecaller(
      {this.fetcher = _fetch,
      this.timeout = const Duration(seconds: 8),
      this.throttle = const Duration(milliseconds: 350)});

  final RecallFetcher fetcher;
  final Duration timeout;
  final Duration throttle;
  static const weights = {
    RecSource.picacg: 2,
    RecSource.jm: 2,
    RecSource.ehentai: 2,
    RecSource.htmanga: 1,
    RecSource.nhentai: 1
  };

  // Use co-occurring tags, never a synthetic pair from unrelated works.
  List<RecallRequest> plan(
    RecTaste taste,
    RecScorer scorer, {
    Iterable<String> sources = RecSource.active,
    bool ehLoggedIn = false,
    int rotation = 0,
  }) {
    final radar = <String, int>{};
    final df = <String, int>{};
    final docs = <List<String>>[];
    final labels = <String, String>{};
    for (final c in taste.seeds) {
      final group = parseComicTitle(c.title).group;
      final terms = {
        ...scorer.normalizer.features(c),
        if (group != null) 'group:$group'
      };
      final tags = <String>[];
      for (final term in terms) {
        if (term.startsWith('artist:') || term.startsWith('group:')) {
          radar[term] = (radar[term] ?? 0) + 1;
        } else if (!term.startsWith('字/') &&
            !term.startsWith('language:') &&
            !term.startsWith('reclass:') &&
            term.isNotEmpty) {
          tags.add(term);
          df[term] = (df[term] ?? 0) + 1;
        }
      }
      for (final tag in c.tags) {
        labels.putIfAbsent(
            scorer.normalizer.normalizeTag(tag), () => tag.split(':').last);
      }
      docs.add(tags);
    }
    final highlights = scorer
        .classifyTagHighlights([...radar.keys, ...df.keys], taste.profile);
    bool avoided(String t) => highlights[t] == TagHighlightLevel.softAvoid;
    final artists = radar.keys.where((t) => !avoided(t)).toList()
      ..sort((a, b) => radar[b]!.compareTo(radar[a]!));
    double idf(String t) => 1 + log((docs.length + 1) / (df[t]! + 1));
    final combos = <(String, String?), double>{};
    for (final tags in docs) {
      tags.removeWhere(avoided);
      if (tags.isEmpty) continue;
      tags.sort((a, b) => df[a]!.compareTo(df[b]!));
      final second = tags.elementAtOrNull(1);
      combos[(tags.first, second)] =
          idf(tags.first) + (second == null ? 0 : idf(second));
    }
    final pairs = combos.keys.toList()
      ..sort((a, b) => combos[b]!.compareTo(combos[a]!));

    final requests = <RecallRequest>[];
    for (final source in weights.keys.where(sources.contains)) {
      String query(String term) {
        final parts = term.split(':');
        if (source != RecSource.ehentai && source != RecSource.nhentai) {
          return labels[term] ?? parts.last.split(' | ').first;
        }
        return formatTagSuggestionInsert(source, parts.last.split(' | ').first,
            namespace: parts.length == 2 ? parts.first : null);
      }

      if (artists.isNotEmpty) {
        requests.add(RecallRequest(source, RecallChannel.radar,
            keyword: query(artists[rotation % min(artists.length, 8)])));
      }
      if (source == RecSource.ehentai && ehLoggedIn) {
        requests
            .add(const RecallRequest(RecSource.ehentai, RecallChannel.watched));
      }
      if (pairs.isNotEmpty) {
        final pair = pairs[rotation % min(pairs.length, 8)];
        final keyword =
            [query(pair.$1), if (pair.$2 != null) query(pair.$2!)].join(' ');
        requests
            .add(RecallRequest(source, RecallChannel.tags, keyword: keyword));
        if (source == RecSource.jm || source == RecSource.picacg) {
          requests.add(RecallRequest(source, RecallChannel.tags,
              keyword: keyword, highLikes: true));
        }
      }
      requests.add(RecallRequest(source, RecallChannel.explore));
    }
    return requests;
  }

  // Parallel across providers, serial within each one. A stalled provider
  // gets one timeout, not another full timeout for each remaining query.
  Future<List<RecComicSnapshot>> _load(List<RecallRequest> requests) async {
    final batches = <List<RecComicSnapshot>>[];
    final elapsed = Stopwatch()..start();
    var hasNewest = false;
    for (final request in requests) {
      if (request.highLikes && !hasNewest) continue;
      if (request.channel == RecallChannel.explore &&
          batches.any((batch) => batch.length >= 10)) {
        break;
      }
      if (request != requests.first) await Future<void>.delayed(throttle);
      final remaining = timeout - elapsed.elapsed;
      if (remaining <= Duration.zero) break;
      try {
        final batch = await fetcher(request).timeout(remaining);
        if (request.channel == RecallChannel.tags && !request.highLikes) {
          hasNewest = batch.isNotEmpty;
        }
        batches.add(batch);
      } on TimeoutException {
        break;
      } catch (_) {
        // Search may fail independently of the home page.
      }
    }
    return [
      for (var i = 0; i < 24; i++)
        for (final batch in batches)
          if (i < batch.length) batch[i]
    ];
  }

  Future<List<RecComicSnapshot>> recall(
    RecTaste taste,
    RecScorer scorer, {
    Iterable<String>? sources,
    bool? ehLoggedIn,
    int rotation = 0,
  }) async {
    final requests = plan(taste, scorer,
        sources: sources ?? ComicSource.sources.map((s) => s.key).toList(),
        ehLoggedIn:
            ehLoggedIn ?? ComicSource.find(RecSource.ehentai)?.isLogin == true,
        rotation: rotation);
    final groups = <String, List<RecallRequest>>{};
    for (final r in requests) {
      (groups[r.source] ??= []).add(r);
    }
    final batches = await Future.wait(groups.values.map(_load));
    final pool = <RecComicSnapshot>[];
    for (var round = 0; round < 16; round++) {
      for (final (i, source) in groups.keys.indexed) {
        final weight = weights[source]!;
        pool.addAll(batches[i].skip(round * weight).take(weight));
      }
    }
    return pool;
  }

  List<ScoredCandidate> rank(Iterable<RecComicSnapshot> pool, RecTaste taste,
      RecScorer scorer, AiFilterMode mode,
      {int limit = 30}) {
    final seen = {...taste.excluded};
    final candidates = <RecCandidate>[];
    for (final c in pool) {
      if (mode == AiFilterMode.hide &&
          detectAiOrCompilation([c.title, ...c.tags].join(' ')).isAi) {
        continue;
      }
      final keys = scorer.normalizer.fingerprints(c).all;
      if (!keys.any(seen.contains)) candidates.add(RecCandidate(c));
      seen.addAll(keys);
    }
    return scorer.rank(candidates,
        profile: taste.profile, aiMode: mode, limit: limit);
  }

  static Future<List<RecComicSnapshot>> _fetch(RecallRequest request) async {
    final source = request.source;
    final home = request.channel == RecallChannel.explore;
    final keyword = request.keyword;
    final Iterable<BaseComic> comics;
    // The interactive search loaders append to search history. Use their
    // underlying read endpoints for background recall.
    switch (source) {
      case RecSource.picacg:
        final api = PicacgNetwork();
        comics = (await (home
                ? api.getLatest(1)
                : api.search(keyword, request.highLikes ? 'ld' : 'dd', 1)))
            .data;
      case RecSource.jm:
        final api = JmNetwork();
        if (home) {
          comics = (await api.getLatest(1)).data;
        } else {
          final query = Uri.encodeQueryComponent(keyword);
          final order =
              request.highLikes ? ComicsOrder.maxLikes : ComicsOrder.latest;
          final result = await api
              .get('${api.baseUrl}/search?&search_query=$query&o=$order');
          final rows = result.data['content'] as List;
          comics = [
            for (final row in rows.whereType<Map>())
              if (row['id'] != null && row['name'] != null)
                JmComicBrief('${row['id']}', row['author'] ?? '', row['name'],
                    row['description'] ?? '', [
                  for (final key in ['category', 'category_sub'])
                    if (row[key] case {'id': final id, 'title': String title})
                      ComicCategoryInfo('$id', title)
                ])
          ];
        }
      case RecSource.ehentai:
        final api = EhNetwork();
        comics =
            (await api.getGalleries(request.ehUri(api.ehBaseUrl).toString()))
                .data
                .galleries;
      case RecSource.htmanga:
        final api = HtmangaNetwork();
        comics = home
            ? (await api.getHomePage()).data.comics.expand((c) => c)
            : (await api.getComicList(
                    '${HtmangaNetwork.baseUrl}/search/?q=${Uri.encodeComponent(keyword)}&f=_all&s=create_time_DESC&syn=yes',
                    1,
                    searchPage: true))
                .data;
      case RecSource.nhentai:
        final api = NhentaiNetwork();
        comics = home
            ? (await api.getHomePage(1)).data.latest
            : (await api.searchQuery(
                    NhentaiTagSettings.applyDefaultExcludes(keyword),
                    1,
                    NhentaiSort.recent))
                .data;
      default:
        return [];
    }
    return [
      for (final comic in comics)
        if (isBlocked(comic) == null)
          RecComicSnapshot(
              source: source,
              id: comic.id,
              title: comic.title,
              author: source == RecSource.picacg || source == RecSource.jm
                  ? comic.subTitle
                  : '',
              cover: comic.cover,
              tags: comic.tags)
    ];
  }
}
