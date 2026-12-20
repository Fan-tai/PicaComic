import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:html/parser.dart' as html;
import 'package:image_picker/image_picker.dart';
import 'package:mime/mime.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/image_loader/cached_image.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/http_client.dart';
import 'package:pica_comic/pages/ehentai/eh_gallery_page.dart';

import 'multi_search_page.dart';
import 'multi_search_service.dart';

List<EhGalleryBrief> parseEhImageMatches(String body,
    {String baseUrl = 'https://e-hentai.org'}) {
  final document = html.parse(body);
  final base = Uri.parse(baseUrl);
  final matches = <String, EhGalleryBrief>{};
  for (final link in document.querySelectorAll('a[href*="/g/"]')) {
    final relative = Uri.tryParse(link.attributes['href']!);
    if (relative == null) continue;
    final uri = base.resolveUri(relative);
    if (uri.scheme != 'https' ||
        !{'e-hentai.org', 'exhentai.org'}.contains(uri.host)) {
      continue;
    }
    final path = RegExp(r'^/g/(\d+)/([a-zA-Z0-9]+)/?$').firstMatch(uri.path);
    if (path == null || matches.containsKey(path[1])) continue;
    // Extended layout puts the thumbnail and the title in separate anchors.
    var row = link;
    for (var parent = link.parent; parent != null; parent = parent.parent) {
      if (parent.localName == 'tr' || parent.classes.contains('gl1t')) {
        row = parent;
        break;
      }
    }
    final title = (row.querySelector('.glink')?.text ?? link.text).trim();
    if (title.isEmpty) continue;
    final img = row.querySelector('img');
    final cover = img?.attributes['data-src'] ?? img?.attributes['src'] ?? '';
    final tags = row
        .querySelectorAll('.gt[title],.gtl[title],.gtw[title]')
        .map((e) => e.attributes['title']!)
        .toSet()
        .toList();
    matches[path[1]!] = EhGalleryBrief(
      title,
      row.querySelector('.cs, .cn')?.text.trim() ?? '',
      row.querySelector('[id^="posted_"]')?.text.trim() ?? '',
      row.querySelector('a[href*="/uploader/"]')?.text.trim() ?? '',
      cover.startsWith('//') ? 'https:$cover' : cover,
      0,
      uri.toString(),
      tags,
      pages: int.tryParse(
          RegExp(r'(\d+)\s+pages?').firstMatch(row.text)?[1] ?? ''),
    );
  }
  return matches.values.toList();
}

Future<List<EhGalleryBrief>> lookupEhImage(Uint8List bytes) async {
  if (bytes.isEmpty) throw const FormatException('图片为空');
  final network = EhNetwork();
  final base = network.ehBaseUrl;
  final upload = Uri.parse(base == 'https://exhentai.org'
      ? '$base/upld/image_lookup.php'
      : 'https://upld.e-hentai.org/image_lookup.php');
  await setNetworkProxy();
  await network.getCookies(true, upload.toString());
  final dio = logDio(BaseOptions(
    headers: {'user-agent': webUA, 'referer': '$base/'},
    connectTimeout: const Duration(seconds: 10),
    sendTimeout: const Duration(seconds: 30),
    receiveTimeout: const Duration(seconds: 20),
    followRedirects: false,
    validateStatus: (s) => s == 200 || s == 302 || s == 303,
    responseType: ResponseType.plain,
  ))
    ..interceptors.add(CookieManagerSql(network.cookieJar));
  try {
    final mime = lookupMimeType('', headerBytes: bytes);
    final extension = switch (mime) {
      'image/png' => 'png',
      'image/webp' => 'webp',
      'image/gif' => 'gif',
      _ => 'jpg',
    };
    var response = await dio.postUri<String>(upload,
        data: FormData.fromMap({
          'sfile': MultipartFile.fromBytes(bytes, filename: 'image.$extension'),
          'fs_similar': 'on',
          'f_sfile': 'File Search',
        }));
    // The upload usually redirects to a search by file hash on the gallery site.
    for (var i = 0; response.statusCode != 200; i++) {
      final location = response.headers.value('location');
      if (location == null || i >= 3) throw const FormatException('搜图跳转失败');
      final next = Uri.parse(base).resolve(location);
      if (next.origin != base || next.path.contains('login')) {
        throw const FormatException('请检查 EH 登录状态和站点设置');
      }
      await network.getCookies(true, base);
      response = await dio.getUri<String>(next);
    }
    final body = response.data ?? '';
    final matches = parseEhImageMatches(body, baseUrl: base);
    if (matches.isEmpty &&
        !RegExp(r'no (?:unfiltered )?results|no hits|nothing found|no matches',
                caseSensitive: false)
            .hasMatch(body)) {
      throw const FormatException('无法识别搜图响应，请检查图片或登录状态');
    }
    return matches;
  } finally {
    dio.close();
  }
}

class EhImageLookupPage extends StatefulWidget {
  const EhImageLookupPage({super.key});

  @override
  State<EhImageLookupPage> createState() => _EhImageLookupPageState();
}

class _EhImageLookupPageState extends State<EhImageLookupPage> {
  List<EhGalleryBrief>? _matches;
  bool _busy = false;
  String? _error;

  Future<void> _pick() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final file = App.isMobile
          ? await ImagePicker().pickImage(source: ImageSource.gallery)
          : await openFile(acceptedTypeGroups: const [
              XTypeGroup(
                  label: '图片',
                  extensions: ['jpg', 'jpeg', 'png', 'gif', 'webp']),
            ]);
      if (file == null || !mounted) return;
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      final galleries = await lookupEhImage(bytes);
      _matches = galleries.where((g) => isBlocked(g) == null).toList();
    } catch (e) {
      _error = '搜图失败，$e';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final matches = _matches;
    final site = appdata.settings[20] == '0' ? 'E-Hentai' : 'ExHentai';
    return Scaffold(
      appBar: AppBar(title: Text('$site 以图搜图')),
      body: Column(children: [
        FilledButton.icon(
          onPressed: _busy ? null : _pick,
          icon: const Icon(Icons.image_search),
          label: Text('选择图片并上传至 $site'),
        ),
        const SizedBox(height: 12),
        if (_busy)
          const LinearProgressIndicator()
        else if (_error != null)
          Text(_error!)
        else if (matches != null)
          if (matches.isEmpty)
            const Text('没有匹配的画廊')
          else
            Expanded(
                child: ListView.builder(
              itemCount: matches.length,
              itemBuilder: (context, index) {
                final gallery = matches[index];
                return ListTile(
                  leading: gallery.cover.startsWith('https://')
                      ? Image(
                          image: CachedImageProvider(gallery.cover, headers: {
                            'User-Agent': webUA,
                            if (Uri.parse(gallery.cover)
                                .host
                                .endsWith('.exhentai.org'))
                              'Cookie': EhNetwork()
                                  .cookieJar
                                  .loadForRequestCookieHeader(
                                      Uri.parse(gallery.cover)),
                          }),
                          width: 48,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) =>
                              const Icon(Icons.broken_image_outlined),
                        )
                      : const Icon(Icons.collections_outlined),
                  title: Text(gallery.title),
                  onTap: () => context.to(() => EhGalleryPage(gallery)),
                  subtitle: Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton(
                        onPressed: () => context.to(() => MultiSearchPage(
                              keyword: buildTranslationSearchQuery(
                                  gallery.title,
                                  tags: gallery.tags),
                            )),
                        child: const Text('用原名/画师全网找汉化'),
                      )),
                );
              },
            )),
      ]),
    );
  }
}
