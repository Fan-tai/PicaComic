import 'package:flutter/material.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/def.dart';
import 'package:pica_comic/foundation/image_loader/cached_image.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/jm_network/headers.dart';
import 'package:pica_comic/pages/comic_page.dart';

import 'rec_models.dart';
import 'rec_recaller.dart';
import 'rec_runtime.dart';

class RecExplorePage extends StatefulWidget {
  const RecExplorePage({super.key, this.runtime, this.recaller, this.sources});

  final RecRuntime? runtime;
  final RecRecaller? recaller;
  final List<String>? sources;

  @override
  State<RecExplorePage> createState() => RecExplorePageState();
}

class RecExplorePageState extends State<RecExplorePage>
    with AutomaticKeepAliveClientMixin {
  late final runtime = widget.runtime ?? RecRuntime.instance;
  late final recaller = widget.recaller ?? RecRecaller();
  RecTaste? _taste;
  List<RecComicSnapshot> _pool = [];
  List<ScoredCandidate> _items = [];
  bool _loading = false;
  int _rotation = 0;
  String? _error;
  AiFilterMode _mode = AiFilterMode.downrank;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    runtime.version.addListener(_changed);
    refresh();
  }

  @override
  void dispose() {
    runtime.version.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    setState(() {
      if (_taste == null) return;
      final blocked = runtime.database.activeFingerprints();
      if (blocked.isNotEmpty) {
        _pool.removeWhere((c) => runtime.scorer.normalizer
            .fingerprints(c)
            .all
            .any(blocked.contains));
      }
      if (_mode != runtime.aiMode) {
        _rank();
      } else {
        _items.removeWhere((item) => !_pool.contains(item.candidate.comic));
      }
    });
  }

  void _rank() {
    _mode = runtime.aiMode;
    _items = recaller.rank(_pool, _taste!, runtime.scorer, _mode);
  }

  Future<void> refresh() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await runtime.ready;
      if (!mounted) return;
      final taste = runtime.taste();
      final version = runtime.version.value;
      final pool = await recaller.recall(taste, runtime.scorer,
          sources: widget.sources, rotation: _rotation++);
      if (!mounted) return;
      _taste = version == runtime.version.value ? taste : runtime.taste();
      _pool = pool;
      _rank();
    } catch (error) {
      _error = '推荐加载失败，点击重试';
      debugPrint('Recommendation error: $error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _openList(bool dusty) {
    Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => WatchLaterPage(runtime: runtime, dusty: dusty)));
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final mode = runtime.aiMode;
    final saved = runtime.watchLater.listAll().map((e) => e.comic.key).toSet();
    return Column(children: [
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(children: [
          ActionChip(
              label: Text(switch (mode) {
                AiFilterMode.downrank => 'AI降权',
                AiFilterMode.normal => 'AI正常',
                AiFilterMode.hide => 'AI隐藏',
              }),
              onPressed: () => runtime.setAiMode(AiFilterMode
                  .values[(mode.index + 1) % AiFilterMode.values.length])),
          TextButton(
              onPressed: () => _openList(false),
              child: Text('稍后再看 (${saved.length})')),
          TextButton(
              onPressed: () => _openList(true), child: const Text('历史吃灰找回')),
        ]),
      ),
      if (_loading) const LinearProgressIndicator(),
      Expanded(
        child: _items.isEmpty
            ? Center(
                child: _loading
                    ? const Text('正在查找作品…')
                    : TextButton(
                        onPressed: refresh, child: Text(_error ?? '暂无推荐，点击刷新')))
            : RefreshIndicator(
                onRefresh: refresh,
                child: ListView.builder(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 84),
                  itemCount: _items.length,
                  itemBuilder: (context, i) => _card(context, _items[i], saved),
                ),
              ),
      ),
    ]);
  }

  Widget _card(BuildContext context, ScoredCandidate item, Set<String> saved) {
    final comic = item.candidate.comic;
    final highlights =
        runtime.scorer.classifyTagHighlights(comic.tags, _taste!.profile);
    final added = saved.contains(comic.key);
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(comic.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 6),
        Wrap(spacing: 5, runSpacing: 5, children: [
          _badge(context, _sourceName(comic)),
          _badge(context, item.reasons.first, TagHighlightLevel.preferred),
          for (final tag in highlights.entries.take(6))
            _badge(context, tag.key, tag.value),
        ]),
        Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
          TextButton.icon(
            onPressed: () => runtime.toggleWatchLater(comic),
            icon:
                Icon(added ? Icons.bookmark : Icons.bookmark_border, size: 18),
            label: Text(added ? '已加入' : '稍后再看'),
          ),
          PopupMenuButton<String>(
            tooltip: '不感兴趣',
            onSelected: (reason) => runtime.dismiss(comic, reason),
            itemBuilder: (_) => [
              for (final reason in ['画风不喜', '题材踩雷', '看过'])
                PopupMenuItem(value: reason, child: Text(reason)),
            ],
            child:
                const Padding(padding: EdgeInsets.all(8), child: Text('不感兴趣')),
          ),
        ]),
      ],
    );
    return Card(
      key: ValueKey(comic.key),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _openComic(context, comic),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _Cover(comic),
            const SizedBox(width: 12),
            Expanded(child: details),
          ]),
        ),
      ),
    );
  }

  Widget _badge(BuildContext context, String label,
      [TagHighlightLevel level = TagHighlightLevel.neutral]) {
    final colors = Theme.of(context).colorScheme;
    final (background, foreground) = switch (level) {
      TagHighlightLevel.preferred => (
          colors.primaryContainer,
          colors.onPrimaryContainer
        ),
      TagHighlightLevel.softAvoid => (
          colors.errorContainer,
          colors.onErrorContainer
        ),
      TagHighlightLevel.neutral => (
          colors.surfaceContainerHighest,
          colors.onSurface
        ),
    };
    return Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
            color: background, borderRadius: BorderRadius.circular(6)),
        child: Text(label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: foreground)));
  }
}

