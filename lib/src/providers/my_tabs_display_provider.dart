import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// "我的"页面里的标签页种类。
///
/// 历史记录已从"我的"里移除（改为只保留在线标记、播放列表、已下载、
/// 字幕库和 Japanese ASMR 本地库），因此这里不再包含 history。
enum MyTabKind {
  onlineMarks('online_marks'),
  playlists('playlists'),
  downloads('downloads'),
  subtitleLibrary('subtitle_library'),
  jasmrLibrary('jasmr_library');

  const MyTabKind(this.storageKey);

  final String storageKey;

  static MyTabKind? fromStorageKey(String key) {
    for (final kind in MyTabKind.values) {
      if (kind.storageKey == key) return kind;
    }
    return null;
  }
}

/// "我的"界面标签页显示设置：既决定顺序，也决定是否显示。
class MyTabsDisplaySettings {
  /// 用户排定的顺序（只包含已知的标签种类）。
  final List<MyTabKind> order;

  /// 被关闭的标签页。
  final Set<MyTabKind> disabled;

  const MyTabsDisplaySettings({
    required this.order,
    required this.disabled,
  });

  static const List<MyTabKind> defaultOrder = [
    MyTabKind.onlineMarks,
    MyTabKind.playlists,
    MyTabKind.downloads,
    MyTabKind.subtitleLibrary,
    MyTabKind.jasmrLibrary,
  ];

  factory MyTabsDisplaySettings.defaults() => const MyTabsDisplaySettings(
    order: defaultOrder,
    disabled: <MyTabKind>{},
  );

  bool isEnabled(MyTabKind kind) => !disabled.contains(kind);

  /// 实际要显示的标签页，按用户顺序。
  List<MyTabKind> get visibleKinds =>
      order.where((kind) => isEnabled(kind)).toList(growable: false);

  MyTabsDisplaySettings copyWith({
    List<MyTabKind>? order,
    Set<MyTabKind>? disabled,
  }) {
    return MyTabsDisplaySettings(
      order: order ?? this.order,
      disabled: disabled ?? this.disabled,
    );
  }
}

/// "我的"界面标签页显示设置控制器
class MyTabsDisplaySettingsNotifier
    extends StateNotifier<MyTabsDisplaySettings> {
  // 旧版本按标签分别存开关，迁移时读取一次。
  static const String _orderKey = 'my_tabs_order_v2';
  static const String _disabledKey = 'my_tabs_disabled_v2';
  static const String _legacyOnlineMarksKey = 'my_tabs_show_online_marks';
  static const String _legacyPlaylistsKey = 'my_tabs_show_playlists';
  static const String _legacySubtitleLibraryKey =
      'my_tabs_show_subtitle_library';

  bool _changedLocally = false;

  MyTabsDisplaySettingsNotifier()
    : super(MyTabsDisplaySettings.defaults()) {
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted || _changedLocally) return;

      final storedOrder = prefs.getStringList(_orderKey);
      final order = <MyTabKind>[];
      if (storedOrder != null) {
        for (final key in storedOrder) {
          final kind = MyTabKind.fromStorageKey(key);
          if (kind != null && !order.contains(kind)) order.add(kind);
        }
      }
      // 新增的标签种类补在末尾，保证升级后不会凭空消失。
      for (final kind in MyTabsDisplaySettings.defaultOrder) {
        if (!order.contains(kind)) order.add(kind);
      }

      final disabled = <MyTabKind>{};
      final storedDisabled = prefs.getStringList(_disabledKey);
      if (storedDisabled != null) {
        for (final key in storedDisabled) {
          final kind = MyTabKind.fromStorageKey(key);
          if (kind != null) disabled.add(kind);
        }
      } else {
        // 迁移旧版三个开关（旧版本里 已下载 / Japanese ASMR 是强制显示的）。
        if (prefs.getBool(_legacyOnlineMarksKey) == false) {
          disabled.add(MyTabKind.onlineMarks);
        }
        if (prefs.getBool(_legacyPlaylistsKey) == false) {
          disabled.add(MyTabKind.playlists);
        }
        if (prefs.getBool(_legacySubtitleLibraryKey) == false) {
          disabled.add(MyTabKind.subtitleLibrary);
        }
      }

      state = MyTabsDisplaySettings(order: order, disabled: disabled);
    } catch (e) {
      state = MyTabsDisplaySettings.defaults();
    }
  }

  Future<void> setEnabled(MyTabKind kind, bool enabled) async {
    _changedLocally = true;
    final disabled = Set<MyTabKind>.from(state.disabled);
    if (enabled) {
      disabled.remove(kind);
    } else {
      // 至少保留一个标签页，否则"我的"会变成空白页。
      if (state.visibleKinds.length <= 1 && state.isEnabled(kind)) return;
      disabled.add(kind);
    }
    state = state.copyWith(disabled: disabled);
    await _save();
  }

  Future<void> reorder(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;
    _changedLocally = true;
    final order = List<MyTabKind>.from(state.order);
    if (oldIndex < 0 || oldIndex >= order.length) return;
    var target = newIndex;
    if (target > oldIndex) target -= 1;
    if (target < 0) target = 0;
    if (target >= order.length) target = order.length - 1;
    final item = order.removeAt(oldIndex);
    order.insert(target, item);
    state = state.copyWith(order: order);
    await _save();
  }

  Future<void> resetToDefault() async {
    _changedLocally = true;
    state = MyTabsDisplaySettings.defaults();
    await _save();
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        _orderKey,
        state.order.map((kind) => kind.storageKey).toList(),
      );
      await prefs.setStringList(
        _disabledKey,
        state.disabled.map((kind) => kind.storageKey).toList(),
      );
    } catch (e) {
      // 保存失败时静默处理
    }
  }
}

/// "我的"界面标签页显示设置提供者
final myTabsDisplayProvider =
    StateNotifierProvider<MyTabsDisplaySettingsNotifier, MyTabsDisplaySettings>(
      (ref) {
        return MyTabsDisplaySettingsNotifier();
      },
    );