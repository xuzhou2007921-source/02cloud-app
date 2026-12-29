#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "platform_channel.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool start_hidden)
    : project_(project), start_hidden_(start_hidden) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  platform_channel::Register(flutter_controller_->engine()->messenger(),
                             GetHandle());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (!start_hidden_) {
      this->Show();
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  platform_channel::Shutdown();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Platform layer first: tray callback/menu, close-to-tray, session
  // end, guarded proxy restore on destroy.
  LRESULT platform_result = 0;
  if (platform_channel::HandleMessage(hwnd, message, wparam, lparam,
                                      &platform_result)) {
    return platform_result;
  }

  // Minimum window size (logical px, DPI-scaled), clamped to the active
  // monitor work area so 1080p@150% or 1366x768@125% never clips behind
  // the taskbar.
  if (message == WM_GETMINMAXINFO) {
    UINT dpi = ::GetDpiForWindow(hwnd);
    double scale = dpi > 0 ? dpi / 96.0 : 1.0;
    LONG min_w = static_cast<LONG>(820 * scale);
    LONG min_h = static_cast<LONG>(540 * scale);
    HMONITOR mon = ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (mon && ::GetMonitorInfoW(mon, &mi)) {
      LONG work_w = mi.rcWork.right - mi.rcWork.left;
      LONG work_h = mi.rcWork.bottom - mi.rcWork.top;
      if (work_w > 0 && min_w > work_w - 32) min_w = work_w - 32;
      if (work_h > 0 && min_h > work_h - 32) min_h = work_h - 32;
    }
    auto* info = reinterpret_cast<MINMAXINFO*>(lparam);
    info->ptMinTrackSize.x = min_w > 480 ? min_w : 480;
    info->ptMinTrackSize.y = min_h > 360 ? min_h : 360;
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
