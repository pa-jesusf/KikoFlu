#include "floating_lyric_plugin.h"

#include <windows.h>
#include <windowsx.h>
#include <d2d1.h>
#include <dwrite.h>
#include <wrl/client.h>

#include <flutter_windows.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <functional>
#include <string>
#include <utility>
#include <variant>

namespace {

using Microsoft::WRL::ComPtr;

constexpr wchar_t kFloatingLyricWindowClassName[] =
    L"KIKOFLU_FLOATING_LYRIC_WINDOW";
constexpr UINT kDefaultDpi = 96;

constexpr float kOuterMarginDip = 6.0f;
constexpr float kToolbarHeightDip = 26.0f;
constexpr float kToolbarGapDip = 4.0f;
constexpr float kToolbarTopSpaceDip = kToolbarHeightDip + kToolbarGapDip;
constexpr float kToolbarButtonSizeDip = 22.0f;
constexpr float kToolbarButtonGapDip = 6.0f;
constexpr float kToolbarPaddingXDip = 6.0f;
constexpr float kToolbarWidthDip =
    kToolbarPaddingXDip * 2.0f + kToolbarButtonSizeDip * 2.0f +
    kToolbarButtonGapDip;
constexpr float kMinCardWidthDip = 120.0f;
constexpr float kMinCardHeightDip = 36.0f;
constexpr float kMaxCardWidthDip = 920.0f;
constexpr float kMaxTextHeightDip = 260.0f;
constexpr float kDefaultBottomOffsetDip = 64.0f;

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return {};
  }
  const int size = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (size <= 0) {
    return {};
  }
  std::wstring result(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      result.data(), size);
  return result;
}

D2D1_COLOR_F ColorFromArgb(uint32_t argb) {
  const float a = static_cast<float>((argb >> 24) & 0xFFU) / 255.0f;
  const float r = static_cast<float>((argb >> 16) & 0xFFU) / 255.0f;
  const float g = static_cast<float>((argb >> 8) & 0xFFU) / 255.0f;
  const float b = static_cast<float>(argb & 0xFFU) / 255.0f;
  return D2D1::ColorF(r, g, b, a);
}

bool TryGetDouble(const flutter::EncodableMap& map,
                  const char* key,
                  double* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* value = std::get_if<double>(&it->second)) {
    *out = *value;
    return true;
  }
  if (const auto* value = std::get_if<int32_t>(&it->second)) {
    *out = static_cast<double>(*value);
    return true;
  }
  if (const auto* value = std::get_if<int64_t>(&it->second)) {
    *out = static_cast<double>(*value);
    return true;
  }
  return false;
}

bool TryGetUint32(const flutter::EncodableMap& map,
                  const char* key,
                  uint32_t* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* value = std::get_if<int32_t>(&it->second)) {
    *out = static_cast<uint32_t>(*value);
    return true;
  }
  if (const auto* value = std::get_if<int64_t>(&it->second)) {
    *out = static_cast<uint32_t>(static_cast<uint64_t>(*value) & 0xFFFFFFFFULL);
    return true;
  }
  return false;
}

bool TryGetBool(const flutter::EncodableMap& map, const char* key, bool* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* value = std::get_if<bool>(&it->second)) {
    *out = *value;
    return true;
  }
  return false;
}

bool TryGetString(const flutter::EncodableMap& map,
                  const char* key,
                  std::string* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* value = std::get_if<std::string>(&it->second)) {
    *out = *value;
    return true;
  }
  return false;
}

bool RectContains(const D2D1_RECT_F& rect, float x, float y) {
  return x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;
}

UINT GetMonitorDpiForPoint(POINT pt) {
  HMONITOR monitor = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
  const UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  return dpi > 0 ? dpi : kDefaultDpi;
}

UINT GetMonitorDpiForWindowSafe(HWND hwnd) {
  HMONITOR monitor = nullptr;
  if (hwnd != nullptr) {
    monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  } else {
    const POINT origin = {0, 0};
    monitor = MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
  }
  const UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  return dpi > 0 ? dpi : kDefaultDpi;
}

}  // namespace

class FloatingLyricWindow {
 public:
  using TouchChangedCallback = std::function<void(bool)>;
  using CloseCallback = std::function<void()>;

  FloatingLyricWindow(TouchChangedCallback on_touch_enabled_changed,
                      CloseCallback on_closed_by_user)
      : on_touch_enabled_changed_(std::move(on_touch_enabled_changed)),
        on_closed_by_user_(std::move(on_closed_by_user)) {}

  ~FloatingLyricWindow() { Destroy(); }

  FloatingLyricWindow(const FloatingLyricWindow&) = delete;
  FloatingLyricWindow& operator=(const FloatingLyricWindow&) = delete;

