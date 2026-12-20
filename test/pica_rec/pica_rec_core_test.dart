import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/pica_rec/rec_database.dart';
import 'package:pica_comic/pica_rec/rec_models.dart';
import 'package:pica_comic/pica_rec/rec_scorer.dart';
import 'package:pica_comic/pica_rec/tag_normalizer.dart';
import 'package:pica_comic/pica_rec/watch_later_store.dart';
import 'package:sqlite3/sqlite3.dart';

RecComicSnapshot comic(
  String id, {
  String source = RecSource.jm,
  String title = '风中的小故事',
  String author = '',
  List<String> tags = const [],
}) =>
    RecComicSnapshot(
        source: source,
        id: id,
        title: title,
        author: author,
        tags: tags,
        cover: 'cover/$id');

RecEvent feedback(RecEventType type,
        {double? rating, String? target, double weight = 1}) =>
    RecEvent(
        source: 'jm',
        comicId: 'seed',
        type: type,
        rating: rating,
        target: target,
        weight: weight);

void main() {
  final now = DateTime(2026, 1, 1);
  final seed = comic('seed', tags: ['纯爱']);
  final similar = RecCandidate(comic('match', tags: ['vanilla']));
  final normalizer = TagNormalizer({
    'female': {'milf': '熟女', 'maid': '女仆'},
    'male': {'maid': '女仆'},
  });
  final scorer = RecScorer(normalizer);
  double affinity(RecProfile profile) =>
      scorer.rank([similar], profile: profile).single.score;

  group('SQLite and watch later', () {
    late RecDatabase db;
    setUp(() => db = RecDatabase.inMemory());
    tearDown(() => db.dispose());

    test('batch, replacement, source isolation, immutable tags', () {
      final tags = ['tag,1', '"quoted"'];
      final other = comic('seed', source: 'picacg', tags: tags);
      tags.clear();
      expect(() => other.tags.add('new'), throwsUnsupportedError);
      db.upsertSnapshots(
          [seed, other, for (var i = 0; i < 901; i++) comic('$i')]);
      db.upsertSnapshot(comic('seed', title: "it's new"));
      expect(db.getSnapshot('jm', 'seed')!.title, "it's new");
      expect(db.getSnapshot('picacg', 'seed')!.tags, ['tag,1', '"quoted"']);
      expect(db.getSnapshot('ehentai', 'seed'), isNull);
      expect(db.getSnapshots('jm', []), isEmpty);
      expect(
          db.getSnapshots(
              'jm', ['seed', 'seed', for (var i = 0; i < 901; i++) '$i']),
          hasLength(902));
    });

    test('failed batch is rolled back', () {
      Iterable<RecComicSnapshot> broken() sync* {
        yield seed;
        throw StateError('interrupted');
      }

      expect(() => db.upsertSnapshots(broken()), throwsStateError);
      expect(db.getSnapshot('jm', 'seed'), isNull);
    });

    test('event order, sessions and cooldown expiry', () {
      db.addEvent(RecEvent(
          source: 'jm',
          comicId: 'seed',
          type: RecEventType.ehRating,
          rating: 4.5,
          createdAt: now));
      db.addEvent(RecEvent(
          source: 'jm',
          comicId: 'seed',
          type: RecEventType.dislikeTag,
          target: 'tag',
          weight: 2,
          createdAt: now));
      final latest = db.recentEvents(limit: 1).single;
      expect(latest.target, 'tag');
      expect(latest.weight, 2);
      expect(latest.createdAt, now);
      expect(db.recentEvents().last.rating, 4.5);
      db.logSession(ReadingSessionRecord(
          source: 'jm',
          comicId: 'seed',
          reachedEnd: true,
          dwellSeconds: 60,
          turns: 8,
          page: 4,
          maxPage: 5,
          createdAt: now));
      db.logSession(ReadingSessionRecord(source: 'nhentai', comicId: 'seed'));
      final session = db.getSessions(source: 'jm', comicId: 'seed').single;
      expect(
          [session.page, session.maxPage, session.turns, session.dwellSeconds],
          [4, 5, 8, 60]);
      expect(session.reachedEnd, isTrue);
      expect(session.createdAt, now);
      expect(db.getSessions(), hasLength(2));
      expect(db.getSessions(comicId: 'absent'), isEmpty);
      db.setCooldown('a', now);
      db.setCooldown('b', now);
      db.setCooldown('b', now.add(const Duration(seconds: 1)));
      expect(db.activeFingerprints(now: now), {'b'});
      expect(db.activeFingerprints(now: now.add(const Duration(seconds: 1))),
          isEmpty);
    });

    test('WAL database reopens with saved snapshots', () {
      final folder = Directory.systemTemp.createTempSync('pica_rec_test_');
      addTearDown(() => folder.deleteSync(recursive: true));
      final path = '${folder.path}/db.sqlite';
      final first = RecDatabase.openPath(path);
      try {
        first.upsertWatchLater(WatchLaterItem(seed, addedAt: now));
      } finally {
        first.dispose();
      }
      final raw = sqlite3.open(path);
      try {
        expect(raw.select('PRAGMA journal_mode').single.values.single, 'wal');
      } finally {
        raw.dispose();
      }
      final second = RecDatabase.openPath(path);
      addTearDown(second.dispose);
      expect(second.listWatchLater().single.addedAt, now);
      expect(second.listWatchLater().single.comic.cover, 'cover/seed');
    });

    test('one tap save, update, remove and toggle', () {
      final store = WatchLaterStore(db);
      store.add(seed);
      store.add(comic('seed', title: 'new title'));
      expect(store.contains('jm', 'seed'), isTrue);
      expect(store.contains('picacg', 'seed'), isFalse);
      expect(store.listAll().single.comic.title, 'new title');
      final event = db.recentEvents().single;
      expect(event.type, RecEventType.watchLater);
      expect(event.weight, 1.2);
      expect(event.key, seed.key);
      expect(store.toggle(seed), isFalse);
      expect(store.listAll(), isEmpty);
      expect(store.toggle(seed), isTrue);
      store.remove('jm', 'seed');
      expect(db.isWatchLater('jm', 'seed'), isFalse);
      expect(db.recentEvents(), hasLength(2));
    });

    test('dusty recovery excludes finished, saved, dismissed and duplicates',
        () {
      final store = WatchLaterStore(db);
      store.add(seed);
      final result = store.findDustyHistoryCandidates([
        for (var i = -1; i <= 4; i++)
          LegacyHistoryRow(comic: comic('$i'), page: i),
        LegacyHistoryRow(comic: comic('0'), page: 1),
        LegacyHistoryRow(comic: comic('short'), page: 3, maxPage: 4),
        LegacyHistoryRow(comic: seed, page: 1),
        for (final id in ['fav', 'done', 'skip'])
          LegacyHistoryRow(comic: comic(id), page: 2),
      ], saved: {
        'jm:fav'
      }, finished: {
        'jm:done'
      }, dismissed: {
        'jm:skip'
      });
      expect(result.map((row) => row.page), [0, 1, 2, 3]);
      expect(db.recentEvents(), hasLength(1));
    });
  });

  group('normalization', () {
    test('real asset and ambiguous namespaces', () {
      final real = TagNormalizer.fromJsonString(
          File('assets/tags.json').readAsStringSync());
      expect(real.normalizeTag('纯爱'), 'vanilla');
      expect(real.normalizeTag('Vanilla'), 'vanilla');
      expect(real.normalizeTag('熟女'), 'female:milf');
      expect(real.normalizeTag('人妻'), isNot('female:milf'));
      expect(normalizer.normalizeTag('女仆'), '女仆');
      expect(normalizer.normalizeTag('female： 女僕'), 'female:maid');
      expect(normalizer.normalizeTag('maid'), 'maid');
      expect(normalizer.normalizeTag('純愛'), 'vanilla');
      expect(normalizeText('學園の戀愛  黒髪と櫻花・漫畫圖集'), '学园の恋爱 黑发と樱花・漫画图集');
    });

    test('translator credits never supply the artist, even with a member name',
        () {
      expect(parseComicTitle('[汉化组(小江)] 故事').artist, isNull);
      expect(parseComicTitle('【翻譯(太郎)】[社團(秋)] 故事').artist, '秋');
    });

    test('credits, noisy subtitles and three fingerprint tiers', () {
      const title = '(C102) 【漢化組】 [Circle (Alice)] 風中的小故事 [翻譯]';
      final parsed = parseComicTitle(title);
      expect(parsed.group, 'circle');
      expect(parsed.artist, 'alice');
      expect(parsed.core, '风中的小故事');
      expect(parseComicTitle('【作者】題名').artist, '作者');
      for (final credit in [
        '汉化组',
        '翻译：tom',
        '嵌字',
        'Pixiv ID 42',
        '32Pages',
        '24 pages',
        'Uploader: name'
      ]) {
        expect(cleanAuthor(credit), isNull, reason: credit);
      }
      expect(
          normalizer.features(
              comic('u', source: 'ehentai', author: 'user42', title: '春夏秋')),
          {'字/春夏', '字/夏秋'});
      final fp = normalizer.fingerprints(
          comic('a', title: title, source: 'ehentai', author: 'uploader'));
      expect(fp.all, {'ehentai:a', '风中的小故事|alice', '风中的小故事'});
      expect(normalizer.fingerprints(comic('b', title: '12345')).all, {'jm:b'});
      expect(
          normalizer
              .fingerprints(comic('b', title: '短篇', tags: ['artist:Alice']))
              .coreArtist,
          '短篇|alice');
    });

    test('AI and compilation boundaries', () {
      for (final text in [
        'AI',
        '[ai generated]',
        'AI生成',
        'AI绘图',
        'ai繪畫',
        'Stable Diffusion',
        'NovelAI'
      ]) {
        expect(detectAiOrCompilation(text).isAi, isTrue, reason: text);
      }
      for (final text in [
        'maid',
        'braid',
        'tail',
        'daily',
        'saimin',
        'email',
        'maiden',
        'braid生成'
      ]) {
        expect(detectAiOrCompilation(text).isAi, isFalse, reason: text);
      }
      for (final text in ['合集', '圖包', '套图', '打包', 'CG集', 'Collection']) {
        expect(detectAiOrCompilation(text).isCompilation, isTrue, reason: text);
      }
      expect(detectAiOrCompilation('recollection').isCompilation, isFalse);
    });
  });
  group('feedback and scoring', () {
    test('legacy 0..3 always neutral, including completed short titles', () {
      for (final page in [0, 1, 2, 3, 4, 74, 75, 100]) {
        for (final max in [null, 0, 4, 100]) {
          final profile = scorer.buildProfile(history: [
            LegacyHistoryRow(comic: seed, page: page, maxPage: max),
          ]);
          final positive =
              page > 3 && max != null && max > 0 && page >= max * .75;
          expect(affinity(profile), positive ? 1 : 0, reason: '$page/$max');
        }
      }
    });

    test('independent session thresholds and explicit signals', () {
      for (final (page, end, seconds, turns, positive) in [
        (0, false, 59, 8, false),
        (0, false, 60, 7, false),
        (74, false, 0, 1, false),
        (75, false, 0, 0, true),
        (0, true, 0, 0, true),
        (0, false, 60, 8, true),
      ]) {
        final session = ReadingSessionRecord(
            source: 'jm',
            comicId: 'seed',
            page: page,
            maxPage: 100,
            reachedEnd: end,
            dwellSeconds: seconds,
            turns: turns);
        expect(
            affinity(
                scorer.buildProfile(snapshots: [seed], sessions: [session])),
            positive ? 1 : 0);
      }
      for (final type in [
        RecEventType.favorite,
        RecEventType.imageFavorite,
        RecEventType.like,
        RecEventType.watchLater,
        RecEventType.readingComplete,
        RecEventType.ehRating
      ]) {
        expect(
            affinity(scorer.buildProfile(
                snapshots: [seed], events: [feedback(type, rating: 4)])),
            1);
      }
      expect(
          affinity(scorer.buildProfile(
              snapshots: [seed],
              events: [feedback(RecEventType.ehRating, rating: 3.5)])),
          0);
    });

    test('only explicit dislikes penalize, with local Beta smoothing', () {
      for (final type in [
        RecEventType.notInterested,
        RecEventType.earlyExitDislike,
        RecEventType.dislikeTag
      ]) {
        final event = feedback(type, target: '纯爱');
        final once = scorer.buildProfile(snapshots: [seed], events: [event]);
        expect(affinity(once), closeTo(-1 / 18, 1e-9));
        final many = scorer
            .buildProfile(snapshots: [seed], events: List.filled(100, event));
        expect(affinity(many), inExclusiveRange(-.5, affinity(once)));
        expect(
            scorer
                .rank([
                  RecCandidate(comic('other', tags: ['风景']))
                ], profile: many)
                .single
                .score,
            0);
      }
      final artist = scorer.buildProfile(
          snapshots: [seed],
          events: [feedback(RecEventType.dislikeArtist, target: 'Alice')]);
      expect(affinity(artist), 0);
      expect(
          scorer
              .rank([RecCandidate(comic('other', author: 'alice'))],
                  profile: artist)
              .single
              .score,
          isNegative);
    });

    test(
        'MyTags uses normalized features, preserves labels and avoids spillover',
        () {
      final profile = scorer.buildProfile(snapshots: [
        seed
      ], events: [
        feedback(RecEventType.like),
        feedback(RecEventType.dislikeTag, target: '熟女'),
        feedback(RecEventType.dislikeArtist, target: 'artist:alice')
      ]);
      expect(
          scorer.classifyTagHighlights(
              ['純愛', 'female:milf', '人妻', 'artist:Alice'], profile),
          {
            '純愛': TagHighlightLevel.preferred,
            'female:milf': TagHighlightLevel.softAvoid,
            '人妻': TagHighlightLevel.neutral,
            'artist:Alice': TagHighlightLevel.softAvoid,
          });
    });

    test('negative evidence tempers a like without claiming a preferred tag',
        () {
      final profile = scorer.buildProfile(snapshots: [
        seed
      ], events: [
        feedback(RecEventType.like),
        feedback(RecEventType.dislikeTag, target: '纯爱', weight: 2),
      ]);
      final result = scorer.rank([similar], profile: profile).single;
      expect(result.score, inExclusiveRange(0, 1));
      expect(result.reasons, ['探索新作品']);
      expect(scorer.classifyTagHighlights(['vanilla'], profile)['vanilla'],
          TagHighlightLevel.softAvoid);
    });

    test('unit TF-IDF, double artist weight and title fallback', () {
      final profile = scorer.buildProfile(snapshots: [
        comic('seed', tags: ['纯爱'], author: 'artist1')
      ], events: [
        feedback(RecEventType.like)
      ]);
      final rare = 1 + math.log(3 / 2);
      expect(
          affinity(profile), closeTo(1 / math.sqrt(1 + 4 * rare * rare), 1e-9));
      final fallback = scorer.buildProfile(
          snapshots: [comic('seed')], events: [feedback(RecEventType.like)]);
      final result =
          scorer.rank([RecCandidate(comic('b'))], profile: fallback).single;
      expect(result.score, closeTo(1, 1e-9));
      expect(result.reasons, ['标题相似']);
      // A newer snapshot can have a different feature set under the same key.
      expect(
          scorer.rank([RecCandidate(seed)], profile: fallback).single.score, 0);
    });

    test('AI modes include tag detection, cap and compilation-only visibility',
        () {
      final candidates = [
        RecCandidate(comic('1', title: 'maid', tags: ['other:ai generated'])),
        RecCandidate(comic('2', title: '图包')),
        RecCandidate(comic('3', title: 'AI合集')),
        RecCandidate(comic('4', title: 'daily')),
      ];
      Map<String, double> scores(AiFilterMode mode) => {
            for (final r in scorer.rank(candidates,
                profile: scorer.buildProfile(), aiMode: mode))
              r.candidate.comic.id: r.score,
          };
      expect(scores(AiFilterMode.downrank),
          {'1': -.45, '2': -.35, '3': -.65, '4': 0});
      expect(scores(AiFilterMode.normal), {'1': 0, '2': 0, '3': 0, '4': 0});
      expect(scores(AiFilterMode.hide), {'2': 0, '4': 0});
    });

    test('MMR prioritizes novelty on ties and honors cooldowns', () {
      final candidates = [
        similar,
        RecCandidate(seed),
        RecCandidate(comic('b', tags: ['demo']))
      ];
      final ranked = scorer.rank(candidates, profile: scorer.buildProfile());
      expect(ranked.map((r) => r.candidate.comic.id), ['match', 'b', 'seed']);
      expect(
          scorer
              .rank(candidates,
                  profile: scorer.buildProfile(),
                  cooldowns: {'jm:match', 'jm:seed'})
              .single
              .candidate
              .comic
              .id,
          'b');
      expect(
          scorer.rank(candidates,
              profile: scorer.buildProfile(), cooldowns: {'风中的小故事'}),
          isEmpty);
    });

    test('artist cap is limited to first twenty, explanations stay short', () {
      final candidates = [
        for (var i = 0; i < 3; i++)
          RecCandidate(comic('a$i', author: 'alice', tags: ['vanilla'])),
        for (var i = 0; i < 18; i++)
          RecCandidate(comic('b$i', author: 'other$i')),
      ];
      final profile = scorer.buildProfile(
          snapshots: [seed], events: [feedback(RecEventType.like)]);
      final results = scorer.rank(candidates, profile: profile, limit: 21);
      expect(results, hasLength(21));
      expect(results.take(20).where((r) => r.candidate.comic.author == 'alice'),
          hasLength(2));
      expect(results.last.candidate.comic.author, 'alice');
      expect(results.first.reasons.first, contains('偏好标签'));
      expect(
          results.every((r) => r.reasons.isNotEmpty && r.reasons.length <= 2),
          isTrue);
    });
  });
}
