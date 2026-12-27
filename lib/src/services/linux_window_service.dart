import 'dart:ui' show AppExitType;

import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart';

import 'audio_player_service.dart';
import 'floating_lyric_service.dart';
import 'log_service.dart';
import 'playback_history_service.dart';

/// 只在 Linux 主引擎中注册，字幕窗继续自行处理关闭事件。
class LinuxWindowService with WindowListener {
  LinuxWindowService._();

  static final instance = LinuxWindowService._();

  bool _closing = false;
  bool get closing => _closing;

  Future<void> initialize() async {
    windowManager.addListener(this);
    await windowManager.setPreventClose(true);
  }

  @override
  void onWindowClose() async {
    if (_closing) return;
    _closing = true;
    try {
      await _prepareToExit().timeout(const Duration(seconds: 5));
    } catch (error) {
      LogService.instance.warning('退出时清理失败: $error', tag: 'Linux');
    } finally {
      if (AudioPlayerService.instance.currentTrack != null) {
        // libmpv 仍可能回调 Dart，让 Flutter 退出整个应用，避免先销毁主引擎。
        await WidgetsBinding.instance.exitApplication(AppExitType.required);
      } else {
        // 空闲时按 GTK 的正常顺序关闭窗口，等渲染资源释放后退出。
        await windowManager.destroy();
      }
    }
  }

  Future<void> _prepareToExit() async {
    // 窗口可能先于首帧显示，避免渲染线程还在初始化时退出。
    await WidgetsBinding.instance.waitUntilFirstFrameRasterized;
    // onStopped 立即读取历史位置，pause 同时保存会话进度。
    await Future.wait<void>([
      PlaybackHistoryService.instance.onStopped(),
      AudioPlayerService.instance.pause(),
      FloatingLyricService.instance.hide(),
    ]);
  }
}
