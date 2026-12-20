import 'dart:convert';

import 'rec_models.dart';

/// Limited to common title and tag characters. Keep kana intact.
final _simplified = {
  for (final pair in ('愛爱 純纯 畫画 圖图 絵绘 繪绘 體体 學学 園园 國国 氣气 気气 '
          '會会 組组 團团 団团 漢汉 譯译 訳译 臺台 灣湾 無无 間间 門门 '
          '開开 閉闭 見见 観观 觀观 読读 讀读 書书 聲声 夢梦 戀恋 楽乐 樂乐 '
          '戰战 戦战 鬥斗 龍龙 竜龙 導导 異异 獣兽 獸兽 貓猫 魚鱼 鳥鸟 '
          '馬马 風风 雲云 電电 車车 鉄铁 鐵铁 長长 發发 髮发 髪发 顏颜 顔颜 '
          '頭头 雙双 両两 兩两 變变 変变 機机 時时 過过 歸归 帰归 來来 後后 '
          '東东 場场 島岛 處处 広广 廣广 區区 醫医 護护 師师 僕仆 姫姬 '
          '親亲 兒儿 婦妇 強强 壞坏 壊坏 亂乱 殺杀 惡恶 悪恶 黒黑 '
          '紅红 藍蓝 緑绿 綠绿 黃黄 華华 櫻樱 桜樱 條条 線线 絲丝 '
          '對对 対对 與与 為为 這这 個个 們们 還还 邊边 辺边 進进 連连 載载 '
          '續续 続续 終终 結结 語语 話话 記记 錄录 録录 總总 総总 輯辑 頁页 '
          '專专 傳传 伝传 調调 裝装 實实 実实 驗验 験验 職职 賞赏 寫写 藝艺 '
          '陰阴 陽阳 騎骑 萬万 數数 點点 遊游 運运 隊队 銀银 隱隐 隠隐 靈灵 '
          '霊灵 鏡镜 絶绝 絕绝 歲岁 歳岁 孃娘 繩绳 監监 錯错 覺觉 覚觉')
      .split(' '))
    pair[0]: pair[1],
};

final _spaces = RegExp(r'\s+');
final _namespaceSeparator = RegExp(r'\s*:\s*');
final _nonWord = RegExp(r'[^\p{L}\p{N}]', unicode: true);

String normalizeText(String text) {
  final out = StringBuffer();
  for (final unit in text.trim().codeUnits) {
    final char = String.fromCharCode(
        unit >= 0xff01 && unit <= 0xff5e ? unit - 0xfee0 : unit);
    out.write(_simplified[char] ?? char);
  }
  return out.toString().toLowerCase().replaceAll(_spaces, ' ');
}

final class TagNormalizer {
  // A null entry is ambiguous. Never let a later match revive it.
  final _aliases = <String, String?>{};

  TagNormalizer(Map<String, dynamic> tags) {
    for (final entry in tags.entries) {
      final rows = entry.value;
      if (entry.key == 'rows' || rows is! Map) continue;
      final ns = normalizeText(entry.key);
      rows.forEach((key, value) {
        if (key is! String || value is! String) return;
        final name = normalizeText(key);
        if (name.isEmpty) return;
        final canonical = '$ns:$name';
        for (final alias in {name, normalizeText(value)}) {
          if (alias.isEmpty) continue;
          _register(alias, canonical);
          _register('$ns:$alias', canonical);
        }
      });
    }
  }

  factory TagNormalizer.fromJsonString(String json) =>
      TagNormalizer(jsonDecode(json) as Map<String, dynamic>);

  void _register(String alias, String canonical) {
    _aliases.update(alias, (v) => v == canonical ? v : null,
        ifAbsent: () => canonical);
  }

  String normalizeTag(String tag) {
    final text = normalizeText(tag).replaceFirst(_namespaceSeparator, ':');
    if (text == '纯爱' || text == 'vanilla') return 'vanilla';
    if (text == '人妻' || text == 'female:人妻') return '人妻';
    return _aliases[text] ?? text;
  }