  bool Show(const std::wstring& text) {
    text_ = text;
    if (!EnsureWindowCreated()) {
      return false;
    }

    is_visible_ = true;
    is_hovered_ = false;
    is_dragging_ = false;
    hovered_button_ = HitTarget::kNone;
    pressed_button_ = HitTarget::kNone;

    ApplyWindowExStyle();
    Render();

    SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW |
                     SWP_FRAMECHANGED);
    return true;
  }

  void Hide() {
    is_visible_ = false;
    is_hovered_ = false;
    is_dragging_ = false;
    hovered_button_ = HitTarget::kNone;
    pressed_button_ = HitTarget::kNone;

    if (hwnd_ != nullptr) {
      if (GetCapture() == hwnd_) {
        ReleaseCapture();
      }
      ShowWindow(hwnd_, SW_HIDE);
    }
  }

  void Destroy() {
    is_visible_ = false;
    is_hovered_ = false;
    is_dragging_ = false;
    hovered_button_ = HitTarget::kNone;
    pressed_button_ = HitTarget::kNone;

    if (hwnd_ != nullptr) {
      if (GetCapture() == hwnd_) {
        ReleaseCapture();
      }
      HWND handle = hwnd_;
      hwnd_ = nullptr;
      DestroyWindow(handle);
    }

    render_target_.Reset();
    dwrite_factory_.Reset();
    d2d_factory_.Reset();
  }

  bool UpdateText(const std::wstring& text) {
    text_ = text;
    if (!is_visible_ || hwnd_ == nullptr) {
      return false;
    }
    Render();
    return true;
  }

  void UpdateStyle(const flutter::EncodableMap& args) {
    double d_value = 0.0;
    uint32_t u_value = 0;

    if (TryGetDouble(args, "fontSize", &d_value)) {
      font_size_ = std::clamp(static_cast<float>(d_value), 8.0f, 72.0f);
    }
    if (TryGetUint32(args, "textColor", &u_value)) {
      text_color_argb_ = u_value;
    }
    if (TryGetUint32(args, "backgroundColor", &u_value)) {
      background_color_argb_ = u_value;
    }
    if (TryGetDouble(args, "cornerRadius", &d_value)) {
      corner_radius_ = std::clamp(static_cast<float>(d_value), 0.0f, 64.0f);
    }
    if (TryGetDouble(args, "paddingHorizontal", &d_value)) {
      padding_horizontal_ = std::clamp(static_cast<float>(d_value), 4.0f, 80.0f);
    }
    if (TryGetDouble(args, "paddingVertical", &d_value)) {
      padding_vertical_ = std::clamp(static_cast<float>(d_value), 2.0f, 60.0f);
    }

    if (is_visible_ && hwnd_ != nullptr) {
      Render();
    }
  }

  void SetTouchEnabled(bool enabled) {
    touch_enabled_ = enabled;

    if (!touch_enabled_) {
      is_hovered_ = false;
      is_dragging_ = false;
      hovered_button_ = HitTarget::kNone;
      pressed_button_ = HitTarget::kNone;
      if (hwnd_ != nullptr && GetCapture() == hwnd_) {
        ReleaseCapture();
      }
    }

    if (hwnd_ != nullptr) {
      ApplyWindowExStyle();
      if (is_visible_) {
        Render();
      }
    }
  }

 private:
  enum class HitTarget {
    kNone,
    kLockButton,
    kCloseButton,
  };

  static LRESULT CALLBACK WndProc(HWND hwnd,
                                  UINT message,
                                  WPARAM wparam,
                                  LPARAM lparam) noexcept {
    if (message == WM_NCCREATE) {
      auto* create_struct = reinterpret_cast<CREATESTRUCTW*>(lparam);
      auto* that =
          static_cast<FloatingLyricWindow*>(create_struct->lpCreateParams);
      SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(that));
      if (that != nullptr) {
        that->hwnd_ = hwnd;
      }
      return DefWindowProcW(hwnd, message, wparam, lparam);
    }

    auto* that = reinterpret_cast<FloatingLyricWindow*>(
        GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (that != nullptr) {
      if (message == WM_NCDESTROY) {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        that->hwnd_ = nullptr;
        return DefWindowProcW(hwnd, message, wparam, lparam);
      }
      return that->HandleMessage(hwnd, message, wparam, lparam);
    }

    return DefWindowProcW(hwnd, message, wparam, lparam);
  }

  bool EnsureWindowClassRegistered() {
    HINSTANCE instance = GetModuleHandleW(nullptr);
    WNDCLASSEXW existing = {};
    existing.cbSize = sizeof(WNDCLASSEXW);
    if (GetClassInfoExW(instance, kFloatingLyricWindowClassName, &existing)) {
      return true;
    }

    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(WNDCLASSEXW);
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = FloatingLyricWindow::WndProc;
    wc.hInstance = instance;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = nullptr;
    wc.lpszClassName = kFloatingLyricWindowClassName;
    return RegisterClassExW(&wc) != 0;
  }

  bool EnsureWindowCreated() {
    if (hwnd_ != nullptr) {
      return true;
    }
    if (!EnsureWindowClassRegistered()) {
      return false;
    }

    DWORD ex_style = WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED |
                     WS_EX_NOACTIVATE;
    if (!touch_enabled_) {
      ex_style |= WS_EX_TRANSPARENT;
    }

    // Create as an unowned top-level popup window (hWndParent == nullptr) so
    // minimizing or hiding the main window never hides the floating lyrics.
    HWND hwnd = CreateWindowExW(
        ex_style, kFloatingLyricWindowClassName, L"", WS_POPUP, 0, 0, 1, 1,
        nullptr, nullptr, GetModuleHandleW(nullptr), this);
    if (hwnd == nullptr) {
      return false;
    }

    hwnd_ = hwnd;
    dpi_ = GetMonitorDpiForWindowSafe(hwnd_);
    return true;
  }

  bool EnsureGraphicsResources() {
    if (!d2d_factory_) {
      HRESULT hr = D2D1CreateFactory(
          D2D1_FACTORY_TYPE_SINGLE_THREADED,
          d2d_factory_.ReleaseAndGetAddressOf());
      if (FAILED(hr)) {
        return false;
      }
    }

    if (!dwrite_factory_) {
      HRESULT hr = DWriteCreateFactory(
          DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
          reinterpret_cast<IUnknown**>(
              dwrite_factory_.ReleaseAndGetAddressOf()));
      if (FAILED(hr)) {
        return false;
      }
    }

    if (!render_target_) {
      const D2D1_RENDER_TARGET_PROPERTIES props = D2D1::RenderTargetProperties(
          D2D1_RENDER_TARGET_TYPE_DEFAULT,
          D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM,
                            D2D1_ALPHA_MODE_PREMULTIPLIED),
          static_cast<float>(kDefaultDpi), static_cast<float>(kDefaultDpi),
          D2D1_RENDER_TARGET_USAGE_NONE, D2D1_FEATURE_LEVEL_DEFAULT);
      HRESULT hr = d2d_factory_->CreateDCRenderTarget(
          &props, render_target_.ReleaseAndGetAddressOf());
      if (FAILED(hr)) {
        return false;
      }
    }

    return true;
  }

  void ApplyWindowExStyle() {
    if (hwnd_ == nullptr) {
      return;
    }

    LONG_PTR ex_style = GetWindowLongPtrW(hwnd_, GWL_EXSTYLE);
    ex_style |= static_cast<LONG_PTR>(WS_EX_TOPMOST | WS_EX_TOOLWINDOW |
                                      WS_EX_LAYERED | WS_EX_NOACTIVATE);
    ex_style &= ~static_cast<LONG_PTR>(WS_EX_APPWINDOW);
    if (touch_enabled_) {
      ex_style &= ~static_cast<LONG_PTR>(WS_EX_TRANSPARENT);
    } else {
      ex_style |= static_cast<LONG_PTR>(WS_EX_TRANSPARENT);
    }

    SetWindowLongPtrW(hwnd_, GWL_EXSTYLE, ex_style);
    SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
  }

  RECT GetTargetWorkArea() const {
    HMONITOR monitor = nullptr;
    if (has_position_) {
      const POINT pt = {anchor_center_x_, anchor_top_y_};
      monitor = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
    } else if (hwnd_ != nullptr) {
      monitor = MonitorFromWindow(hwnd_, MONITOR_DEFAULTTOPRIMARY);
    } else {
      const POINT origin = {0, 0};
      monitor = MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
    }

    MONITORINFO info = {};
    info.cbSize = sizeof(MONITORINFO);
    if (monitor != nullptr && GetMonitorInfoW(monitor, &info)) {
      return info.rcWork;
    }

    RECT fallback = {0, 0, 1920, 1080};
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &fallback, 0);
    return fallback;
  }

  HitTarget HitTestDip(float x_dip, float y_dip) const {
    if (!touch_enabled_ || !is_hovered_) {
      return HitTarget::kNone;
    }
    if (RectContains(lock_button_rect_dip_, x_dip, y_dip)) {
      return HitTarget::kLockButton;
    }
    if (RectContains(close_button_rect_dip_, x_dip, y_dip)) {
      return HitTarget::kCloseButton;
    }
    return HitTarget::kNone;
  }

  void DrawLockIcon(ID2D1RenderTarget* target,
                    const D2D1_RECT_F& bounds,
                    ID2D1Brush* icon_brush,
                    ID2D1Brush* hole_brush) {
    const float cx = (bounds.left + bounds.right) * 0.5f;
    const float cy = (bounds.top + bounds.bottom) * 0.5f;

    const D2D1_ROUNDED_RECT shackle = D2D1::RoundedRect(
        D2D1::RectF(cx - 3.2f, cy - 5.6f, cx + 3.2f, cy + 1.0f), 3.2f, 3.2f);
    target->DrawRoundedRectangle(shackle, icon_brush, 1.5f);

    const D2D1_ROUNDED_RECT body = D2D1::RoundedRect(
        D2D1::RectF(cx - 4.8f, cy - 0.8f, cx + 4.8f, cy + 5.6f), 1.6f, 1.6f);
    target->FillRoundedRectangle(body, icon_brush);

    target->FillEllipse(
        D2D1::Ellipse(D2D1::Point2F(cx, cy + 2.4f), 1.1f, 1.1f), hole_brush);
  }

  void DrawCloseIcon(ID2D1RenderTarget* target,
                     const D2D1_RECT_F& bounds,
                     ID2D1Brush* icon_brush) {
    const float cx = (bounds.left + bounds.right) * 0.5f;
    const float cy = (bounds.top + bounds.bottom) * 0.5f;
    constexpr float kHalf = 3.8f;
    target->DrawLine(D2D1::Point2F(cx - kHalf, cy - kHalf),
                     D2D1::Point2F(cx + kHalf, cy + kHalf), icon_brush, 1.6f);
    target->DrawLine(D2D1::Point2F(cx + kHalf, cy - kHalf),
                     D2D1::Point2F(cx - kHalf, cy + kHalf), icon_brush, 1.6f);
  }

  void Render() {
    if (hwnd_ == nullptr || !EnsureGraphicsResources()) {
      return;
    }

    const RECT work_area = GetTargetWorkArea();
    if (has_position_) {
      dpi_ = GetMonitorDpiForPoint({anchor_center_x_, anchor_top_y_});
    } else {
      dpi_ = GetMonitorDpiForWindowSafe(hwnd_);
    }

    const float scale = static_cast<float>(dpi_) / static_cast<float>(kDefaultDpi);
    const float work_width_dip =
        static_cast<float>(work_area.right - work_area.left) / scale;
    const float max_card_width_dip =
        std::clamp(work_width_dip * 0.82f, 240.0f, kMaxCardWidthDip);
    const float max_text_width_dip =
        std::max(100.0f, max_card_width_dip - padding_horizontal_ * 2.0f);

    ComPtr<IDWriteTextFormat> text_format;
    HRESULT hr = dwrite_factory_->CreateTextFormat(
        L"Microsoft YaHei UI", nullptr, DWRITE_FONT_WEIGHT_BOLD,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, font_size_, L"",
        text_format.GetAddressOf());
    if (FAILED(hr)) {
      return;
    }
    text_format->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
    text_format->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
    text_format->SetWordWrapping(DWRITE_WORD_WRAPPING_WRAP);

    const std::wstring display_text = text_.empty() ? L" " : text_;
    ComPtr<IDWriteTextLayout> text_layout;
    hr = dwrite_factory_->CreateTextLayout(
        display_text.c_str(), static_cast<UINT32>(display_text.size()),
        text_format.Get(), max_text_width_dip, kMaxTextHeightDip,
        text_layout.GetAddressOf());
    if (FAILED(hr)) {
      return;
    }

    DWRITE_TEXT_METRICS metrics = {};
    if (FAILED(text_layout->GetMetrics(&metrics))) {
      return;
    }

    const float measured_text_w = std::min(
        max_text_width_dip,
        std::ceil(metrics.widthIncludingTrailingWhitespace + 2.0f));
    const float measured_text_h =
        std::max(font_size_ * 1.25f, std::ceil(metrics.height + 2.0f));

    const float card_width_dip = std::clamp(
        measured_text_w + padding_horizontal_ * 2.0f + 8.0f,
        kMinCardWidthDip, max_card_width_dip);
    const float card_height_dip =
        std::max(measured_text_h + padding_vertical_ * 2.0f, kMinCardHeightDip);

    const float window_width_dip =
        std::max(card_width_dip, kToolbarWidthDip) + kOuterMarginDip * 2.0f;
    const float window_height_dip =
        kOuterMarginDip + kToolbarTopSpaceDip + card_height_dip + kOuterMarginDip;

    const float card_left_dip = (window_width_dip - card_width_dip) * 0.5f;
    const float card_top_dip = kOuterMarginDip + kToolbarTopSpaceDip;
    card_rect_dip_ = D2D1::RectF(card_left_dip, card_top_dip,
                                 card_left_dip + card_width_dip,
                                 card_top_dip + card_height_dip);

    const float toolbar_left_dip = (window_width_dip - kToolbarWidthDip) * 0.5f;
    const float toolbar_top_dip = kOuterMarginDip;
    toolbar_rect_dip_ = D2D1::RectF(toolbar_left_dip, toolbar_top_dip,
                                    toolbar_left_dip + kToolbarWidthDip,
                                    toolbar_top_dip + kToolbarHeightDip);

    const float btn_top_dip =
        toolbar_top_dip + (kToolbarHeightDip - kToolbarButtonSizeDip) * 0.5f;
    const float lock_left_dip = toolbar_left_dip + kToolbarPaddingXDip;
    const float close_left_dip =
        lock_left_dip + kToolbarButtonSizeDip + kToolbarButtonGapDip;
    lock_button_rect_dip_ =
        D2D1::RectF(lock_left_dip, btn_top_dip,
                    lock_left_dip + kToolbarButtonSizeDip,
                    btn_top_dip + kToolbarButtonSizeDip);
    close_button_rect_dip_ =
        D2D1::RectF(close_left_dip, btn_top_dip,
                    close_left_dip + kToolbarButtonSizeDip,
                    btn_top_dip + kToolbarButtonSizeDip);

    const float inner_text_w =
        std::max(1.0f, card_width_dip - padding_horizontal_ * 2.0f);
    const float inner_text_h =
        std::max(1.0f, card_height_dip - padding_vertical_ * 2.0f);
    text_layout->SetMaxWidth(inner_text_w);
    text_layout->SetMaxHeight(inner_text_h);

    const int pixel_width =
        std::max(1, static_cast<int>(std::ceil(window_width_dip * scale)));
    const int pixel_height =
        std::max(1, static_cast<int>(std::ceil(window_height_dip * scale)));
    const int card_top_px = static_cast<int>(std::round(card_top_dip * scale));

    window_pixel_width_ = pixel_width;
    card_top_px_ = card_top_px;

    if (!has_position_) {
      anchor_center_x_ = static_cast<int>((work_area.left + work_area.right) / 2);
      anchor_top_y_ = static_cast<int>(work_area.bottom) -
                      static_cast<int>(
                          std::round((card_height_dip + kDefaultBottomOffsetDip) *
                                     scale));
      has_position_ = true;
    }

    int win_x = anchor_center_x_ - pixel_width / 2;
    int win_y = anchor_top_y_ - card_top_px;

    if (!is_dragging_) {
      const int min_x = static_cast<int>(work_area.left);
      const int max_x = std::max(min_x, static_cast<int>(work_area.right) - pixel_width);
      const int min_y = static_cast<int>(work_area.top) - card_top_px;
      const int max_y =
          std::max(min_y, static_cast<int>(work_area.bottom) - pixel_height);
      win_x = std::clamp(win_x, min_x, max_x);
      win_y = std::clamp(win_y, min_y, max_y);
    }

    HDC screen_dc = GetDC(nullptr);
    if (screen_dc == nullptr) {
      return;
    }
    HDC mem_dc = CreateCompatibleDC(screen_dc);
    if (mem_dc == nullptr) {
      ReleaseDC(nullptr, screen_dc);
      return;
    }

    BITMAPINFO bmi = {};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = pixel_width;
    bmi.bmiHeader.biHeight = -pixel_height;  // Top-down 32-bit DIB
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    void* bits = nullptr;
    HBITMAP dib =
        CreateDIBSection(screen_dc, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (dib == nullptr || bits == nullptr) {
      DeleteDC(mem_dc);
      ReleaseDC(nullptr, screen_dc);
      return;
    }

    std::memset(bits, 0,
                static_cast<size_t>(pixel_width) *
                    static_cast<size_t>(pixel_height) * 4U);
    HGDIOBJ old_bitmap = SelectObject(mem_dc, dib);

    RECT bind_rect = {0, 0, pixel_width, pixel_height};
    hr = render_target_->BindDC(mem_dc, &bind_rect);
    if (SUCCEEDED(hr)) {
      render_target_->SetDpi(static_cast<float>(dpi_), static_cast<float>(dpi_));
      render_target_->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
      render_target_->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);

      render_target_->BeginDraw();
      render_target_->Clear(D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.0f));

      const float radius = std::min(
          corner_radius_, std::min(card_width_dip, card_height_dip) * 0.5f);
      const D2D1_ROUNDED_RECT card_rr =
          D2D1::RoundedRect(card_rect_dip_, radius, radius);

      D2D1_COLOR_F bg_color = ColorFromArgb(background_color_argb_);
      if (touch_enabled_ && bg_color.a < (1.0f / 255.0f)) {
        // Keep unlocked cards easy to grab even when background opacity is 0%.
        bg_color = is_hovered_ ? D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.24f)
                               : D2D1::ColorF(0.0f, 0.0f, 0.0f, 1.0f / 255.0f);
      }

      if (bg_color.a > 0.0f) {
        ComPtr<ID2D1SolidColorBrush> bg_brush;
        if (SUCCEEDED(render_target_->CreateSolidColorBrush(
                bg_color, bg_brush.GetAddressOf()))) {
          render_target_->FillRoundedRectangle(card_rr, bg_brush.Get());
        }
      }

      if (touch_enabled_ && is_hovered_) {
        ComPtr<ID2D1SolidColorBrush> border_brush;
        if (SUCCEEDED(render_target_->CreateSolidColorBrush(
                D2D1::ColorF(1.0f, 1.0f, 1.0f, 0.22f),
                border_brush.GetAddressOf()))) {
          render_target_->DrawRoundedRectangle(card_rr, border_brush.Get(),
                                               1.0f);
        }
      }

      const D2D1_POINT_2F text_origin = D2D1::Point2F(
          card_left_dip + padding_horizontal_, card_top_dip + padding_vertical_);

      ComPtr<ID2D1SolidColorBrush> shadow_brush;
      if (SUCCEEDED(render_target_->CreateSolidColorBrush(
              D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.72f),
              shadow_brush.GetAddressOf()))) {
        render_target_->DrawTextLayout(
            D2D1::Point2F(text_origin.x + 1.0f, text_origin.y + 1.0f),
            text_layout.Get(), shadow_brush.Get(), D2D1_DRAW_TEXT_OPTIONS_CLIP);
        render_target_->DrawTextLayout(
            D2D1::Point2F(text_origin.x - 1.0f, text_origin.y - 1.0f),
            text_layout.Get(), shadow_brush.Get(), D2D1_DRAW_TEXT_OPTIONS_CLIP);
      }

      ComPtr<ID2D1SolidColorBrush> text_brush;
      if (SUCCEEDED(render_target_->CreateSolidColorBrush(
              ColorFromArgb(text_color_argb_), text_brush.GetAddressOf()))) {
        render_target_->DrawTextLayout(text_origin, text_layout.Get(),
                                       text_brush.Get(),
                                       D2D1_DRAW_TEXT_OPTIONS_CLIP);
      }

      if (touch_enabled_ && is_hovered_) {
        // Invisible 1/255 alpha hit bridge between toolbar and lyric card so
        // moving the pointer up to the lock/close buttons never drops hover.
        ComPtr<ID2D1SolidColorBrush> bridge_brush;
        if (SUCCEEDED(render_target_->CreateSolidColorBrush(
                D2D1::ColorF(0.0f, 0.0f, 0.0f, 1.0f / 255.0f),
                bridge_brush.GetAddressOf()))) {
          const D2D1_RECT_F bridge_rect = D2D1::RectF(
              toolbar_rect_dip_.left - 6.0f, toolbar_rect_dip_.bottom,
              toolbar_rect_dip_.right + 6.0f, card_rect_dip_.top);
          render_target_->FillRectangle(bridge_rect, bridge_brush.Get());
        }

        const D2D1_ROUNDED_RECT pill_rr = D2D1::RoundedRect(
            toolbar_rect_dip_, kToolbarHeightDip * 0.5f,
            kToolbarHeightDip * 0.5f);
        ComPtr<ID2D1SolidColorBrush> pill_bg_brush;
        ComPtr<ID2D1SolidColorBrush> pill_border_brush;
        ComPtr<ID2D1SolidColorBrush> icon_brush;
        ComPtr<ID2D1SolidColorBrush> active_icon_brush;
        if (SUCCEEDED(render_target_->CreateSolidColorBrush(
                D2D1::ColorF(0.08f, 0.08f, 0.10f, 0.36f),
                pill_bg_brush.GetAddressOf())) &&
            SUCCEEDED(render_target_->CreateSolidColorBrush(
                D2D1::ColorF(1.0f, 1.0f, 1.0f, 0.16f),
                pill_border_brush.GetAddressOf())) &&
            SUCCEEDED(render_target_->CreateSolidColorBrush(
                D2D1::ColorF(1.0f, 1.0f, 1.0f, 0.62f),
                icon_brush.GetAddressOf())) &&
            SUCCEEDED(render_target_->CreateSolidColorBrush(
                D2D1::ColorF(1.0f, 1.0f, 1.0f, 0.88f),
                active_icon_brush.GetAddressOf()))) {
          render_target_->FillRoundedRectangle(pill_rr, pill_bg_brush.Get());
          render_target_->DrawRoundedRectangle(pill_rr, pill_border_brush.Get(),
                                               1.0f);

          const bool lock_hovered = hovered_button_ == HitTarget::kLockButton;
          if (lock_hovered) {
            ComPtr<ID2D1SolidColorBrush> hover_brush;
            if (SUCCEEDED(render_target_->CreateSolidColorBrush(
                    D2D1::ColorF(1.0f, 1.0f, 1.0f, 0.18f),
                    hover_brush.GetAddressOf()))) {
              const float cx =
                  (lock_button_rect_dip_.left + lock_button_rect_dip_.right) *
                  0.5f;
              const float cy =
                  (lock_button_rect_dip_.top + lock_button_rect_dip_.bottom) *
                  0.5f;
              render_target_->FillEllipse(
                  D2D1::Ellipse(D2D1::Point2F(cx, cy),
                                kToolbarButtonSizeDip * 0.45f,
                                kToolbarButtonSizeDip * 0.45f),
                  hover_brush.Get());
            }
          }
          DrawLockIcon(
              render_target_.Get(), lock_button_rect_dip_,
              lock_hovered ? active_icon_brush.Get() : icon_brush.Get(),
              pill_bg_brush.Get());

          const bool close_hovered = hovered_button_ == HitTarget::kCloseButton;
          if (close_hovered) {
            ComPtr<ID2D1SolidColorBrush> close_hover_brush;
            if (SUCCEEDED(render_target_->CreateSolidColorBrush(
                    D2D1::ColorF(0.91f, 0.07f, 0.14f, 0.48f),
                    close_hover_brush.GetAddressOf()))) {
              const float cx =
                  (close_button_rect_dip_.left + close_button_rect_dip_.right) *
                  0.5f;
              const float cy =
                  (close_button_rect_dip_.top + close_button_rect_dip_.bottom) *
                  0.5f;
              render_target_->FillEllipse(
                  D2D1::Ellipse(D2D1::Point2F(cx, cy),
                                kToolbarButtonSizeDip * 0.45f,
                                kToolbarButtonSizeDip * 0.45f),
                  close_hover_brush.Get());
            }
          }
          DrawCloseIcon(
              render_target_.Get(), close_button_rect_dip_,
              close_hovered ? active_icon_brush.Get() : icon_brush.Get());
        }
      }

      const HRESULT end_hr = render_target_->EndDraw();
      if (end_hr == D2DERR_RECREATE_TARGET) {
        render_target_.Reset();
      }
    }

    POINT dst_pt = {win_x, win_y};
    SIZE dst_size = {pixel_width, pixel_height};
    POINT src_pt = {0, 0};
    BLENDFUNCTION blend = {};
    blend.BlendOp = AC_SRC_OVER;
    blend.BlendFlags = 0;
    blend.SourceConstantAlpha = 255;
    blend.AlphaFormat = AC_SRC_ALPHA;

    UpdateLayeredWindow(hwnd_, screen_dc, &dst_pt, &dst_size, mem_dc, &src_pt,
                        0, &blend, ULW_ALPHA);

    SelectObject(mem_dc, old_bitmap);
    DeleteObject(dib);
    DeleteDC(mem_dc);
    ReleaseDC(nullptr, screen_dc);
  }

  LRESULT HandleMessage(HWND hwnd,
                        UINT message,
                        WPARAM wparam,
                        LPARAM lparam) noexcept {
    switch (message) {
      case WM_MOUSEACTIVATE:
        return MA_NOACTIVATE;

      case WM_NCHITTEST:
        if (!touch_enabled_) {
          return HTTRANSPARENT;
        }
        return HTCLIENT;

      case WM_SETCURSOR:
        if (LOWORD(lparam) == HTCLIENT && touch_enabled_) {
          POINT pt = {};
          HitTarget target = hovered_button_;
          if (GetCursorPos(&pt) && ScreenToClient(hwnd, &pt)) {
            const float scale =
                static_cast<float>(dpi_) / static_cast<float>(kDefaultDpi);
            target = HitTestDip(static_cast<float>(pt.x) / scale,
                                static_cast<float>(pt.y) / scale);
          }
          const LPCWSTR cursor_id =
              (target != HitTarget::kNone) ? IDC_HAND : IDC_SIZEALL;
          SetCursor(LoadCursorW(nullptr, cursor_id));
          return TRUE;
        }
        break;

      case WM_CLOSE:
        Hide();
        if (on_closed_by_user_) {
          on_closed_by_user_();
        }
        return 0;

      case WM_MOUSEMOVE: {
        if (!touch_enabled_) {
          return 0;
        }
        if (is_dragging_) {
          POINT cursor = {};
          GetCursorPos(&cursor);
          const int new_x = static_cast<int>(
              drag_start_window_pos_.x + (cursor.x - drag_start_cursor_.x));
          const int new_y = static_cast<int>(
              drag_start_window_pos_.y + (cursor.y - drag_start_cursor_.y));
          SetWindowPos(hwnd, HWND_TOPMOST, new_x, new_y, 0, 0,
                       SWP_NOSIZE | SWP_NOACTIVATE);
          anchor_center_x_ = new_x + window_pixel_width_ / 2;
          anchor_top_y_ = new_y + card_top_px_;
          return 0;
        }

        const float scale =
            static_cast<float>(dpi_) / static_cast<float>(kDefaultDpi);
        const float x_dip = static_cast<float>(GET_X_LPARAM(lparam)) / scale;
        const float y_dip = static_cast<float>(GET_Y_LPARAM(lparam)) / scale;

        if (!is_hovered_) {
          is_hovered_ = true;
          TRACKMOUSEEVENT tme = {};
          tme.cbSize = sizeof(TRACKMOUSEEVENT);
          tme.dwFlags = TME_LEAVE;
          tme.hwndTrack = hwnd;
          TrackMouseEvent(&tme);
          hovered_button_ = HitTestDip(x_dip, y_dip);
          Render();
        } else {
          const HitTarget target = HitTestDip(x_dip, y_dip);
          if (target != hovered_button_) {
            hovered_button_ = target;
            Render();
          }
        }
        return 0;
      }

      case WM_MOUSELEAVE:
        if (!is_dragging_ && pressed_button_ == HitTarget::kNone &&
            (is_hovered_ || hovered_button_ != HitTarget::kNone)) {
          is_hovered_ = false;
          hovered_button_ = HitTarget::kNone;
          Render();
        }
        return 0;

      case WM_LBUTTONDOWN: {
        if (!touch_enabled_) {
          return 0;
        }
        const float scale =
            static_cast<float>(dpi_) / static_cast<float>(kDefaultDpi);
        const float x_dip = static_cast<float>(GET_X_LPARAM(lparam)) / scale;
        const float y_dip = static_cast<float>(GET_Y_LPARAM(lparam)) / scale;

        const HitTarget target = HitTestDip(x_dip, y_dip);
        if (target != HitTarget::kNone) {
          pressed_button_ = target;
          SetCapture(hwnd);
          return 0;
        }

        is_dragging_ = true;
        GetCursorPos(&drag_start_cursor_);
        RECT rc = {};
        GetWindowRect(hwnd, &rc);
        drag_start_window_pos_ = {rc.left, rc.top};
        SetCapture(hwnd);
        return 0;
      }

      case WM_LBUTTONUP: {
        // Snapshot drag/button state BEFORE ReleaseCapture(), because
        // ReleaseCapture() synchronously dispatches WM_CAPTURECHANGED and
        // resets is_dragging_ and pressed_button_.
        const bool was_dragging = is_dragging_;
        const HitTarget pressed = pressed_button_;
        is_dragging_ = false;
        pressed_button_ = HitTarget::kNone;

        if (GetCapture() == hwnd) {
          ReleaseCapture();
        }

        if (was_dragging) {
          const UINT current_dpi = GetMonitorDpiForWindowSafe(hwnd);
          if (current_dpi != dpi_) {
            dpi_ = current_dpi;
          }
          Render();
          return 0;
        }

        if (pressed != HitTarget::kNone) {
          const float scale =
              static_cast<float>(dpi_) / static_cast<float>(kDefaultDpi);
          const float x_dip = static_cast<float>(GET_X_LPARAM(lparam)) / scale;
          const float y_dip = static_cast<float>(GET_Y_LPARAM(lparam)) / scale;
          const HitTarget released = HitTestDip(x_dip, y_dip);

          if (pressed == released) {
            if (pressed == HitTarget::kLockButton) {
              SetTouchEnabled(false);
              if (on_touch_enabled_changed_) {
                on_touch_enabled_changed_(false);
              }
            } else if (pressed == HitTarget::kCloseButton) {
              Hide();
              if (on_closed_by_user_) {
                on_closed_by_user_();
              }
            }
          } else {
            hovered_button_ = released;
            if (!RectContains(card_rect_dip_, x_dip, y_dip) &&
                !RectContains(toolbar_rect_dip_, x_dip, y_dip)) {
              is_hovered_ = false;
            }
            Render();
          }
        }
        return 0;
      }

      case WM_CAPTURECHANGED:
        is_dragging_ = false;
        pressed_button_ = HitTarget::kNone;
        return 0;

      case WM_DPICHANGED: {
        const UINT new_dpi = HIWORD(wparam);
        if (new_dpi > 0) {
          dpi_ = new_dpi;
          if (is_visible_) {
            Render();
          }
        }
        return 0;
      }

      case WM_DISPLAYCHANGE:
        if (is_visible_) {
          Render();
        }
        return 0;
    }

    return DefWindowProcW(hwnd, message, wparam, lparam);
  }

  TouchChangedCallback on_touch_enabled_changed_;
  CloseCallback on_closed_by_user_;

  HWND hwnd_ = nullptr;
  UINT dpi_ = kDefaultDpi;
  bool is_visible_ = false;
  bool touch_enabled_ = true;
  bool is_hovered_ = false;
  bool is_dragging_ = false;
  HitTarget hovered_button_ = HitTarget::kNone;
  HitTarget pressed_button_ = HitTarget::kNone;

  bool has_position_ = false;
  int anchor_center_x_ = 0;
  int anchor_top_y_ = 0;
  int window_pixel_width_ = 1;
  int card_top_px_ = 0;

  POINT drag_start_cursor_ = {0, 0};
  POINT drag_start_window_pos_ = {0, 0};

  D2D1_RECT_F card_rect_dip_ = {};
  D2D1_RECT_F toolbar_rect_dip_ = {};
  D2D1_RECT_F lock_button_rect_dip_ = {};
  D2D1_RECT_F close_button_rect_dip_ = {};

  std::wstring text_ = L"\x266A - \x266A";
  float font_size_ = 14.0f;
  uint32_t text_color_argb_ = 0xFFFFFFFFU;
  uint32_t background_color_argb_ = 0xE02196F3U;
  float corner_radius_ = 16.0f;
  float padding_horizontal_ = 20.0f;
  float padding_vertical_ = 10.0f;

  ComPtr<ID2D1Factory> d2d_factory_;
  ComPtr<IDWriteFactory> dwrite_factory_;
  ComPtr<ID2D1DCRenderTarget> render_target_;
};

