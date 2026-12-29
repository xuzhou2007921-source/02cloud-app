#include "platform_channel.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <shellapi.h>
#include <wincrypt.h>
#include <wininet.h>

#include <cstdio>
#include <cwchar>
#include <memory>
#include <string>
#include <vector>

#include "resource.h"

namespace platform_channel {
namespace {

constexpr UINT kTrayCallbackMessage = WM_APP + 1;
constexpr UINT kTrayIconId = 1;
constexpr UINT kMenuShow = 1001;
constexpr UINT kMenuConnect = 1002;
constexpr UINT kMenuDisconnect = 1003;
constexpr UINT kMenuQuit = 1004;
constexpr wchar_t kInternetSettingsKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings";
constexpr wchar_t kRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kAutostartValue[] = L"02Cloud";

HWND g_hwnd = nullptr;
std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
    g_windows_channel;
std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
    g_secure_channel;
bool g_tray_added = false;
bool g_connected = false;
bool g_close_to_tray = true;
bool g_quitting = false;
bool g_quit_requested = false;
UINT g_taskbar_created_message = 0;
HANDLE g_core_job = nullptr;
std::wstring g_proxy_guard_file;
std::wstring g_config_file;
std::wstring g_tray_tooltip = L"02 云";

bool AttachProcessToCoreJob(DWORD pid) {
  if (pid == 0) return false;
  if (!g_core_job) {
    g_core_job = ::CreateJobObjectW(nullptr, nullptr);
    if (!g_core_job) return false;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION info{};
    info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!::SetInformationJobObject(
            g_core_job, JobObjectExtendedLimitInformation, &info,
            sizeof(info))) {
      ::CloseHandle(g_core_job);
      g_core_job = nullptr;
      return false;
    }
  }
  HANDLE process =
      ::OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, FALSE, pid);
  if (!process) return false;
  bool ok = ::AssignProcessToJobObject(g_core_job, process) != FALSE;
  ::CloseHandle(process);
  return ok;
}

void CleanupCoreResources() {
  if (g_core_job) {
    ::CloseHandle(g_core_job);
    g_core_job = nullptr;
  }
  if (!g_config_file.empty()) {
    ::DeleteFileW(g_config_file.c_str());
    g_config_file.clear();
  }
}

// ------------------------------------------------------------ utf helpers
std::wstring Utf16FromUtf8(const std::string& utf8) {
  if (utf8.empty()) return std::wstring();
  int len = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                  static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(len), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                        static_cast<int>(utf8.size()), out.data(), len);
  return out;
}

std::string Utf8FromUtf16(const std::wstring& utf16) {
  if (utf16.empty()) return std::string();
  int len = ::WideCharToMultiByte(CP_UTF8, 0, utf16.data(),
                                  static_cast<int>(utf16.size()), nullptr, 0,
                                  nullptr, nullptr);
  if (len <= 0) return std::string();
  std::string out(static_cast<size_t>(len), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, utf16.data(),
                        static_cast<int>(utf16.size()), out.data(), len,
                        nullptr, nullptr);
  return out;
}

std::wstring QuoteArg(const std::wstring& arg) {
  if (arg.find_first_of(L" \t\"") == std::wstring::npos) return arg;
  std::wstring out = L"\"";
  size_t backslashes = 0;
  for (wchar_t c : arg) {
    if (c == L'\\') {
      ++backslashes;
      continue;
    }
    if (c == L'"') {
      out.append(backslashes * 2 + 1, L'\\');
      out += L'"';
    } else {
      out.append(backslashes, L'\\');
      out += c;
    }
    backslashes = 0;
  }
  out.append(backslashes * 2, L'\\');
  out += L'"';
  return out;
}

std::wstring ExePath() {
  wchar_t buffer[MAX_PATH];
  DWORD len = ::GetModuleFileNameW(nullptr, buffer, MAX_PATH);
  return len > 0 ? std::wstring(buffer, len) : std::wstring();
}

// ------------------------------------------------------- encodable helpers
const flutter::EncodableMap* AsMap(const flutter::EncodableValue* value) {
  return value ? std::get_if<flutter::EncodableMap>(value) : nullptr;
}

std::string GetString(const flutter::EncodableMap& map, const char* key) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return std::string();
  const auto* s = std::get_if<std::string>(&it->second);
  return s ? *s : std::string();
}

