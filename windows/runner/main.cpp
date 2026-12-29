#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <string>
#include <vector>

#include "core_helper.h"
#include "flutter_window.h"
#include "utils.h"

namespace {

// Single-instance: if another 02 云 window exists, focus it and exit.
// The window class name must match win32_window.cpp.
bool FocusExistingInstance() {
  HANDLE mutex =
      ::CreateMutexW(nullptr, TRUE, L"Local\\com.portal02.cloud.single");
  if (!mutex) return false;
  if (::GetLastError() != ERROR_ALREADY_EXISTS) {
    // First instance; keep the mutex for the process lifetime.
    return false;
  }
  ::CloseHandle(mutex);
  HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"02 云");
  if (existing) {
    ::ShowWindow(existing, SW_RESTORE);
    ::SetForegroundWindow(existing);
  }
  return true;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t* command_line, _In_ int show_command) {
  // Core supervisor mode: our own exe relaunched (elevated for TUN) to
  // own sing-box.exe. No window, no Flutter. See core_helper.h.
  if (core_helper::IsHelperInvocation()) {
    return core_helper::Run();
  }

  if (FocusExistingInstance()) {
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments = GetCommandLineArguments();

  bool start_minimized = false;
  for (const std::string& arg : command_line_arguments) {
    if (arg == "--minimized") start_minimized = true;
  }

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, start_minimized);
  // Default desktop size (logical px, DPI-scaled by Win32Window::Create),
  // clamped to the primary monitor work area so high-DPI 1080p/768p
  // screens never clip behind the taskbar.
  RECT work_area{};
  if (!::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0)) {
    work_area.left = 0;
    work_area.top = 0;
    work_area.right = ::GetSystemMetrics(SM_CXSCREEN);
    work_area.bottom = ::GetSystemMetrics(SM_CYSCREEN);
  }
  UINT dpi = ::GetDpiForSystem();
  double scale = dpi > 0 ? dpi / 96.0 : 1.0;
  int work_x = static_cast<int>(work_area.left / scale);
  int work_y = static_cast<int>(work_area.top / scale);
  int work_w = static_cast<int>((work_area.right - work_area.left) / scale);
  int work_h = static_cast<int>((work_area.bottom - work_area.top) / scale);

  int target_w = 1080;
  int target_h = 720;
  if (work_w > 0 && target_w > work_w - 40) {
    target_w = work_w - 40 > 720 ? work_w - 40 : (work_w > 480 ? work_w : 480);
  }
  if (work_h > 0 && target_h > work_h - 40) {
    target_h = work_h - 40 > 500 ? work_h - 40 : (work_h > 360 ? work_h : 360);
  }
  Win32Window::Size size(static_cast<unsigned int>(target_w),
                         static_cast<unsigned int>(target_h));
  int origin_x = work_w > target_w ? work_x + (work_w - target_w) / 2 : work_x;
  int origin_y = work_h > target_h ? work_y + (work_h - target_h) / 2 : work_y;
  Win32Window::Point origin(
      origin_x > 0 ? static_cast<unsigned int>(origin_x) : 0,
      origin_y > 0 ? static_cast<unsigned int>(origin_y) : 0);
  if (!window.Create(L"02 云", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