  Set<String> features(RecComicSnapshot comic) => analyzeComic(comic).terms;

  RecFingerprints fingerprints(RecComicSnapshot comic) =>
      analyzeComic(comic).fingerprints;

  ({Set<String> terms, RecFingerprints fingerprints}) analyzeComic(
      RecComicSnapshot comic) {
    final parsed = parseComicTitle(comic.title);
    final result = <String>{};
    for (final raw in comic.tags) {
      final tag = normalizeTag(raw);
      if (tag.startsWith('artist:')) {
        final artist = cleanAuthor(tag.substring(7));
        if (artist != null) result.add('artist:$artist');
      } else if (tag.isNotEmpty) {
        result.add(tag);
      }
    }
    if (!result.any((t) => t.startsWith('artist:'))) {
      final artist =
          parsed.artist ?? cleanAuthor(comic.author, source: comic.source);
      if (artist != null) result.add(normalizeTag('artist:$artist'));
    }
    if (result.isEmpty) {
      final chars = parsed.core.runes.toList();
      for (var i = 1; i < chars.length; i++) {
        final pair = String.fromCharCodes([chars[i - 1], chars[i]]);
        result.add('字/$pair');
      }
    }
    final core = parsed.core;
    final artist = result.where((t) => t.startsWith('artist:')).firstOrNull;
    final name = artist?.substring(7);
    final fingerprints = RecFingerprints(
        comic.key,
        core.isNotEmpty && name != null ? '$core|$name' : null,
        core.runes.length >= 6 ? core : null);
    return (terms: result, fingerprints: fingerprints);
  }
}

final _noisy = RegExp(
  r'汉化|翻译|嵌字|扫图|机翻|pixiv|uploader|uploaded by|上传者?|搬运|'
  r'\b\d+\s*pages?\b|^\d+\s*[p页]$|^(?:unknown|中文|中国语|chinese|english|digital|无修正|无修)$',
);

String? cleanAuthor(String raw, {String? source}) {
  // The EH History subtitle is the uploader. Explicit artist tags and
  // bracketed title credits are processed separately.
  if (source == RecSource.ehentai) return null;
  final name = normalizeText(raw);
  return name.isEmpty || _noisy.hasMatch(name) ? null : name;
}

final _credits = RegExp(r'\[([^\]]*)\]|【([^】]*)】|\(c\d{2,3}\)');
final _groupArtist = RegExp(r'^(.*?)\(([^()]+)\)$');

({String core, String? group, String? artist}) parseComicTitle(String title) {
  String? group;
  String? artist;
  final core = normalizeText(title).replaceAllMapped(_credits, (m) {
    final credit = (m[1] ?? m[2])?.trim();
    if (credit != null && artist == null && !_noisy.hasMatch(credit)) {
      final parts = _groupArtist.firstMatch(credit);
      if (parts == null) {
        artist = cleanAuthor(credit);
      } else {
        group = cleanAuthor(parts[1]!);
        artist = cleanAuthor(parts[2]!);
      }
    }
    return '';
  }).replaceAll(_nonWord, '');
  return (core: core, group: group, artist: artist);
}

final class RecFingerprints {
  final String sourceId;
  final String? coreArtist;
  final String? core;

  const RecFingerprints(this.sourceId, this.coreArtist, this.core);

  Set<String> get all =>
      {sourceId, if (coreArtist != null) coreArtist!, if (core != null) core!};
}

final _ai = RegExp(r'\b(?:ai|stable[\s_-]+diffusion|novelai)\b');
final _compilation = RegExp(r'合集|图包|套图|打包|cg\s*集|\bcollection\b');

({bool isAi, bool isCompilation}) detectAiOrCompilation(String text) {
  final clean = normalizeText(text);
  return (
    isAi: _ai.hasMatch(clean),
    isCompilation: _compilation.hasMatch(clean)
  );
}
