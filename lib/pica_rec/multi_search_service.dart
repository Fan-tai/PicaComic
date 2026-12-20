import 'dart:async';

import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/eh_network/tag_stack.dart';
import 'package:pica_comic/network/nhentai_network/tag_query.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/tools/tags_translation.dart';

import 'rec_models.dart';
import 'tag_normalizer.dart';

/// Reuse the app's locale-specific database, loaded at startup.
TagNormalizer? _loadedNormalizer;
TagNormalizer get searchTagNormalizer {
  // The app starts loading translations asynchronously.
  if (TagsTranslation.femaleTags.isEmpty) return TagNormalizer(const {});
  return _loadedNormalizer ??= TagNormalizer({
    'female': TagsTranslation.femaleTags,
    'male': TagsTranslation.maleTags,
    'mixed': TagsTranslation.mixedTags,
    'other': TagsTranslation.otherTags,
    'artist': TagsTranslation.artistTags,
    'group': TagsTranslation.groupTags,
    'language': TagsTranslation.languageTranslations,
    'character': TagsTranslation.characterTags,
    'parody': TagsTranslation.parodyTags,
    'cosplayer': TagsTranslation.cosplayerTags,
    'reclass': TagsTranslation.reclassTags,
  });
}

typedef SearchHit = ({String source, BaseComic comic});
typedef SourceLoader = Future<Res<List<BaseComic>>> Function(
    String source, String keyword);

class MultiSearchService {
  const MultiSearchService({
    this.timeout = const Duration(seconds: 12),
    this.loader = _load,
  });

  final Duration timeout;
  final SourceLoader loader;

  static List<String> activeSources([Iterable<String>? requested]) => [
        for (final key in (requested ?? RecSource.active).toSet())
          if (RecSource.active.contains(key) &&
              ComicSource.find(key)?.searchPageData?.loadPage != null)
            key,
      ];

  static Future<Res<List<BaseComic>>> _load(String source, String keyword) {
    final data = ComicSource.find(source)!.searchPageData!;
    final options = [
      for (final o in data.searchOptions ?? <SearchOptions>[]) o.defaultValue
    ];
    return data.loadPage!(keyword, 1, options);
  }

  Future<void> search(
    String keyword, {
    List<String>? sources,
    required void Function(String source, Res<List<BaseComic>> result) onResult,
  }) async {
    await Future.wait(activeSources(sources).map((source) async {
      Res<List<BaseComic>> result;
      try {
        final query = queryForSource(keyword, source);
        result = await loader(source, query).timeout(timeout);
      } on TimeoutException {
        result = const Res.error('搜索超时');
      } catch (error) {
        result = Res.error(error.toString());
      }
      onResult(source, result);
    }));
  }
}

final _tokens = RegExp(r'(?:[^\s"]+|"[^"]*")+');
bool _isLanguage(String token) => token.startsWith('language:');

/// Plain keyword sources don't understand EH language or tag operators.
String queryForSource(String keyword, String source) {
  if (source == RecSource.ehentai) return keyword;
  final parts = <String>[];
  for (final match in _tokens.allMatches(keyword)) {
    final token = match[0]!;
    final term = ehTermsFromKeyword(token)?.single;
    if (term == null ||
        !const {
          'artist',
          'group',
          'parody',
          'character',
          'language',
          'male',
          'female',
          'mixed',
          'other',
          'tag',
          'cosplayer',
          'reclass'
        }.contains(term.namespace)) {
      parts.add(token);
    } else if (source == RecSource.nhentai) {
      parts.add(formatTagSuggestionInsert(source, term.value,
          namespace: term.namespace, negative: term.exclude));
    } else if (!term.exclude && !_isLanguage(token)) {
      parts.add(term.value);
    }
  }
  return parts.isEmpty ? keyword : parts.join(' ');
}

List<SearchHit> mergeAndDedupeResults(
    Iterable<SearchHit> hits, TagNormalizer normalizer) {
  final seen = <String>{};
  final merged = <SearchHit>[];
  for (final hit in hits) {
    final comic = hit.comic;
    final fingerprints = normalizer
        .fingerprints(RecComicSnapshot(
          source: hit.source,
          id: comic.id,
          title: comic.title,
          // Other sources use this field for an ID or uploader.
          author: hit.source == RecSource.picacg || hit.source == RecSource.jm
              ? comic.subTitle
              : '',
          tags: comic.tags,
        ))
        .all;
    if (!fingerprints.any(seen.contains)) merged.add(hit);
    seen.addAll(fingerprints);
  }
  return merged;
}

