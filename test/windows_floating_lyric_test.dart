import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/floating_lyric_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Windows floating lyrics use the native MethodChannel path', () {
    final serviceSource = File(
      'lib/src/services/floating_lyric_service.dart',
    ).readAsStringSync();
    final providerSource = File(
      'lib/src/providers/floating_lyric_provider.dart',
    ).readAsStringSync();
    final playerControlsSource = File(
      'lib/src/widgets/player/player_controls_widget.dart',
    ).readAsStringSync();

    expect(
      serviceSource,
      contains('bool get _usesDesktopMultiWindow => Platform.isLinux;'),
    );
    expect(
      serviceSource,
      contains(
        '!Platform.isAndroid && !Platform.isWindows && !Platform.isMacOS',
      ),
    );
    expect(
      providerSource,
      contains('if (!Platform.isAndroid && !Platform.isWindows) return;'),
    );
    expect(
      providerSource,
      isNot(contains('if (Platform.isWindows || Platform.isLinux)')),
    );
    expect(playerControlsSource, contains('floatingLyricTouchEnabledProvider'));
    expect(playerControlsSource, contains('floatingLyricClickThrough'));
  });

  test(
    'Windows native overlay configures tool window, topmost, click-through, and shutdown',
    () {
      final headerSource = File(
        'windows/runner/floating_lyric_plugin.h',
      ).readAsStringSync();
      final pluginSource = File(
        'windows/runner/floating_lyric_plugin.cpp',
      ).readAsStringSync();
      final windowHeaderSource = File(
        'windows/runner/flutter_window.h',
      ).readAsStringSync();
      final windowSource = File(
        'windows/runner/flutter_window.cpp',
      ).readAsStringSync();
      final cmakeSource = File(
        'windows/runner/CMakeLists.txt',
      ).readAsStringSync();

      expect(headerSource, contains('class FloatingLyricPlugin'));
      expect(headerSource, contains('void Shutdown();'));

      // Window attributes: hidden from taskbar/Alt+Tab, always on top, no focus steal,
      // per-pixel alpha layered rendering, and click-through toggle.
      expect(pluginSource, contains('WS_EX_TOOLWINDOW'));
      expect(pluginSource, contains('WS_EX_TOPMOST'));
      expect(pluginSource, contains('WS_EX_NOACTIVATE'));
      expect(pluginSource, contains('WS_EX_LAYERED'));
      expect(pluginSource, contains('WS_EX_TRANSPARENT'));
      expect(pluginSource, contains('~static_cast<LONG_PTR>(WS_EX_APPWINDOW)'));
      expect(pluginSource, contains('WS_POPUP'));
      expect(pluginSource, contains('UpdateLayeredWindow'));
      expect(pluginSource, contains('ULW_ALPHA'));
      expect(pluginSource, contains('D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE'));
      expect(pluginSource, contains('MA_NOACTIVATE'));
      expect(pluginSource, contains('HTTRANSPARENT'));

      // Channel contract and bidirectional lock/close callbacks.
      expect(pluginSource, contains('"com.kikoeru.flutter/floating_lyric"'));
      expect(pluginSource, contains('"show"'));
      expect(pluginSource, contains('"hide"'));
      expect(pluginSource, contains('"updateText"'));
      expect(pluginSource, contains('"updateStyle"'));
      expect(pluginSource, contains('"setTouchEnabled"'));
      expect(pluginSource, contains('"onTouchEnabledChanged"'));
      expect(pluginSource, contains('"onClose"'));

      // Regression guard: ReleaseCapture() synchronously dispatches
      // WM_CAPTURECHANGED, so WM_LBUTTONUP must snapshot pressed_button_ first.
      final lbuttonUpIdx = pluginSource.indexOf('case WM_LBUTTONUP:');
      final snapshotIdx = pluginSource.indexOf(
        'const HitTarget pressed = pressed_button_;',
        lbuttonUpIdx,
      );
      final releaseCaptureIdx = pluginSource.indexOf(
        'ReleaseCapture();',
        lbuttonUpIdx,
      );
      expect(lbuttonUpIdx, isNonNegative);
      expect(snapshotIdx, greaterThan(lbuttonUpIdx));
      expect(releaseCaptureIdx, greaterThan(snapshotIdx));

      // Tied to main FlutterWindow lifecycle so overlay exits cleanly with main app.
      expect(windowHeaderSource, contains('floating_lyric_plugin_'));
      expect(windowSource, contains('#include "floating_lyric_plugin.h"'));
      expect(windowSource, contains('std::make_unique<FloatingLyricPlugin>'));
      expect(windowSource, contains('floating_lyric_plugin_->Shutdown()'));

      // CMake build wiring.
      expect(cmakeSource, contains('"floating_lyric_plugin.cpp"'));
      expect(cmakeSource, contains('"d2d1.lib"'));
      expect(cmakeSource, contains('"dwrite.lib"'));
    },
  );

  test(
    'FloatingLyricService forwards native lock and close callbacks',
    () async {
      final service = FloatingLyricService.instance;
      final touchEvents = <bool>[];
      var closeCount = 0;

      final touchSub = service.onTouchEnabledChanged.listen(touchEvents.add);
      final closeSub = service.onClose.listen((_) => closeCount++);
      addTearDown(() async {
        await touchSub.cancel();
        await closeSub.cancel();
      });

      const codec = StandardMethodCodec();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

      await messenger.handlePlatformMessage(
        'com.kikoeru.flutter/floating_lyric',
        codec.encodeMethodCall(
          const MethodCall('onTouchEnabledChanged', {'enabled': false}),
        ),
        (_) {},
      );
      await messenger.handlePlatformMessage(
        'com.kikoeru.flutter/floating_lyric',
        codec.encodeMethodCall(const MethodCall('onClose')),
        (_) {},
      );
      await Future<void>.delayed(Duration.zero);

      expect(touchEvents, [false]);
      expect(closeCount, 1);
    },
  );
}
