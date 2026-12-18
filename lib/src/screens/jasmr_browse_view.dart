import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/jasmr_providers.dart';
import '../widgets/jasmr_works_list.dart';

/// Japanese ASMR 首页列表（最新更新）。
class JasmrBrowseView extends ConsumerStatefulWidget {
  final EdgeInsetsGeometry padding;

  const JasmrBrowseView({super.key, this.padding = EdgeInsets.zero});

  @override
  ConsumerState<JasmrBrowseView> createState() => _JasmrBrowseViewState();
}

class _JasmrBrowseViewState extends ConsumerState<JasmrBrowseView> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = ref.read(jasmrBrowseProvider);
      if (state.works.isEmpty && !state.isLoading) {
        ref.read(jasmrBrowseProvider.notifier).refresh();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(jasmrBrowseProvider);
    return JasmrWorksListView(
      works: state.works,
      isLoading: state.isLoading,
      isLoadingMore: state.isLoadingMore,
      error: state.error,
      hasMore: state.hasMore,
      onRefresh: () => ref.read(jasmrBrowseProvider.notifier).refresh(),
      onLoadMore: () => ref.read(jasmrBrowseProvider.notifier).loadMore(),
      padding: widget.padding,
    );
  }
}