bool GetBool(const flutter::EncodableMap& map, const char* key,
             bool fallback = false) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return fallback;
  const auto* b = std::get_if<bool>(&it->second);
  return b ? *b : fallback;
}

int64_t GetInt(const flutter::EncodableMap& map, const char* key) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return 0;
  if (const auto* i = std::get_if<int32_t>(&it->second)) return *i;
  if (const auto* i = std::get_if<int64_t>(&it->second)) return *i;
  return 0;
}

std::vector<std::string> GetStringList(const flutter::EncodableMap& map,
                                       const char* key) {
  std::vector<std::string> out;
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return out;
  const auto* list = std::get_if<flutter::EncodableList>(&it->second);
  if (!list) return out;
  for (const auto& item : *list) {
    if (const auto* s = std::get_if<std::string>(&item)) out.push_back(*s);
  }
  return out;
}

// ------------------------------------------------------------ system proxy
struct ProxySettings {
  bool enabled = false;
  std::wstring server;
  std::wstring override;
};

std::wstring ReadRegString(HKEY key, const wchar_t* name) {
  DWORD type = 0;
  DWORD size = 0;
  if (::RegQueryValueExW(key, name, nullptr, &type, nullptr, &size) !=
          ERROR_SUCCESS ||
      type != REG_SZ || size == 0) {
    return std::wstring();
  }
  std::wstring value(size / sizeof(wchar_t), L'\0');
  if (::RegQueryValueExW(key, name, nullptr, nullptr,
                         reinterpret_cast<BYTE*>(value.data()), &size) !=
      ERROR_SUCCESS) {
    return std::wstring();
  }
  while (!value.empty() && value.back() == L'\0') value.pop_back();
  return value;
}

ProxySettings ReadSystemProxy() {
  ProxySettings settings;
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kInternetSettingsKey, 0,
                      KEY_READ, &key) != ERROR_SUCCESS) {
    return settings;
  }
  DWORD enable = 0;
  DWORD size = sizeof(enable);
  if (::RegQueryValueExW(key, L"ProxyEnable", nullptr, nullptr,
                         reinterpret_cast<BYTE*>(&enable), &size) ==
      ERROR_SUCCESS) {
    settings.enabled = enable != 0;
  }
  settings.server = ReadRegString(key, L"ProxyServer");
  settings.override = ReadRegString(key, L"ProxyOverride");
  ::RegCloseKey(key);
  return settings;
}

bool WriteSystemProxy(const ProxySettings& settings) {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kInternetSettingsKey, 0,
                      KEY_SET_VALUE, &key) != ERROR_SUCCESS) {
    return false;
  }
  DWORD enable = settings.enabled ? 1 : 0;
  LSTATUS status = ::RegSetValueExW(
      key, L"ProxyEnable", 0, REG_DWORD,
      reinterpret_cast<const BYTE*>(&enable), sizeof(enable));
  auto write_string = [&key](const wchar_t* name, const std::wstring& value) {
    return ::RegSetValueExW(
        key, name, 0, REG_SZ, reinterpret_cast<const BYTE*>(value.c_str()),
        static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t)));
  };
  if (status == ERROR_SUCCESS) {
    status = write_string(L"ProxyServer", settings.server);
  }
  if (status == ERROR_SUCCESS) {
    status = write_string(L"ProxyOverride", settings.override);
  }
  ::RegCloseKey(key);
  if (status != ERROR_SUCCESS) return false;
  // Notify WinINET apps (browsers etc.) of the change.
  ::InternetSetOptionW(nullptr, INTERNET_OPTION_SETTINGS_CHANGED, nullptr, 0);
  ::InternetSetOptionW(nullptr, INTERNET_OPTION_REFRESH, nullptr, 0);
  return true;
}

// Minimal extraction from our own guard-file JSON (written by Dart with
// jsonEncode; values are proxy strings without exotic escapes).
bool JsonBool(const std::string& json, const char* key, bool* out) {
  std::string needle = std::string("\"") + key + "\"";
  size_t pos = json.find(needle);
  if (pos == std::string::npos) return false;
  pos = json.find(':', pos + needle.size());
  if (pos == std::string::npos) return false;
  ++pos;
  while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t')) ++pos;
  if (json.compare(pos, 4, "true") == 0) {
    *out = true;
    return true;
  }
  if (json.compare(pos, 5, "false") == 0) {
    *out = false;
    return true;
  }
  return false;
}