String formatTagSuggestionInsert(String source, String tag,
    {String? namespace, bool negative = false}) {
  final prefix = negative ? '-' : '';
  if (namespace != null) {
    switch (source) {
      case 'ehentai':
        return EhTagTerm(namespace, tag, exclude: negative).toKeyword();
      case 'nhentai':
        final ns = namespace == 'reclass'
            ? 'category'
            : nhentaiTagNamespaces.contains(namespace)
                ? namespace
                : 'tag';
        return NhentaiTagTerm(ns, tag.split(' | ').first, exclude: negative)
            .toQuery();
      case 'hitomi':
        final ns = switch (namespace) {
          'parody' => 'series',
          'mixed' || 'other' || 'cosplayer' => 'tag',
          'reclass' => 'type',
          _ => namespace,
        };
        return '$prefix$ns:${tag.split(' | ').first.replaceAll(' ', '_')}';
    }
  }
  return tag.contains(' ') ? '$prefix"$tag"' : '$prefix$tag';
}

// Common Japanese forms in titles, deliberately separate from tag aliases.
final _kanji = {
  for (final pair in ('爱愛 园園 师師 梦夢 书書 组組 纯純 语語 亲親 汉漢 门門 '
          '龙竜 风風 电電 车車 长長 岛島 见見 时時 间間 后後 东東 战戦 记記 '
          '气気 图図 异異 鸟鳥 调調 无無 机機 发発 话話 圣聖 樱桜 兽獣 恶悪 '
          '实実 变変 绳縄 场場 乐楽 开開 闭閉 银銀 剑剣 头頭 红紅 觉覚 线線 镜鏡 '
          '马馬 黑黒 数数 蓝藍 绿緑 连連 终終 续続 结結 队隊 艺芸 杀殺')
      .split(' '))
    pair[0]: pair[1],
};

typedef EhFallbackQueries = ({
  String? withoutLanguage,
  String? english,
  String? kanji
});

EhFallbackQueries buildEhFallbackQueries(
    String keyword, TagNormalizer normalizer) {
  final tokens = _tokens.allMatches(keyword).map((m) => m[0]!).toList();
  final original = tokens.join(' ');
  final stripped = tokens.where((t) => !_isLanguage(t)).join(' ');
  final kanji = original.split('').map((c) => _kanji[c] ?? c).join();
  final english = tokens.map((token) {
    if (!RegExp(r'[\u3400-\u9fff]').hasMatch(token)) return token;
    final raw = token.replaceFirst(RegExp('^-'), '').replaceAll('"', '');
    final name = raw.replaceFirst(RegExp(r'\$$'), '');
    final normalized = normalizer.normalizeTag(name);
    if (normalized == normalizeText(name)) return token;
    final parts = normalized.split(':');
    if (parts.length != 2) {
      return token.startsWith('-') ? '-$normalized' : normalized;
    }
    return EhTagTerm(parts.first, parts.last,
            exact: raw.endsWith(r'$'), exclude: token.startsWith('-'))
        .toKeyword();
  }).join(' ');
  return (
    withoutLanguage: stripped == original ? null : stripped,
    english: english == original ? null : english,
    kanji: kanji == original || kanji == english ? null : kanji,
  );
}

/// Prefer the original title over event, circle, and release annotations.
/// Fall back to a credited artist, never the EH uploader.
String buildTranslationSearchQuery(String title,
    {Iterable<String> tags = const []}) {
  final clean = title
      .replaceAll(
          RegExp(r'\[[^\]]*\]|【[^】]*】|\(C\d{2,3}\)', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final names = clean.split(' | ');
  final original = names.firstWhere(
      (name) => RegExp(r'[\u3040-\u9fff]').hasMatch(name),
      orElse: () => names.first);
  final artist = tags
          .where((t) => t.startsWith('artist:'))
          .map((t) => t.substring(7).split(' | ').first.trim())
          .where((t) => t.isNotEmpty)
          .firstOrNull ??
      parseComicTitle(title).artist;
  final query = original.isNotEmpty ? original : artist ?? title.trim();
  return '$query language:chinese'.trim();
}
