import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/pica_rec/rec_database.dart';
import 'package:pica_comic/pica_rec/rec_explore_page.dart';
import 'package:pica_comic/pica_rec/rec_models.dart';
import 'package:pica_comic/pica_rec/rec_recaller.dart';
import 'package:pica_comic/pica_rec/rec_runtime.dart';
import 'package:pica_comic/pica_rec/tag_normalizer.dart';
import 'package:shared_preferences/shared_preferences.dart';

RecComicSnapshot comic(String id,
        {String source = 'jm',
        String? title,
        String author = '',
        List<String> tags = const []}) =>
    RecComicSnapshot(
        source: source, id: id, title: title ?? id, author: author, tags: tags);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('runtime loads the bundled tag dictionary on first use', () async {
    final runtime = RecRuntime(database: RecDatabase.inMemory());
    addTearDown(runtime.dispose);
    await runtime.ready;
    expect(runtime.scorer.normalizer.normalizeTag('female:女仆装'), 'female:maid');
  });

  group('runtime and recall', () {
    late RecRuntime runtime;
    late RecLibrary library;
    setUp(() async {
      library = const RecLibrary();
      runtime = RecRuntime(
          database: RecDatabase.inMemory(),
          normalizer: TagNormalizer({}),
          readLibrary: () => library);
      await runtime.ready;
    });
    tearDown(() => runtime.dispose());

    test('short legacy visits are neutral even at 100%, recovery is opt-in',
        () {
      library = RecLibrary(history: [
        for (var page = 0; page <= 3; page++)
          LegacyHistoryRow(
              comic: comic('h$page', author: 'Writer', tags: ['sun']),
              page: page,
              maxPage: 3)
      ]);
      final taste = runtime.taste();
      expect(taste.seeds, isEmpty);
      expect(taste.excluded, isEmpty);
      expect(runtime.dustyHistory().map((c) => c.id), ['h0', 'h1', 'h2']);
      final recaller = RecRecaller();
      final plan = recaller.plan(taste, runtime.scorer);
      expect(plan.map((r) => r.source), RecSource.active.toList());
      expect(plan.every((r) => r.channel == RecallChannel.explore), isTrue);
      expect(
          recaller
              .rank([
                comic('h2', tags: ['sun'])
              ], taste, runtime.scorer, runtime.aiMode)
              .single
              .score,
          0);
      expect(runtime.database.recentEvents(), isEmpty);
    });

    test('watch later and like preserve full detail, version and profile', () {
      final detail = comic('a', tags: ['river', 'sun']);
      runtime.database.upsertSnapshot(detail);
      runtime.toggleWatchLater(comic('a'));
      expect(runtime.watchLater.listAll().single.comic.tags, detail.tags);
      expect(runtime.taste().seeds.single.id, 'a');
      runtime.toggleWatchLater(detail);
      expect(runtime.watchLater.contains('jm', 'a'), isFalse);
      runtime.like(detail);
      expect(runtime.version.value, 3);
      expect(runtime.database.recentEvents().map((e) => e.type),
          [RecEventType.like, RecEventType.watchLater]);
    });

    test(
        'quick reads keep favorite metadata and explicit exits alone add dislikes',
        () async {
      final c = comic('quick');
      library = RecLibrary(favorites: [
        comic('quick', author: 'Artist', tags: ['rain'])
      ]);
      runtime.database.upsertSnapshot(c);
      runtime.database.logSession(ReadingSessionRecord(
        source: c.source,
        comicId: c.id,
        page: 2,
        maxPage: 20,
        dwellSeconds: 12,
        turns: 1,
      ));
      final seed = runtime.taste().seeds.single;
      expect(seed.tags, ['rain']);
      expect(seed.author, 'Artist');
      expect(runtime.database.recentEvents(), isEmpty);
      expect(runtime.database.activeFingerprints(), isEmpty);
      await runtime.dismiss(comic('other'), '不合胃口', earlyExit: true);
      expect(runtime.database.recentEvents().single.type,
          RecEventType.earlyExitDislike);
      expect(runtime.database.activeFingerprints(), contains('jm:other'));
    });

    test('seen dismissal cools down for 90 days without logging dislike',
        () async {
      await runtime.dismiss(comic('seen_id'), '看过');
      expect(runtime.database.recentEvents(), isEmpty);
      expect(runtime.database.activeFingerprints(), contains('jm:seen_id'));
      expect(
          runtime.database.activeFingerprints(
              now: DateTime.now().add(const Duration(days: 30))),
          contains('jm:seen_id'));
    });

    test('AI preference survives reopening the runtime', () async {
      SharedPreferences.setMockInitialValues({});
      RecRuntime open() => RecRuntime(
          database: RecDatabase.inMemory(),
          normalizer: TagNormalizer({}),
          preferences: SharedPreferences.getInstance);
      final first = open();
      await first.ready;
      expect(first.aiMode, AiFilterMode.downrank);
      await first.setAiMode(AiFilterMode.hide);
      first.dispose();
      final second = open();
      await second.ready;
      expect(second.aiMode, AiFilterMode.hide);
      second.dispose();
    });

    test(
        'radar rotates credits, rare pair beats common tags, mixed sort and EH URLs',
        () {
      library = RecLibrary(favorites: [
        comic('one',
            title: '[Circle (Writer)] Moon', tags: ['common', 'red', 'green']),
        comic('two', tags: ['common']),
      ]);
      final recaller = RecRecaller();
      final taste = runtime.taste();
      final plan = recaller.plan(taste, runtime.scorer, ehLoggedIn: true);
      for (final source in RecSource.active) {
        final tags = plan.where(
            (r) => r.source == source && r.channel == RecallChannel.tags);
        expect(tags.map((r) => r.highLikes),
            ['jm', 'picacg'].contains(source) ? [false, true] : [false]);
        expect(tags.first.keyword, contains('red'));
        expect(tags.first.keyword, contains('green'));
        expect(tags.first.keyword, isNot(contains('common')));
      }
      final eh = plan.where((r) => r.source == 'ehentai');
      expect(
          eh
              .singleWhere((r) => r.channel == RecallChannel.watched)
              .ehUri('https://example.org')
              .path,
          '/watched');
      for (final r in eh) {
        expect(r.minStars, 4);
        expect(r.ehUri('https://example.org').queryParameters['f_srdd'], '4');
      }
      final other = recaller.plan(taste, runtime.scorer, rotation: 1);
      expect(other.any((r) => r.path == '/watched'), isFalse);
      expect([
        for (final p in [plan, other])
          p
              .firstWhere((r) =>
                  r.source == 'ehentai' && r.channel == RecallChannel.radar)
              .keyword
      ], unorderedEquals(['artist:writer', 'group:circle']));
    });

    test('failed newest search falls back to explore, never a likes-only feed',
        () async {
      library = RecLibrary(favorites: [
        comic('seed', tags: ['rain', 'snow'])
      ]);
      final requests = <RecallRequest>[];
      final recaller = RecRecaller(
          throttle: Duration.zero,
          fetcher: (r) async {
            requests.add(r);
            if (r.channel == RecallChannel.tags) throw StateError('offline');
            return [comic('latest')];
          });
      final pool = await recaller
          .recall(runtime.taste(), runtime.scorer, sources: ['jm']);
      expect(requests.any((r) => r.highLikes), isFalse);
      expect(requests.last.channel, RecallChannel.explore);
      expect(pool.single.id, 'latest');
    });

    test(
        'timeouts isolate providers and weighted recall honors enabled sources',
        () async {
      final requests = <RecallRequest>[];
      final recaller = RecRecaller(
          timeout: const Duration(milliseconds: 15),
          throttle: Duration.zero,
          fetcher: (r) async {
            requests.add(r);
            if (r.source == 'jm') {
              return Completer<List<RecComicSnapshot>>().future;
            }
            if (r.source == 'nhentai') throw StateError('offline');
            return [for (var i = 0; i < 25; i++) comic('$i', source: r.source)];
          });
      final pool = await recaller.recall(runtime.taste(), runtime.scorer,
          sources: ['jm', 'picacg', 'htmanga', 'nhentai', 'disabled']);
      expect(requests.length, 4);
      expect(pool.take(6).map((c) => c.source),
          ['picacg', 'picacg', 'htmanga', 'picacg', 'picacg', 'htmanga']);
    });

    test(
        'three fingerprint tiers, read and both favorite types, cooldown and AI',
        () async {
      library = RecLibrary(history: [
        LegacyHistoryRow(comic: comic('read'), page: 4, maxPage: 9)
      ], favorites: [
        comic('saved')
      ], imageFavorites: [
        comic('image')
      ]);
      final first = comic('one', title: '小雨', author: 'A');
      final long = comic('two', title: 'another title');
      await runtime.dismiss(comic('bad', title: 'long rejected title'), '画风不喜');
      final pool = [
        first,
        comic('one', title: 'variant'),
        comic('x', source: 'picacg', title: '小雨', author: 'A'),
        long,
        comic('y', title: '[other] Another Title'),
        comic('read'),
        comic('saved'),
        comic('image'),
        comic('ai', title: 'AI drawing'),
        comic('z', source: 'nhentai', title: 'long rejected title'),
      ];
      final recaller = RecRecaller();
      final taste = runtime.taste();
      expect(taste.seeds.map((c) => c.id), unorderedEquals(['saved', 'image']));
      expect(
          recaller
              .rank(pool, taste, runtime.scorer, AiFilterMode.hide)
              .map((s) => s.candidate.comic.id),
          unorderedEquals(['one', 'two']));
      expect(
          runtime.database.activeFingerprints(
              now: DateTime.now().add(const Duration(days: 13))),
          contains('jm:bad'));
      expect(
          runtime.database.activeFingerprints(
              now: DateTime.now().add(const Duration(days: 15))),
          isEmpty);
      expect(runtime.database.recentEvents().single.type,
          RecEventType.notInterested);
    });

    test(
        'early exit requires 1..5 seen, at least three seconds and no completion or save',
        () {
      bool prompt(int page,
              {int dwell = 3,
              bool end = false,
              bool fav = false,
              bool saved = false}) =>
          shouldPromptEarlyExit(
              maxPageSeen: page,
              dwellSec: dwell,
              reachedEnd: end,
              fav: fav,
              watchLater: saved);
      expect([
        for (var p = 0; p < 8; p++)
          if (prompt(p)) p
      ], [
        1,
        2,
        3,
        4,
        5
      ]);
      expect(prompt(1, dwell: 2), isFalse);
      expect(prompt(4, end: true), isFalse);
      expect(prompt(4, fav: true), isFalse);
      expect(prompt(4, saved: true), isFalse);
      expect(runtime.database.recentEvents(), isEmpty);
    });
  });

  testWidgets(
      'feed syncs saved items, recovery, AI filtering and instant dismissal',
      (tester) async {
    final runtime = RecRuntime(
      database: RecDatabase.inMemory(),
      normalizer: TagNormalizer({}),
      readLibrary: () => RecLibrary(
          history: [LegacyHistoryRow(comic: comic('dusty'), page: 2)]),
    );
    addTearDown(runtime.dispose);
    var requests = 0;
    final recaller = RecRecaller(
        throttle: Duration.zero,
        fetcher: (request) async {
          requests++;
          return [
            comic('book', tags: ['sun']),
            comic('ai', title: 'AI art')
          ];
        });
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: RecExplorePage(
                runtime: runtime, recaller: recaller, sources: const ['jm']))));
    await tester.pumpAndSettle();
    Future<void> tap(String text) async {
      await tester.tap(find.text(text).first);
      await tester.pumpAndSettle();
    }

    expect(find.text('探索新作品'), findsWidgets);
    expect(find.text('sun'), findsOneWidget);
    await tap('稍后再看');
    expect(find.byType(WatchLaterPage), findsNothing);
    expect(find.text('已加入'), findsOneWidget);
    await tap('稍后再看 (1)');
    expect(find.byType(WatchLaterSheet), findsOneWidget);
    await tester.tap(find.byTooltip('移除'));
    await tester.pumpAndSettle();
    expect(find.text('稍后再看为空'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('稍后再看 (0)'), findsOneWidget);
    await tap('历史吃灰找回');
    expect(find.text('dusty'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tap('AI降权');
    await tap('AI正常');
    expect(find.text('AI art'), findsNothing);
    await tap('不感兴趣');
    expect(find.text('画风不喜'), findsOneWidget);
    expect(find.text('看过'), findsOneWidget);
    await tap('题材踩雷');
    expect(find.text('book'), findsNothing);
    await tap('AI隐藏');
    expect(find.text('book'), findsNothing);
    expect(find.text('AI art'), findsOneWidget);
    expect(requests, 1);
    expect(runtime.database.recentEvents().first.target, '题材踩雷');
    final state =
        tester.state<RecExplorePageState>(find.byType(RecExplorePage));
    state.refresh();
    await tester.pumpAndSettle();
    expect(requests, greaterThan(1));
    expect(find.text('book'), findsNothing);
  });
}
