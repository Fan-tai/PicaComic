import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/nhentai_network/tag_query.dart';
import 'package:pica_comic/network/picacg_network/models.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/nhentai_network/tag_settings.dart';
import 'package:pica_comic/pages/category_comics_page.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/pre_search_page.dart';
import 'package:pica_comic/tools/tags_translation.dart';
import 'package:pica_comic/pages/ehentai/eh_gallery_page.dart';
import 'package:pica_comic/pages/nhentai/comic_page.dart';
import 'package:pica_comic/pages/nhentai/tag_stack_page.dart';
import 'package:pica_comic/pages/picacg/comic_page.dart';
import 'package:pica_comic/pages/search_result_page.dart';
import 'package:pica_comic/pica_rec/eh_image_lookup.dart';
import 'package:pica_comic/pica_rec/multi_search_page.dart';
import 'package:pica_comic/pica_rec/multi_search_service.dart';
import 'package:pica_comic/pica_rec/tag_normalizer.dart';
import 'package:pica_comic/tools/translations.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_http.dart';

ComicSource source(String key, SearchFunction load) => ComicSource.named(
      name: key,
      key: key,
      filePath: 'built-in',
      searchPageData:
          SearchPageData.named(loadPage: load, enableTagsSuggestions: true),
    );

SearchHit hit(String source, String id, String title, [String author = '']) =>
    (source: source, comic: CustomComic(title, author, '', id, [], '', source));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final http = FakeHttp();
  final originalSources = ComicSource.sources;
  final originalKey = App.mainNavigatorKey;
  final normalizer = TagNormalizer({
    'female': {'glasses': '眼镜', 'long hair': '长发'},
    'artist': {'alice': '爱丽丝'},
  });
  late String domain;
  late String language;
  late List<(String, List<String>)> searches;

  setUpAll(() async {
    AppTranslation.translations = {};
    await TagsTranslation.readData();
    SharedPreferences.setMockInitialValues({});
    SingleInstanceCookieJar(':memory:');
    AppHttpAdapter.testAdapter = http;
  });

  tearDownAll(() {
    AppHttpAdapter.testAdapter = null;
    SingleInstanceCookieJar.instance?.dispose();
    SingleInstanceCookieJar.instance = null;
  });

  setUp(() {
    domain = appdata.settings[20];
    language = appdata.settings[69];
    appdata.settings[20] = '0';
    appdata.settings[69] = '0';
    App.mainNavigatorKey = GlobalKey<NavigatorState>();
    searches = [];
    ComicSource.sources = [
      for (final key in ['picacg', 'jm', 'ehentai', 'nhentai', 'hitomi'])
        source(key, (keyword, page, options) async {
          searches.add((keyword, options));
          return const Res([]);
        })
    ];
  });

  tearDown(() {
    appdata.settings[20] = domain;
    appdata.settings[69] = language;
    ComicSource.sources = originalSources;
    App.mainNavigatorKey = originalKey;
  });

  test('negative suggestions retain source syntax and strip nH aliases', () {
    String insert(String source, String ns, String tag) =>
        formatTagSuggestionInsert(source, tag, namespace: ns, negative: true);
    expect(insert('ehentai', 'female', 'long hair'), '-female:"long hair"');
    expect(insert('hitomi', 'female', 'long hair'), '-female:long_hair');
    expect(insert('nhentai', 'female', 'long hair'), '-tag:"long hair"');
    expect(insert('nhentai', 'artist', 'alice | 爱丽丝'), '-artist:"alice"');
    expect(insert('nhentai', 'language', 'chinese'), '-language:chinese');
  });

  testWidgets('sources start together, report independently and time out once',
      (tester) async {
    final slow = Completer<Res<List<BaseComic>>>();
    final started = <String>[];
    final finished = <String, Res<List<BaseComic>>>{};
    final service = MultiSearchService(loader: (source, keyword) {
      started.add(source);
      return switch (source) {
        'picacg' => slow.future,
        'jm' => throw StateError('offline'),
        'ehentai' => Future.value(const Res.error('blocked')),
        _ => Future.value(const Res([])),
      };
    });
    final done = service.search('test',
        onResult: (key, result) => finished[key] = result);
    expect(started, ['picacg', 'jm', 'ehentai', 'nhentai']);
    await tester.pump(const Duration(seconds: 11));
    expect(finished['nhentai']!.success, isTrue);
    expect(finished['jm']!.errorMessage, contains('offline'));
    expect(finished['ehentai']!.errorMessage, 'blocked');
    expect(finished.containsKey('picacg'), isFalse);
    await tester.pump(const Duration(seconds: 1));
    await done;
    slow.complete(const Res([]));
    await tester.pump();
    expect(finished['picacg']!.errorMessage, '搜索超时');
  });

  test('source/id, short title + artist, and long normalized title dedupe', () {
    final merged = mergeAndDedupeResults([
      hit('jm', '1', '短篇', '爱丽丝'),
      hit('jm', '1', 'new'),
      hit('picacg', '2', '短篇', 'alice'),
      hit('picacg', '3', '短篇', 'bob'),
      hit('nhentai', '1', '[Alice] ABC-123'),
      hit('ehentai', 'x', 'ＡＢＣ 123 [汉化]'),
      hit('htmanga', '2', '短篇'),
    ], normalizer);
    expect(merged.map((h) => h.comic.id), ['1', '3', '1', '2']);
  });

  test('fallback preserves unrelated terms and exclusion, avoids no-op retries',
      () {
    final q =
        buildEhFallbackQueries('爱之梦 language:chinese -female:长发', normalizer);
    expect(q.withoutLanguage, '爱之梦 -female:长发');
    expect(q.english, '爱之梦 language:chinese -female:"long hair"');
    expect(q.kanji, contains('愛之夢'));
    expect(buildEhFallbackQueries('眼镜', normalizer).english, 'female:glasses');
    expect(buildEhFallbackQueries('abc', normalizer),
        (withoutLanguage: null, english: null, kanji: null));
  });

  const response = '''
  <table><tr><td><a href="/g/42/abcd/"><img src="data:" data-src="//ehgt.org/a.jpg"></a></td>
  <td><a href="/g/42/abcd/"><div class="glink">(C99) [Studio (Alice)] 星の夢 [Digital]</div></a>
  <div class="gt" title="artist:alice">alice</div></td></tr></table>
  <div class="gl1t"><a href="https://e-hentai.org/g/5/ab/">Another &amp; More</a></div>
  <a href="https://example.com/g/42/ab/">Unrelated</a>
  ''';

  test(
      'lookup parses separate thumbnail and title, aliases and original credits',
      () {
    final matches = parseEhImageMatches(response);
    expect(matches, hasLength(2));
    expect(matches.first.cover, 'https://ehgt.org/a.jpg');
    expect(matches.first.tags, ['artist:alice']);
    expect(matches.last.title, 'Another & More');
    final query = buildTranslationSearchQuery(matches.first.title,
        tags: matches.first.tags);
    expect(query, '星の夢 language:chinese');
    expect(queryForSource(query, 'jm'), '星の夢');
    expect(queryForSource(query, 'nhentai'), query);
    expect(
        buildTranslationSearchQuery('[Digital]', tags: ['artist:alice | 爱丽丝']),
        'alice language:chinese');
    expect(parseEhImageMatches('No matches'), isEmpty);
  });

  test('all four EH gallery layouts preserve a single entry per gallery', () {
    for (final layout in ['compact', 'extended', 'minimal', 'thumbnail']) {
      final galleries = parseEhImageMatches(fixture('eh/list_$layout.html'));
      expect(galleries, hasLength(3), reason: layout);
      expect(galleries.first.title, 'Sample Gallery 1', reason: layout);
      expect(galleries.first.cover, startsWith('https://ehgt.org/'),
          reason: layout);
    }
  });

  test('multipart upload follows a hash redirect and respects the site setting',
      () async {
    for (final ex in [false, true]) {
      appdata.settings[20] = ex ? '1' : '0';
      final base = ex ? 'https://exhentai.org' : 'https://e-hentai.org';
      http.on(
          'image_lookup.php',
          (request) => FakeResponse('',
              status: 302, headers: {'location': '$base/?f_shash=abc'}));
      http.text('f_shash=abc', response);
      final result = await lookupEhImage(Uint8List.fromList([1, 2, 3]));
      final upload = http.requests[http.requests.length - 2];
      expect(upload.method, 'POST');
      expect(upload.headers['cookie'], contains('nw=1'));
      expect(upload.uri.host, ex ? 'exhentai.org' : 'upld.e-hentai.org');
      expect((upload.data as FormData).files.single.key, 'sfile');
      expect(http.requests.last.method, 'GET');
      expect(result.first.link, '$base/g/42/abcd/');
    }
  });

  Future<void> pump(WidgetTester tester, Widget page) async {
    await tester.pumpWidget(
        MaterialApp(navigatorKey: App.mainNavigatorKey, home: page));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'negative autocomplete and aggregate target route the typed query',
      (tester) async {
    final initial = appdata.settings[63];
    appdata.settings[63] = 'ehentai';
    addTearDown(() => appdata.settings[63] = initial);
    final page = PreSearchPage();
    addTearDown(page.searchController.dispose);
    await pump(tester, page);
    expect(find.byIcon(Icons.image_search), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'abc -glass');
    await tester.pumpAndSettle();
    await tester.tap(find.text('glasses').first);
    await tester.pumpAndSettle();
    expect(page.controller.text, startsWith('abc -'));
    expect(page.controller.text, endsWith(':glasses '));
    await tester.tap(find.text('全网聚合'));
    await tester.pumpAndSettle();
    expect(page.searchController.searchPageData, isNull);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(tester.widget<MultiSearchPage>(find.byType(MultiSearchPage)).keyword,
        page.controller.text.trim());
  });

  testWidgets('retry is local, and a new search ignores the previous response',
      (tester) async {
    final old = Completer<Res<List<BaseComic>>>();
    final calls = <String>[];
    ComicSource.sources = [
      source('jm', (keyword, _, __) async {
        calls.add('jm $keyword');
        return const Res.error('offline');
      }),
      source('picacg', (keyword, _, __) {
        calls.add('pica $keyword');
        return keyword == 'old' ? old.future : Future.value(const Res([]));
      }),
    ];
    await pump(tester,
        const MultiSearchPage(keyword: 'old', sources: ['jm', 'picacg']));
    await tester.tap(find.text('重试').first);
    await tester.pumpAndSettle();
    expect(calls, ['jm old', 'pica old', 'jm old']);
    await tester.enterText(find.byType(TextField), 'new');
    await tester.tap(find.byTooltip('重新搜索'));
    await tester.pumpAndSettle();
    old.complete(const Res.error('late'));
    await tester.pumpAndSettle();
    expect(calls.last, 'pica new');
    expect(find.text('picacg · 首屏 0'), findsOneWidget);
  });

  testWidgets(
      'empty EH recovery reloads with new query and options without chips',
      (tester) async {
    await pump(
        tester,
        const SearchResultPage(
            keyword: '爱之梦 language:chinese', sourceKey: 'ehentai'));
    expect(find.byType(InputChip), findsNothing);
    expect(find.text('切换到 ExHentai'), findsOneWidget);
    await tester.tap(find.text('移除语言限制'));
    await tester.pumpAndSettle();
    expect(searches.last.$1, '爱之梦');
    await tester.tap(find.text('包含已删除画廊'));
    await tester.pumpAndSettle();
    expect(searches.last.$2[4], '1');
    await tester.tap(find.text('日文汉字 · 愛之夢'));
    await tester.pumpAndSettle();
    expect(searches.last.$1, '愛之夢');
    expect(find.byType(InputChip), findsNothing);
    await tester.tap(find.text('全网聚合'));
    await tester.pumpAndSettle();
    expect(find.byType(MultiSearchPage), findsOneWidget);
    await tester.tap(find.text('跨源合并去重'));
    await tester.pumpAndSettle();
    expect(find.text('无匹配结果'), findsOneWidget);
  });

  testWidgets('EH artist opens a standalone search from a tag stack',
      (tester) async {
    await pump(
        tester,
        const SearchResultPage(
            keyword: 'language:chinese female:glasses', sourceKey: 'ehentai'));
    const page = EhGalleryPage.fromLink('https://e-hentai.org/g/42/abc/');
    SearchPageContext.onComicOpened('ehentai', page.link);
    final logic = StateController.put(ComicPageLogic<Gallery>(), tag: page.tag);
    addTearDown(logic.dispose);
    logic.data = Gallery(
        '',
        '',
        '',
        '',
        0,
        null,
        '',
        {
          'character': ['a b'],
          'artist': ['a b']
        },
        [],
        null,
        false,
        page.link,
        '1',
        1,
        [],
        '',
        0,
        null);
    page.tapOnTag('a b', 'artist');
    await tester.pumpAndSettle();
    expect(searches.last.$1, 'artist:"a b"');
  });

  testWidgets('picacg author searches by keyword even with a matching category',
      (tester) async {
    await pump(tester, const Scaffold());
    const page = PicacgComicPage('42', '');
    final logic =
        StateController.put(ComicPageLogic<ComicItem>(), tag: page.tag);
    addTearDown(logic.dispose);
    logic.data = ComicItem(
        Profile('', '', '', 0, 0, '', '', null, null, null),
        '',
        '',
        '',
        'Alice',
        '',
        ['Alice'],
        [],
        0,
        0,
        false,
        false,
        1,
        '42',
        1,
        '',
        [],
        []);
    page.tapOnTag('Alice', 'author');
    await tester.pumpAndSettle();
    expect(searches.single.$1, 'Alice');
  });

  testWidgets('nH group starts over even with remembered tags', (tester) async {
    ComicSource.sources = [nhentai];
    final network = NhentaiNetwork();
    network.cookieJar = SingleInstanceCookieJar.instance;
    network.dio = Dio()
      ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
        handler.resolve(Response<String>(
            requestOptions: options,
            statusCode: 200,
            data: '{"result":[],"num_pages":0}'));
      }));
    addTearDown(() {
      network.dio.close();
      network.cookieJar = null;
    });
    await pump(tester,
        const NhentaiTagStackPage(terms: [NhentaiTagTerm('tag', 'glasses')]));
    NhentaiTagStackContext.onComicOpened('42');
    const page = NhentaiComicPage('42');
    expect(NhentaiTagStackContext.termsForComic('42'), isNotEmpty);
    const expected = NhentaiTagTerm('group', 'studio');
    page.tapOnTag(expected.value, 'Groups');
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<NhentaiTagStackPage>(find.byType(NhentaiTagStackPage))
            .terms,
        [expected]);
    final previous = NhentaiTagSettings.dataProvider;
    addTearDown(() => NhentaiTagSettings.dataProvider = previous);
    NhentaiTagSettings.dataProvider = () => {'tagStackEnabled': false};
    page.tapOnTag('some one | 别名', 'Artists');
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<CategoryComicsPage>(find.byType(CategoryComicsPage))
            .param,
        '/artist/some-one');
  });
}