String _sourceName(RecComicSnapshot c) =>
    ComicSource.find(c.source)?.name ?? c.source;

void _openComic(BuildContext context, RecComicSnapshot c) {
  if (ComicSource.find(c.source) == null) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('该漫画源未启用')));
    return;
  }
  Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ComicPage(
          sourceKey: c.source,
          id: c.id,
          cover: c.cover.isEmpty ? null : c.cover)));
}

class _Cover extends StatelessWidget {
  const _Cover(this.comic);
  final RecComicSnapshot comic;

  @override
  Widget build(BuildContext context) {
    const placeholder = Center(child: Icon(Icons.menu_book_outlined));
    if (comic.cover.isEmpty) {
      return const SizedBox(width: 90, height: 128, child: placeholder);
    }
    final headers = switch (comic.source) {
      RecSource.jm => getImgHeaders(),
      RecSource.ehentai => {
          'Cookie': EhNetwork().cookiesStr,
          'User-Agent': webUA,
          'Referer': EhNetwork().ehBaseUrl
        },
      RecSource.nhentai || RecSource.htmanga => {'User-Agent': webUA},
      _ => null,
    };
    return SizedBox(
        width: 90,
        height: 128,
        child: ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: Image(
                image: CachedImageProvider(comic.cover, headers: headers),
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => placeholder)));
  }
}

class WatchLaterPage extends StatelessWidget {
  const WatchLaterPage({super.key, required this.runtime, this.dusty = false});
  final RecRuntime runtime;
  final bool dusty;

  @override
  Widget build(BuildContext context) => Scaffold(
      appBar: AppBar(title: Text(dusty ? '历史吃灰找回' : '稍后再看')),
      body: WatchLaterSheet(runtime: runtime, dusty: dusty));
}

class WatchLaterSheet extends StatelessWidget {
  const WatchLaterSheet({super.key, required this.runtime, this.dusty = false});
  final RecRuntime runtime;
  final bool dusty;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
      valueListenable: runtime.version,
      builder: (context, _, __) {
        final items = dusty
            ? runtime.dustyHistory()
            : runtime.watchLater.listAll().map((e) => e.comic).toList();
        if (items.isEmpty) {
          return Center(child: Text(dusty ? '没有可找回的作品' : '稍后再看为空'));
        }
        return ListView.builder(
            itemCount: items.length,
            itemBuilder: (context, i) {
              final comic = items[i];
              return ListTile(
                  leading: SizedBox(width: 42, child: _Cover(comic)),
                  title: Text(comic.title,
                      maxLines: 2, overflow: TextOverflow.ellipsis),
                  subtitle: Text(_sourceName(comic)),
                  onTap: () => _openComic(context, comic),
                  trailing: IconButton(
                      tooltip: dusty ? '稍后再看' : '移除',
                      onPressed: () => runtime.toggleWatchLater(comic),
                      icon: Icon(dusty
                          ? Icons.bookmark_add_outlined
                          : Icons.bookmark_remove_outlined)));
            });
      });
}
