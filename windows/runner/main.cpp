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
  // centered on the primary monitor.
  Win32Window::Size size(1080, 720);
  int screen_width = ::GetSystemMetrics(SM_CXSCREEN);
  int screen_height = ::GetSystemMetrics(SM_CYSCREEN);
  Win32Window::Point origin(
      screen_width > static_cast<int>(size.width)
          ? static_cast<unsigned int>(
                (screen_width - static_cast<int>(size.width)) / 2)
          : 10,
      screen_height > static_cast<int>(size.height)
          ? static_cast<unsigned int>(
                (screen_height - static_cast<int>(size.height)) / 2)
          : 10);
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
