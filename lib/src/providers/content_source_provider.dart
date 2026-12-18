import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 内容来源：asmr.one（原服务器）或 Japanese ASMR（本地解析数据源）。
enum ContentSource { asmrOne, japaneseAsmr }

final contentSourceProvider = StateProvider<ContentSource>(
  (ref) => ContentSource.asmrOne,
);