FloatingLyricPlugin::FloatingLyricPlugin(flutter::BinaryMessenger* messenger) {
  window_ = std::make_unique<FloatingLyricWindow>(
      [this](bool enabled) { NotifyTouchEnabledChanged(enabled); },
      [this]() { NotifyClosedByUser(); });

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "com.kikoeru.flutter/floating_lyric",
      &flutter::StandardMethodCodec::GetInstance());

  channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleMethodCall(call, std::move(result));
      });
}

FloatingLyricPlugin::~FloatingLyricPlugin() {
  Shutdown();
}

void FloatingLyricPlugin::Shutdown() {
  if (is_shutting_down_) {
    return;
  }
  is_shutting_down_ = true;

  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
  }
  if (window_) {
    window_->Destroy();
    window_.reset();
  }
}

void FloatingLyricPlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (is_shutting_down_ || !window_) {
    result->Success(flutter::EncodableValue(false));
    return;
  }

  const std::string& method = call.method_name();
  const auto* args =
      call.arguments() != nullptr
          ? std::get_if<flutter::EncodableMap>(call.arguments())
          : nullptr;

  if (method == "show") {
    std::string text = "\xE2\x99\xAA - \xE2\x99\xAA";
    if (args != nullptr) {
      TryGetString(*args, "text", &text);
      window_->UpdateStyle(*args);
      bool touch_enabled = true;
      if (TryGetBool(*args, "touchEnabled", &touch_enabled)) {
        window_->SetTouchEnabled(touch_enabled);
      }
    }
    const bool shown = window_->Show(Utf8ToWide(text));
    result->Success(flutter::EncodableValue(shown));
    return;
  }

  if (method == "hide") {
    window_->Hide();
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "updateText") {
    std::string text;
    if (args != nullptr) {
      TryGetString(*args, "text", &text);
    }
    const bool updated = window_->UpdateText(Utf8ToWide(text));
    result->Success(flutter::EncodableValue(updated));
    return;
  }

  if (method == "updateStyle") {
    if (args != nullptr) {
      window_->UpdateStyle(*args);
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "setTouchEnabled") {
    bool enabled = true;
    if (args != nullptr) {
      TryGetBool(*args, "enabled", &enabled);
    }
    window_->SetTouchEnabled(enabled);
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "hasPermission" || method == "requestPermission") {
    result->Success(flutter::EncodableValue(true));
    return;
  }

  result->NotImplemented();
}

void FloatingLyricPlugin::NotifyTouchEnabledChanged(bool enabled) {
  if (is_shutting_down_ || !channel_) {
    return;
  }
  flutter::EncodableMap args;
  args[flutter::EncodableValue("enabled")] = flutter::EncodableValue(enabled);
  channel_->InvokeMethod("onTouchEnabledChanged",
                         std::make_unique<flutter::EncodableValue>(args));
}

void FloatingLyricPlugin::NotifyClosedByUser() {
  if (is_shutting_down_ || !channel_) {
    return;
  }
  channel_->InvokeMethod("onClose", nullptr);
}