bool JsonString(const std::string& json, const char* key, std::string* out) {
  std::string needle = std::string("\"") + key + "\"";
  size_t pos = json.find(needle);
  if (pos == std::string::npos) return false;
  pos = json.find(':', pos + needle.size());
  if (pos == std::string::npos) return false;
  pos = json.find('"', pos);
  if (pos == std::string::npos) return false;
  std::string value;
  for (size_t i = pos + 1; i < json.size(); ++i) {
    char c = json[i];
    if (c == '"') {
      *out = value;
      return true;
    }
    if (c == '\\' && i + 1 < json.size()) {
      char next = json[++i];
      switch (next) {
        case 'n': value += '\n'; break;
        case 't': value += '\t'; break;
        case 'r': value += '\r'; break;
        default: value += next; break;  // \" \\ \/ and anything else
      }
    } else {
      value += c;
    }
  }
  return false;
}

// If the guard file says we own the system proxy and the registry still
// points at us, restore the previous values and remove the file. Used
// when Dart cannot run its own restore (window destroyed, session end,
// tray quit). Next-startup recovery in Dart covers hard crashes.
void RestoreGuardedProxy() {
  if (g_proxy_guard_file.empty()) return;
  FILE* file = nullptr;
  if (::_wfopen_s(&file, g_proxy_guard_file.c_str(), L"rb") != 0 || !file) {
    return;
  }
  std::string json;
  char buffer[4096];
  size_t read = 0;
  while ((read = std::fread(buffer, 1, sizeof(buffer), file)) > 0) {
    json.append(buffer, read);
  }
  std::fclose(file);
  std::string ours;
  if (!JsonString(json, "ours", &ours)) return;
  ProxySettings current = ReadSystemProxy();
  if (!current.enabled || current.server != Utf16FromUtf8(ours)) {
    ::DeleteFileW(g_proxy_guard_file.c_str());
    return;
  }
  ProxySettings restore;
  std::string server;
  std::string override;
  JsonBool(json, "enabled", &restore.enabled);
  JsonString(json, "server", &server);
  JsonString(json, "override", &override);
  restore.server = Utf16FromUtf8(server);
  restore.override = Utf16FromUtf8(override);
  WriteSystemProxy(restore);
  ::DeleteFileW(g_proxy_guard_file.c_str());
}

// ------------------------------------------------------------------- tray
void AddTrayIcon() {
  if (g_tray_added || !g_hwnd) return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = g_hwnd;
  data.uID = kTrayIconId;
  data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  data.uCallbackMessage = kTrayCallbackMessage;
  data.hIcon = ::LoadIconW(::GetModuleHandleW(nullptr),
                           MAKEINTRESOURCEW(IDI_APP_ICON));
  wcsncpy_s(data.szTip, g_tray_tooltip.c_str(), _TRUNCATE);
  g_tray_added = ::Shell_NotifyIconW(NIM_ADD, &data) == TRUE;
}

void RemoveTrayIcon() {
  if (!g_tray_added) return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = g_hwnd;
  data.uID = kTrayIconId;
  ::Shell_NotifyIconW(NIM_DELETE, &data);
  g_tray_added = false;
}

void UpdateTrayTooltip() {
  if (!g_tray_added) return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = g_hwnd;
  data.uID = kTrayIconId;
  data.uFlags = NIF_TIP;
  wcsncpy_s(data.szTip, g_tray_tooltip.c_str(), _TRUNCATE);
  ::Shell_NotifyIconW(NIM_MODIFY, &data);
}

void ShowMainWindow() {
  if (!g_hwnd) return;
  ::ShowWindow(g_hwnd, SW_RESTORE);
  ::SetForegroundWindow(g_hwnd);
}

void InvokeTrayAction(const char* action) {
  if (!g_windows_channel) return;
  flutter::EncodableMap args;
  args[flutter::EncodableValue("action")] = flutter::EncodableValue(action);
  g_windows_channel->InvokeMethod(
      "trayAction", std::make_unique<flutter::EncodableValue>(args));
}

void ShowTrayMenu() {
  HMENU menu = ::CreatePopupMenu();
  if (!menu) return;
  ::AppendMenuW(menu, MF_STRING, kMenuShow, L"显示主窗口");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING | (g_connected ? MF_GRAYED : MF_ENABLED),
                kMenuConnect, L"连接");
  ::AppendMenuW(menu, MF_STRING | (g_connected ? MF_ENABLED : MF_GRAYED),
                kMenuDisconnect, L"断开");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuQuit, L"退出");
  POINT point{};
  ::GetCursorPos(&point);
  ::SetForegroundWindow(g_hwnd);
  ::TrackPopupMenu(menu, TPM_RIGHTBUTTON, point.x, point.y, 0, g_hwnd,
                   nullptr);
  ::DestroyMenu(menu);
}

