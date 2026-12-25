#include "run_marker.h"

#include <windows.h>
#include <commdlg.h>
#include <strsafe.h>

#include <exception>

namespace run_marker {
namespace {
HANDLE file = INVALID_HANDLE_VALUE;
UINT_PTR timer = 0;
DWORD position = 0;
const char* reason = nullptr;
LPTOP_LEVEL_EXCEPTION_FILTER previous = nullptr;
std::terminate_handler old_terminate = nullptr;

void Append(const char* text) {
  DWORD written;
  WriteFile(file, text, static_cast<DWORD>(lstrlenA(text)), &written, nullptr);
}

void Time() {
  SYSTEMTIME now;
  GetSystemTime(&now);
  char text[32];
  StringCchPrintfA(text, 32, "%04d-%02d-%02dT%02d:%02d:%02dZ", now.wYear, now.wMonth,
                   now.wDay, now.wHour, now.wMinute, now.wSecond);
  Append(text);
}

void CALLBACK Heartbeat(HWND, UINT, UINT_PTR, DWORD) {
  if (file == INVALID_HANDLE_VALUE) return;
  SetFilePointer(file, position, nullptr, FILE_BEGIN);
  Time();
  Append("\n");
  FlushFileBuffers(file);
}

LONG WINAPI Crash(EXCEPTION_POINTERS* info) {
  if (file != INVALID_HANDLE_VALUE && info && info->ExceptionRecord) {
    auto exception = info->ExceptionRecord;
    HMODULE module = nullptr;
    char path[MAX_PATH] = {};
    const char* name = "unknown";
    ULONG_PTR offset = 0;
    if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                           GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                           static_cast<LPCSTR>(exception->ExceptionAddress), &module)) {
      DWORD len = GetModuleFileNameA(module, path, MAX_PATH);
      if (len && len < MAX_PATH) {
        name = path;
        for (DWORD i = 0; i < len; ++i) {
          if (path[i] == '\\' || path[i] == '/') name = path + i + 1;
        }
      }
      offset = reinterpret_cast<ULONG_PTR>(exception->ExceptionAddress) - reinterpret_cast<ULONG_PTR>(module);
    }
    char text[512];
    StringCchPrintfA(text, 512, "exception=0x%08lX module=%s offset=0x%llX\n",
                     exception->ExceptionCode, name, static_cast<unsigned long long>(offset));
    SetFilePointer(file, 0, nullptr, FILE_END);
    Append(text);
    FlushFileBuffers(file);
  }
  return previous ? previous(info) : EXCEPTION_CONTINUE_SEARCH;
}

void Terminate() {
  if (file != INVALID_HANDLE_VALUE) {
    Append("std::terminate\n");
    FlushFileBuffers(file);
  }
  old_terminate();
}
}  // namespace

void Start() {
  wchar_t folder[MAX_PATH], path[MAX_PATH];
  DWORD len = GetEnvironmentVariableW(L"APPDATA", folder, MAX_PATH);
  if (!len || len >= MAX_PATH || FAILED(StringCchCatW(folder, MAX_PATH, L"\\PitoCORE"))) return;
  CreateDirectoryW(folder, nullptr);
  if (FAILED(StringCchCatW(folder, MAX_PATH, L"\\runs"))) return;
  CreateDirectoryW(folder, nullptr);
  if (FAILED(StringCchPrintfW(path, MAX_PATH, L"%s\\run-%lu-%llu.pito", folder, GetCurrentProcessId(),
                              GetTickCount64()))) return;
  file = CreateFileW(path, GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  Append("PitoRun " FLUTTER_VERSION " start=");
  Time();
  Append(" last=");
  position = SetFilePointer(file, 0, nullptr, FILE_CURRENT);
  Heartbeat(nullptr, 0, 0, 0);
  timer = SetTimer(nullptr, 0, 60000, Heartbeat);
  previous = SetUnhandledExceptionFilter(Crash);
  old_terminate = std::set_terminate(Terminate);
}

void Reason(const char* value) { reason = value; }

void End(const char* fallback) {
  if (file == INVALID_HANDLE_VALUE) return;
  if (timer) KillTimer(nullptr, timer);
  Append("end=");
  Time();
  Append(" reason=");
  Append(reason ? reason : fallback);
  Append("\n");
  FlushFileBuffers(file);
  CloseHandle(file);
  file = INVALID_HANDLE_VALUE;
}

void SaveReport(void* window, const char* text, unsigned long size, bool* saved) {
  wchar_t path[MAX_PATH] = L"PitoCORE-report.txt";
  OPENFILENAMEW dialog{};
  dialog.lStructSize = sizeof(dialog);
  dialog.hwndOwner = static_cast<HWND>(window);
  dialog.lpstrFilter = L"Text\0*.txt\0";
  dialog.lpstrFile = path;
  dialog.nMaxFile = MAX_PATH;
  dialog.lpstrDefExt = L"txt";
  dialog.Flags = OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST | OFN_OVERWRITEPROMPT;
  if (!GetSaveFileNameW(&dialog)) return;
  HANDLE output = CreateFileW(path, GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (output == INVALID_HANDLE_VALUE) return;
  DWORD written;
  *saved = WriteFile(output, text, size, &written, nullptr) && written == size;
  CloseHandle(output);
}
}  // namespace run_marker
