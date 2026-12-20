import 'package:flutter/material.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/search_result_page.dart';

import 'multi_search_service.dart';

class MultiSearchPage extends StatefulWidget {
  const MultiSearchPage({super.key, required this.keyword, this.sources});

  final String keyword;
  final List<String>? sources;

  @override
  State<MultiSearchPage> createState() => _MultiSearchPageState();
}

class _MultiSearchPageState extends State<MultiSearchPage> {
  late final _controller = TextEditingController(text: widget.keyword);
  late final _sources = MultiSearchService.activeSources(widget.sources);
  final _results = <String, Res<List<BaseComic>>>{};
  bool _merged = false;
  int _generation = 0;
  late String _keyword;

  @override
  void initState() {
    super.initState();
    _search();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _search({String? retry}) {
    if (retry == null) {
      _generation++;
      _keyword = _controller.text.trim();
      _results.clear();
    } else {
      _results.remove(retry);
    }
    final generation = _generation;
    const MultiSearchService().search(
      _keyword,
      sources: retry == null ? _sources : [retry],
      onResult: (source, result) {
        if (mounted && generation == _generation) {
          setState(() => _results[source] = result);
        }
      },
    );
  }

  String _name(String source) => ComicSource.find(source)!.name;

  String _status(String source) {
    final result = _results[source];
    if (result == null) return '搜索中';
    return result.error ? '失败' : '首屏 ${result.data.length}';
  }

  Iterable<SearchHit> _hits(String source) sync* {
    for (final comic in _results[source]?.dataOrNull ?? const <BaseComic>[]) {
      if (appdata.appSettings.fullyHideBlockedWorks &&
          isBlocked(comic) != null) {
        continue;
      }
      yield (source: source, comic: comic);
    }
  }

  Widget _grid(List<SearchHit> hits, String key) {
    if (hits.isEmpty) {
      return Center(
          child: _results.length < _sources.length && _merged
              ? const CircularProgressIndicator()
              : const Text('无匹配结果'));
    }
    return GridView.builder(
      key: PageStorageKey((_generation, key)),
      gridDelegate: SliverGridDelegateWithComics(),
      itemCount: hits.length,
      itemBuilder: (context, index) {
        final hit = hits[index];
        final tile = buildComicTile(context, hit.comic, hit.source);
        if (!_merged) return tile;
        return Stack(fit: StackFit.expand, children: [
          tile,
          Positioned(
              top: 4,
              right: 8,
              child: IgnorePointer(
                child: Chip(
                    label: Text(_name(hit.source)),
                    visualDensity: VisualDensity.compact),
              )),
        ]);
      },
    );
  }

  Widget _sourceView(String source) {
    final result = _results[source];
    if (result == null) return const Center(child: CircularProgressIndicator());
    return Column(children: [
      Row(children: [
        const Spacer(),
        TextButton.icon(
          icon: const Icon(Icons.refresh),
          label: const Text('重试'),
          onPressed: () => setState(() => _search(retry: source)),
        ),
        TextButton(
          onPressed: () => context.to(() => SearchResultPage(
              keyword: queryForSource(_keyword, source), sourceKey: source)),
          child: const Text('查看全部'),
        ),
      ]),
      Expanded(
          child: result.error
              ? Center(
                  child: SingleChildScrollView(
                      child: Text(result.errorMessageWithoutNull)))
              : _grid(_hits(source).toList(), source)),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final loaded = _results.length;
    return Scaffold(
      appBar: AppBar(
        title: TextField(
          controller: _controller,
          textInputAction: TextInputAction.search,
          decoration:
              const InputDecoration(hintText: '全网聚合', border: InputBorder.none),
          onSubmitted: (_) => setState(_search),
        ),
        actions: [
          IconButton(
              icon: const Icon(Icons.search),
              tooltip: '重新搜索',
              onPressed: () => setState(_search)),
        ],
      ),
      body: _sources.isEmpty
          ? const Center(child: Text('没有已启用的聚合搜索源'))
          : DefaultTabController(
              length: _sources.length,
              child: Column(children: [
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('按源分栏')),
                    ButtonSegment(value: true, label: Text('跨源合并去重')),
                  ],
                  showSelectedIcon: false,
                  selected: {_merged},
                  onSelectionChanged: (values) =>
                      setState(() => _merged = values.single),
                ),
                if (_merged) ...[
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(
                        '已完成 $loaded / ${_sources.length} 个源，失败 ${_results.values.where((r) => r.error).length}'),
                  ),
                  Expanded(
                      child: _grid(
                          mergeAndDedupeResults(
                              _sources.expand(_hits), searchTagNormalizer),
                          'merged')),
                ] else ...[
                  TabBar(
                    isScrollable: true,
                    tabAlignment: TabAlignment.start,
                    tabs: [
                      for (final source in _sources)
                        Tab(text: '${_name(source)} · ${_status(source)}')
                    ],
                  ),
                  Expanded(
                      child: TabBarView(children: [
                    for (final source in _sources) _sourceView(source),
                  ])),
                ],
              ]),
            ),
    );
  }
}