// ------------------------------------------------------------------- DPAPI
// Same channel/method contract as Android SecureStore. Ciphertext is
// "dpapi:" + base64(CryptProtectData blob), bound to this Windows user.
bool DpapiCrypt(bool protect, const std::string& input, std::string* output) {
  static const char kEntropy[] = "com.portal02.cloud";
  DATA_BLOB entropy{};
  entropy.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(kEntropy));
  entropy.cbData = static_cast<DWORD>(sizeof(kEntropy) - 1);
  if (protect) {
    DATA_BLOB in{};
    in.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(input.data()));
    in.cbData = static_cast<DWORD>(input.size());
    DATA_BLOB out{};
    if (!::CryptProtectData(&in, L"02Cloud token", &entropy, nullptr, nullptr,
                            CRYPTPROTECT_UI_FORBIDDEN, &out)) {
      return false;
    }
    DWORD chars = 0;
    ::CryptBinaryToStringA(out.pbData, out.cbData,
                           CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF, nullptr,
                           &chars);
    std::string base64(chars, '\0');
    BOOL ok = ::CryptBinaryToStringA(
        out.pbData, out.cbData, CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF,
        base64.data(), &chars);
    ::LocalFree(out.pbData);
    if (!ok) return false;
    while (!base64.empty() && base64.back() == '\0') base64.pop_back();
    *output = "dpapi:" + base64;
    return true;
  }
  std::string base64 = input;
  const std::string prefix = "dpapi:";
  if (base64.rfind(prefix, 0) == 0) base64 = base64.substr(prefix.size());
  DWORD bytes = 0;
  ::CryptStringToBinaryA(base64.c_str(), static_cast<DWORD>(base64.size()),
                         CRYPT_STRING_BASE64, nullptr, &bytes, nullptr,
                         nullptr);
  if (bytes == 0) return false;
  std::vector<BYTE> cipher(bytes);
  if (!::CryptStringToBinaryA(base64.c_str(),
                              static_cast<DWORD>(base64.size()),
                              CRYPT_STRING_BASE64, cipher.data(), &bytes,
                              nullptr, nullptr)) {
    return false;
  }
  DATA_BLOB in{};
  in.pbData = cipher.data();
  in.cbData = bytes;
  DATA_BLOB out{};
  if (!::CryptUnprotectData(&in, nullptr, &entropy, nullptr, nullptr,
                            CRYPTPROTECT_UI_FORBIDDEN, &out)) {
    return false;
  }
  output->assign(reinterpret_cast<char*>(out.pbData), out.cbData);
  ::LocalFree(out.pbData);
  return true;
}

bool IsElevated() {
  HANDLE token = nullptr;
  if (!::OpenProcessToken(::GetCurrentProcess(), TOKEN_QUERY, &token)) {
    return false;
  }
  TOKEN_ELEVATION elevation{};
  DWORD size = sizeof(elevation);
  bool elevated = false;
  if (::GetTokenInformation(token, TokenElevation, &elevation,
                            sizeof(elevation), &size)) {
    elevated = elevation.TokenIsElevated != 0;
  }
  ::CloseHandle(token);
  return elevated;
}

}  // namespace

