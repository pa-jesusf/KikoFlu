import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/jasmr_providers.dart';
import '../widgets/jasmr_works_list.dart';
import '../widgets/review_progress_dialog.dart';
import '../../l10n/app_localizations.dart';

/// “我的”里的 Japanese ASMR 本地收藏列表。
class JasmrLibraryScreen extends ConsumerStatefulWidget {
  final double topInset;

  const JasmrLibraryScreen({super.key, this.topInset = 0});

  @override
  ConsumerState<JasmrLibraryScreen> createState() => _JasmrLibraryScreenState();
}

class _JasmrLibraryScreenState extends ConsumerState<JasmrLibraryScreen> {
  final TextEditingController _searchController = TextEditingController();

  static const List<String> _progressFilters = [
    'marked',
    'listening',
    'listened',
    'replay',
    'postponed',
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(jasmrLibraryProvider.notifier).load();
      }
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);

    ref.listen<int>(jasmrLocalRevisionProvider, (previous, next) {
      ref.read(jasmrLibraryProvider.notifier).load();
    });

    final state = ref.watch(jasmrLibraryProvider);
    const horizontalPadding = 16.0;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(height: widget.topInset),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              horizontalPadding,
              4,
              horizontalPadding,
              6,
            ),
            child: TextField(
              controller: _searchController,
              textInputAction: TextInputAction.search,
              onChanged: (_) => setState(() {}),
              onSubmitted: (value) => ref
                  .read(jasmrLibraryProvider.notifier)
                  .setKeyword(value.trim()),
              decoration: InputDecoration(
                isDense: true,
                hintText: s.search,
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: _searchController.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _searchController.clear();
                          ref
                              .read(jasmrLibraryProvider.notifier)
                              .setKeyword('');
                          setState(() {});
                        },
                      ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(
                horizontal: horizontalPadding,
              ),
              children: [
                _filterChip(
                  context,
                  label: s.jasmrAll,
                  selected: state.progressFilter == null,
                  onSelected: () => ref
                      .read(jasmrLibraryProvider.notifier)
                      .setProgressFilter(null),
                ),
                for (final filter in _progressFilters)
                  _filterChip(
                    context,
                    label: ReviewProgressDialog.getProgressLabel(
                      filter,
                      context,
                    ),
                    selected: state.progressFilter == filter,
                    onSelected: () => ref
                        .read(jasmrLibraryProvider.notifier)
                        .setProgressFilter(filter),
                  ),
              ],
            ),
          ),
          if (state.categories.isNotEmpty)
            SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: horizontalPadding,
                ),
                children: [
                  _filterChip(
                    context,
                    label: s.jasmrCategory,
                    selected: state.categoryFilter == null,
                    onSelected: () => ref
                        .read(jasmrLibraryProvider.notifier)
                        .setCategoryFilter(null),
                  ),
                  for (final category in state.categories)
                    _filterChip(
                      context,
                      label: category,
                      selected: state.categoryFilter == category,
                      onSelected: () => ref
                          .read(jasmrLibraryProvider.notifier)
                          .setCategoryFilter(category),
                    ),
                ],
              ),
            ),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(
                horizontal: horizontalPadding,
              ),
              children: [
                _filterChip(
                  context,
                  label: s.jasmrAll,
                  selected: state.minRating == 0,
                  onSelected: () =>
                      ref.read(jasmrLibraryProvider.notifier).setMinRating(0),
                ),
                for (final star in const [3, 4, 5])
                  _filterChip(
                    context,
                    label: '$star★+',
                    selected: state.minRating == star,
                    onSelected: () => ref
                        .read(jasmrLibraryProvider.notifier)
                        .setMinRating(star),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Expanded(
            child: JasmrWorksListView(
              works: state.works,
              isLoading: state.isLoading,
              isLoadingMore: false,
              error: state.error,
              hasMore: false,
              emptyMessage: s.jasmrNoLibrary,
              onRefresh: () => ref.read(jasmrLibraryProvider.notifier).load(),
              onLoadMore: () {},
              padding: const EdgeInsets.fromLTRB(
                horizontalPadding,
                4,
                horizontalPadding,
                96,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _filterChip(
    BuildContext context, {
    required String label,
    required bool selected,
    required VoidCallback onSelected,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        onSelected: (_) => onSelected(),
      ),
    );
  }
}
