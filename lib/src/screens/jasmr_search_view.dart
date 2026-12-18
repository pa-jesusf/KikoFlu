import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/jasmr_providers.dart';
import '../widgets/jasmr_works_list.dart';
import '../../l10n/app_localizations.dart';

/// Japanese ASMR 搜索视图：支持 RJ 编号、标题、声优、社团等关键词。
class JasmrSearchView extends ConsumerStatefulWidget {
  final double bottomPadding;

  const JasmrSearchView({super.key, this.bottomPadding = 16});

  @override
  ConsumerState<JasmrSearchView> createState() => _JasmrSearchViewState();
}

class _JasmrSearchViewState extends ConsumerState<JasmrSearchView> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _focusNode = FocusNode();

  static const List<String> _hotKeywords = [
    'KU100',
    'バイノーラル',
    '耳舐め',
    '添い寝',
    '囁き',
    '睡眠導入',
  ];

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _submit([String? value]) {
    final keyword = (value ?? _controller.text).trim();
    if (keyword.isEmpty) return;
    if (_controller.text != keyword) {
      _controller.text = keyword;
      _controller.selection = TextSelection.collapsed(offset: keyword.length);
    }
    _focusNode.unfocus();
    ref.read(jasmrSearchProvider.notifier).search(keyword);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);
    final state = ref.watch(jasmrSearchProvider);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: TextField(
            controller: _controller,
            focusNode: _focusNode,
            textInputAction: TextInputAction.search,
            onSubmitted: _submit,
            decoration: InputDecoration(
              hintText: s.jasmrSearchHint,
              prefixIcon: const Icon(Icons.search),
              suffixIcon: ValueListenableBuilder<TextEditingValue>(
                valueListenable: _controller,
                builder: (context, value, child) {
                  if (value.text.isEmpty) return const SizedBox.shrink();
                  return IconButton(
                    icon: const Icon(Icons.clear),
                    tooltip: s.clear,
                    onPressed: () {
                      _controller.clear();
                      ref.read(jasmrSearchProvider.notifier).clear();
                    },
                  );
                },
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
          ),
        ),
        Expanded(
          child: state.hasSearched
              ? JasmrWorksListView(
                  works: state.works,
                  isLoading: state.isLoading,
                  isLoadingMore: state.isLoadingMore,
                  error: state.error,
                  hasMore: state.hasMore,
                  hasSearched: true,
                  onRefresh: () => ref
                      .read(jasmrSearchProvider.notifier)
                      .search(state.query),
                  onLoadMore: () =>
                      ref.read(jasmrSearchProvider.notifier).loadMore(),
                  padding: EdgeInsets.fromLTRB(16, 4, 16, widget.bottomPadding),
                )
              : ListView(
                  padding: EdgeInsets.fromLTRB(16, 8, 16, widget.bottomPadding),
                  children: [
                    Text(
                      s.jasmrSearchTip,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      s.jasmrSearchHot,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: _hotKeywords
                          .map(
                            (keyword) => ActionChip(
                              label: Text(keyword),
                              onPressed: () => _submit(keyword),
                            ),
                          )
                          .toList(),
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}