void Register(flutter::BinaryMessenger* messenger, HWND hwnd) {
  g_hwnd = hwnd;
  g_taskbar_created_message = ::RegisterWindowMessageW(L"TaskbarCreated");

  g_windows_channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "com.portal02.cloud/windows",
          &flutter::StandardMethodCodec::GetInstance());
  g_windows_channel->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        const std::string& method = call.method_name();
        const flutter::EncodableMap* args = AsMap(call.arguments());
        flutter::EncodableMap empty;
        const flutter::EncodableMap& map = args ? *args : empty;

        if (method == "isElevated") {
          result->Success(flutter::EncodableValue(IsElevated()));
        } else if (method == "launchElevated") {
          std::wstring exe = Utf16FromUtf8(GetString(map, "exe"));
          std::wstring cwd = Utf16FromUtf8(GetString(map, "cwd"));
          std::wstring params;
          for (const std::string& arg : GetStringList(map, "args")) {
            if (!params.empty()) params += L' ';
            params += QuoteArg(Utf16FromUtf8(arg));
          }
          SHELLEXECUTEINFOW info{};
          info.cbSize = sizeof(info);
          info.fMask = SEE_MASK_NOCLOSEPROCESS;
          info.hwnd = g_hwnd;
          info.lpVerb = L"runas";
          info.lpFile = exe.c_str();
          info.lpParameters = params.c_str();
          info.lpDirectory = cwd.empty() ? nullptr : cwd.c_str();
          info.nShow = SW_HIDE;
          if (::ShellExecuteExW(&info)) {
            DWORD pid = ::GetProcessId(info.hProcess);
            ::CloseHandle(info.hProcess);
            result->Success(
                flutter::EncodableValue(static_cast<int32_t>(pid)));
          } else if (::GetLastError() == ERROR_CANCELLED) {
            result->Error("cancelled", "User declined elevation");
          } else {
            result->Error("launch_failed",
                          "ShellExecuteEx failed: " +
                              std::to_string(::GetLastError()));
          }
        } else if (method == "isProcessAlive") {
          DWORD pid = static_cast<DWORD>(GetInt(map, "pid"));
          HANDLE process = ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION,
                                         FALSE, pid);
          if (!process) {
            // Access denied means it exists (e.g. elevated core).
            result->Success(flutter::EncodableValue(
                ::GetLastError() == ERROR_ACCESS_DENIED));
          } else {
            DWORD exit_code = 0;
            bool alive = ::GetExitCodeProcess(process, &exit_code) &&
                         exit_code == STILL_ACTIVE;
            ::CloseHandle(process);
            result->Success(flutter::EncodableValue(alive));
          }
        } else if (method == "killProcess") {
          DWORD pid = static_cast<DWORD>(GetInt(map, "pid"));
          HANDLE process =
              ::OpenProcess(PROCESS_TERMINATE, FALSE, pid);
          bool ok = process != nullptr &&
                    ::TerminateProcess(process, 1) != FALSE;
          if (process) ::CloseHandle(process);
          result->Success(flutter::EncodableValue(ok));
        } else if (method == "attachCoreJob") {
          DWORD pid = static_cast<DWORD>(GetInt(map, "pid"));
          result->Success(
              flutter::EncodableValue(AttachProcessToCoreJob(pid)));
        } else if (method == "setConfigFile") {
          g_config_file = Utf16FromUtf8(GetString(map, "path"));
          result->Success();
        } else if (method == "getSystemProxy") {
          ProxySettings settings = ReadSystemProxy();
          flutter::EncodableMap out;
          out[flutter::EncodableValue("enabled")] =
              flutter::EncodableValue(settings.enabled);
          out[flutter::EncodableValue("server")] =
              flutter::EncodableValue(Utf8FromUtf16(settings.server));
          out[flutter::EncodableValue("override")] =
              flutter::EncodableValue(Utf8FromUtf16(settings.override));
          result->Success(flutter::EncodableValue(out));
        } else if (method == "setSystemProxy") {
          ProxySettings settings;
          settings.enabled = GetBool(map, "enabled");
          settings.server = Utf16FromUtf8(GetString(map, "server"));
          settings.override = Utf16FromUtf8(GetString(map, "override"));
          result->Success(flutter::EncodableValue(WriteSystemProxy(settings)));
        } else if (method == "setProxyGuardFile") {
          g_proxy_guard_file = Utf16FromUtf8(GetString(map, "path"));
          result->Success();
        } else if (method == "setTrayState") {
          g_connected = GetBool(map, "connected");
          std::wstring tooltip = Utf16FromUtf8(GetString(map, "tooltip"));
          if (!tooltip.empty()) g_tray_tooltip = tooltip;
          AddTrayIcon();
          UpdateTrayTooltip();
          result->Success();
        } else if (method == "setCloseToTray") {
          g_close_to_tray = GetBool(map, "enabled", true);
          result->Success();
        } else if (method == "showWindow") {
          ShowMainWindow();
          result->Success();
        } else if (method == "exitApp") {
          g_quitting = true;
          RestoreGuardedProxy();
          CleanupCoreResources();
          RemoveTrayIcon();
          if (g_hwnd) ::PostMessageW(g_hwnd, WM_CLOSE, 0, 0);
          result->Success();
        } else if (method == "getAutostart") {
          HKEY key = nullptr;
          bool enabled = false;
          if (::RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_READ,
                              &key) == ERROR_SUCCESS) {
            enabled = !ReadRegString(key, kAutostartValue).empty();
            ::RegCloseKey(key);
          }
          result->Success(flutter::EncodableValue(enabled));
        } else if (method == "setAutostart") {
          HKEY key = nullptr;
          bool ok = ::RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0,
                                    KEY_SET_VALUE, &key) == ERROR_SUCCESS;
          if (ok) {
            if (GetBool(map, "enabled")) {
              std::wstring command =
                  QuoteArg(ExePath()) + L" --minimized";
              ok = ::RegSetValueExW(
                       key, kAutostartValue, 0, REG_SZ,
                       reinterpret_cast<const BYTE*>(command.c_str()),
                       static_cast<DWORD>((command.size() + 1) *
                                          sizeof(wchar_t))) == ERROR_SUCCESS;
            } else {
              LSTATUS status = ::RegDeleteValueW(key, kAutostartValue);
              ok = status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
            }
            ::RegCloseKey(key);
          }
          result->Success(flutter::EncodableValue(ok));
        } else {
          result->NotImplemented();
        }
      });

  g_secure_channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "com.portal02.cloud/secure",
          &flutter::StandardMethodCodec::GetInstance());
  g_secure_channel->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        const flutter::EncodableMap* args = AsMap(call.arguments());
        flutter::EncodableMap empty;
        const flutter::EncodableMap& map = args ? *args : empty;
        std::string value = GetString(map, "value");
        std::string output;
        if (call.method_name() == "encrypt") {
          if (DpapiCrypt(true, value, &output)) {
            result->Success(flutter::EncodableValue(output));
          } else {
            result->Error("secure", "DPAPI encrypt failed");
          }
        } else if (call.method_name() == "decrypt") {
          if (DpapiCrypt(false, value, &output)) {
            result->Success(flutter::EncodableValue(output));
          } else {
            result->Error("secure", "DPAPI decrypt failed");
          }
        } else {
          result->NotImplemented();
        }
      });

  AddTrayIcon();
}

