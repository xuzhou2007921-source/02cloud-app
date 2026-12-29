#include "core_helper.h"

#include <windows.h>

#include <cstdio>
#include <cwchar>
#include <string>
#include <vector>

namespace core_helper {
namespace {

struct Options {
  std::wstring exe;
  std::wstring config;
  std::wstring workdir;
  std::wstring pidfile;
  std::wstring stopfile;
  std::wstring exitfile;
  DWORD parent_pid = 0;
};

std::vector<std::wstring> CommandLineArgs() {
  int argc = 0;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  std::vector<std::wstring> args;
  if (argv) {
    for (int i = 1; i < argc; ++i) args.emplace_back(argv[i]);
    ::LocalFree(argv);
  }
  return args;
}

bool ParseOptions(const std::vector<std::wstring>& args, Options* options) {
  for (size_t i = 0; i < args.size(); ++i) {
    auto take = [&args, &i](std::wstring* out) {
      if (i + 1 >= args.size()) return false;
      *out = args[++i];
      return true;
    };
    if (args[i] == L"--exe") {
      if (!take(&options->exe)) return false;
    } else if (args[i] == L"--config") {
      if (!take(&options->config)) return false;
    } else if (args[i] == L"--workdir") {
      if (!take(&options->workdir)) return false;
    } else if (args[i] == L"--pidfile") {
      if (!take(&options->pidfile)) return false;
    } else if (args[i] == L"--stopfile") {
      if (!take(&options->stopfile)) return false;
    } else if (args[i] == L"--exitfile") {
      if (!take(&options->exitfile)) return false;
    } else if (args[i] == L"--parent") {
      std::wstring value;
      if (!take(&value)) return false;
      options->parent_pid = static_cast<DWORD>(std::wcstoul(
          value.c_str(), nullptr, 10));
    }
  }
  return !options->exe.empty() && !options->config.empty();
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

void LogLine(const Options& options, const char* message) {
  if (options.workdir.empty()) return;
  std::wstring path = options.workdir + L"\\logs\\core.log";
  FILE* file = nullptr;
  if (::_wfopen_s(&file, path.c_str(), L"ab") == 0 && file) {
    std::fprintf(file, "[helper] %s\n", message);
    std::fclose(file);
  }
}

void WriteTextFile(const std::wstring& path, const std::string& text) {
  if (path.empty()) return;
  FILE* file = nullptr;
  if (::_wfopen_s(&file, path.c_str(), L"wb") == 0 && file) {
    std::fwrite(text.data(), 1, text.size(), file);
    std::fclose(file);
  }
}

BOOL WINAPI IgnoreCtrlEvent(DWORD /*event*/) {
  // The helper shares its (hidden) console with sing-box so it can
  // deliver Ctrl+Break to the core's process group; never die from
  // console events ourselves.
  return TRUE;
}

void StopCore(HANDLE core_process, DWORD core_pid, const Options& options) {
  if (::WaitForSingleObject(core_process, 0) == WAIT_OBJECT_0) return;
  LogLine(options, "stopping core (Ctrl+Break)");
  ::GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, core_pid);
  if (::WaitForSingleObject(core_process, 4000) == WAIT_OBJECT_0) return;
  LogLine(options, "core did not stop gracefully; terminating");
  ::TerminateProcess(core_process, 1);
  ::WaitForSingleObject(core_process, 3000);
}

}  // namespace

bool IsHelperInvocation() {
  for (const std::wstring& arg : CommandLineArgs()) {
    if (arg == L"--core-helper") return true;
  }
  return false;
}

int Run() {
  Options options;
  if (!ParseOptions(CommandLineArgs(), &options)) return 2;

  // Hidden console: sing-box inherits it and runs in its own process
  // group, which is what makes GenerateConsoleCtrlEvent deliverable.
  if (::AllocConsole()) {
    ::SetConsoleTitleW(L"02 云核心");
    HWND console = ::GetConsoleWindow();
    if (console) ::ShowWindow(console, SW_HIDE);
  }
  ::SetConsoleCtrlHandler(IgnoreCtrlEvent, TRUE);

  std::wstring command_line = QuoteArg(options.exe) + L" run -c " +
                              QuoteArg(options.config) + L" -D " +
                              QuoteArg(options.workdir);
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  startup.dwFlags = STARTF_USESHOWWINDOW;
  startup.wShowWindow = SW_HIDE;
  PROCESS_INFORMATION process{};
  std::vector<wchar_t> mutable_command(command_line.begin(),
                                       command_line.end());
  mutable_command.push_back(L'\0');
  BOOL created = ::CreateProcessW(
      options.exe.c_str(), mutable_command.data(), nullptr, nullptr, FALSE,
      CREATE_NEW_PROCESS_GROUP, nullptr,
      options.workdir.empty() ? nullptr : options.workdir.c_str(), &startup,
      &process);
  if (!created) {
    LogLine(options, "failed to launch sing-box.exe");
    WriteTextFile(options.exitfile,
                  std::to_string(static_cast<unsigned long>(::GetLastError())));
    return 3;
  }
  ::CloseHandle(process.hThread);
  WriteTextFile(options.pidfile,
                std::to_string(static_cast<unsigned long>(process.dwProcessId)));
  LogLine(options, "core started");

  HANDLE parent = nullptr;
  if (options.parent_pid != 0) {
    parent = ::OpenProcess(SYNCHRONIZE, FALSE, options.parent_pid);
  }

  int exit_code = 0;
  for (;;) {
    DWORD wait = ::WaitForSingleObject(process.hProcess, 200);
    if (wait == WAIT_OBJECT_0) {
      DWORD code = 0;
      ::GetExitCodeProcess(process.hProcess, &code);
      exit_code = static_cast<int>(code);
      LogLine(options, "core exited");
      break;
    }
    bool stop_requested =
        !options.stopfile.empty() &&
        ::GetFileAttributesW(options.stopfile.c_str()) !=
            INVALID_FILE_ATTRIBUTES;
    bool parent_gone =
        parent && ::WaitForSingleObject(parent, 0) == WAIT_OBJECT_0;
    if (stop_requested || parent_gone) {
      LogLine(options,
              stop_requested ? "stop requested" : "parent app exited");
      StopCore(process.hProcess, process.dwProcessId, options);
      DWORD code = 0;
      ::GetExitCodeProcess(process.hProcess, &code);
      exit_code = static_cast<int>(code);
      break;
    }
  }

  WriteTextFile(options.exitfile, std::to_string(exit_code));
  if (!options.pidfile.empty()) ::DeleteFileW(options.pidfile.c_str());
  if (!options.stopfile.empty()) ::DeleteFileW(options.stopfile.c_str());
  if (parent) ::CloseHandle(parent);
  ::CloseHandle(process.hProcess);
  return exit_code;
}

}  // namespace core_helper
