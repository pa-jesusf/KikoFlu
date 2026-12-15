#ifndef RUNNER_FLOATING_LYRIC_PLUGIN_H_
#define RUNNER_FLOATING_LYRIC_PLUGIN_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>

class FloatingLyricWindow;

// Native Windows floating lyric overlay plugin.
// Renders lyrics in an unowned, topmost, borderless Win32 layered tool window
// (WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_NOACTIVATE) so the
// overlay stays out of the taskbar/Alt+Tab, remains visible when the main
// window is minimized or backgrounded, supports full click-through via
// WS_EX_TRANSPARENT, and exits cleanly with the main window.
class FloatingLyricPlugin {
 public:
  explicit FloatingLyricPlugin(flutter::BinaryMessenger* messenger);
  ~FloatingLyricPlugin();

  FloatingLyricPlugin(const FloatingLyricPlugin&) = delete;
  FloatingLyricPlugin& operator=(const FloatingLyricPlugin&) = delete;

  // Destroys the overlay window immediately without emitting onClose to Dart,
  // preserving the user's saved enabled preference when the app exits.
  void Shutdown();

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void NotifyTouchEnabledChanged(bool enabled);
  void NotifyClosedByUser();

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::unique_ptr<FloatingLyricWindow> window_;
  bool is_shutting_down_ = false;
};

#endif  // RUNNER_FLOATING_LYRIC_PLUGIN_H_
