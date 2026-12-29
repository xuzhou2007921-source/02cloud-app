#ifndef RUNNER_PLATFORM_CHANNEL_H_
#define RUNNER_PLATFORM_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <windows.h>

namespace platform_channel {

// Registers the "com.portal02.cloud/windows" and
// "com.portal02.cloud/secure" method channels and installs the tray
// icon owned by |hwnd|. Call once from FlutterWindow::OnCreate.
void Register(flutter::BinaryMessenger* messenger, HWND hwnd);

// Gives the platform layer first crack at window messages (tray
// callback/menu, close-to-tray, session end). Returns true and sets
// |*result| when the message was handled.
bool HandleMessage(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam,
                   LRESULT* result);

// Removes the tray icon and restores any guarded system-proxy state.
// Idempotent; called on window destroy.
void Shutdown();

}  // namespace platform_channel

#endif  // RUNNER_PLATFORM_CHANNEL_H_