bool HandleMessage(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam,
                   LRESULT* result) {
  if (message == kTrayCallbackMessage) {
    UINT event = static_cast<UINT>(lparam);
    if (event == WM_LBUTTONUP || event == WM_LBUTTONDBLCLK) {
      ShowMainWindow();
    } else if (event == WM_RBUTTONUP || event == WM_CONTEXTMENU) {
      ShowTrayMenu();
    }
    *result = 0;
    return true;
  }
  if (g_taskbar_created_message != 0 &&
      message == g_taskbar_created_message) {
    g_tray_added = false;
    AddTrayIcon();
    *result = 0;
    return true;
  }
  if (message == WM_COMMAND) {
    switch (LOWORD(wparam)) {
      case kMenuShow:
        ShowMainWindow();
        *result = 0;
        return true;
      case kMenuConnect:
        InvokeTrayAction("connect");
        *result = 0;
        return true;
      case kMenuDisconnect:
        InvokeTrayAction("disconnect");
        *result = 0;
        return true;
      case kMenuQuit:
        // Dart disconnects (stops core, restores proxy) then calls
        // exitApp. If Dart is wedged, the guard restore in Shutdown /
        // WM_DESTROY still protects the system proxy.
        InvokeTrayAction("quit");
        *result = 0;
        return true;
      default:
        return false;
    }
  }
  if (message == WM_CLOSE && !g_quitting) {
    if (g_close_to_tray) {
      ::ShowWindow(hwnd, SW_HIDE);
      *result = 0;
      return true;
    }
    if (!g_quit_requested) {
      // Ask Dart to disconnect cleanly (stop sing-box.exe, delete
      // config.json, restore proxy) and call exitApp(). A second click
      // falls through to DestroyWindow if Dart is unresponsive.
      g_quit_requested = true;
      InvokeTrayAction("quit");
      *result = 0;
      return true;
    }
  }
  if (message == WM_ENDSESSION && wparam) {
    RestoreGuardedProxy();
    CleanupCoreResources();
    RemoveTrayIcon();
    return false;
  }
  if (message == WM_DESTROY) {
    RestoreGuardedProxy();
    CleanupCoreResources();
    RemoveTrayIcon();
    return false;
  }
  return false;
}

void Shutdown() {
  RestoreGuardedProxy();
  CleanupCoreResources();
  RemoveTrayIcon();
}

}  // namespace platform_channel
