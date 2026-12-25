#include "desktop.h"
#include "run_marker.h"

#include <shellapi.h>

#include <utility>

#include "resource.h"

namespace desktop {
namespace {

constexpr UINT kIconMessage = WM_APP + 1, kQuitMessage = WM_APP + 2;
constexpr UINT_PTR kOpen = 1, kExit = 2;
constexpr wchar_t kRun[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
// Where Task Manager notes that the person switched a startup app off.
constexpr wchar_t kApproved[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run";
// Written by the installer.
constexpr wchar_t kInstalled[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\PitoCORE";
constexpr wchar_t kSettings[] = L"Software\\PitoCORE";
constexpr wchar_t kName[] = L"PitoCORE";

bool g_tray = false, g_icon = false, g_waiting = false;
std::wstring g_open = L"Open PitoCORE", g_exit = L"Exit";

UINT ShowMessage() {
  static const UINT message = RegisterWindowMessage(L"PitoCORE.Show");
  return message;
}

// Sent by the installer, which needs the files of the app.
UINT QuitMessage() {
  static const UINT message = RegisterWindowMessage(L"PitoCORE.Quit");
  return message;
}

UINT TaskbarMessage() {
  static const UINT message = RegisterWindowMessage(L"TaskbarCreated");
  return message;
}

NOTIFYICONDATA IconData(HWND window) {
  NOTIFYICONDATA data{};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = 1;
  return data;
}

void AddIcon(HWND window) {
  if (g_icon) return;
  NOTIFYICONDATA data = IconData(window);
  data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  data.uCallbackMessage = kIconMessage;
  data.hIcon = static_cast<HICON>(LoadImage(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON), IMAGE_ICON,
                                            GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_SHARED));
  wcscpy_s(data.szTip, kName);
  g_icon = Shell_NotifyIcon(NIM_ADD, &data);
}

void RemoveIcon(HWND window) {
  if (!g_icon) return;
  NOTIFYICONDATA data = IconData(window);
  Shell_NotifyIcon(NIM_DELETE, &data);
  g_icon = false;
}

void OpenMenu(HWND window, const std::function<void(const char*)>& tell) {
  HMENU menu = CreatePopupMenu();
  AppendMenu(menu, MF_STRING, kOpen, g_open.c_str());
  AppendMenu(menu, MF_STRING, kExit, g_exit.c_str());
  SetMenuDefaultItem(menu, kOpen, FALSE);
  POINT at;
  GetCursorPos(&at);
  // Without the focus the menu would stay open after a click elsewhere.
  SetForegroundWindow(window);
  const int picked = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, at.x, at.y, 0, window, nullptr);
  DestroyMenu(menu);
  if (picked == kOpen) BringToFront(window);
  if (picked == kExit) {
    run_marker::Reason("tray quit");
    tell("quit");
  }
}

void SavePlacement(HWND window) {
  WINDOWPLACEMENT place{sizeof(place)};
  if (GetWindowPlacement(window, &place)) {
    RegSetKeyValue(HKEY_CURRENT_USER, kSettings, L"Window", REG_BINARY, &place, sizeof(place));
  }
}

}  // namespace

bool Claim(const wchar_t* title) {
  // Held until the process ends.
  CreateMutex(nullptr, FALSE, title);
  if (GetLastError() != ERROR_ALREADY_EXISTS) return true;
  if (HWND other = FindWindow(nullptr, title)) {
    DWORD process = 0;
    GetWindowThreadProcessId(other, &process);
    AllowSetForegroundWindow(process);
    PostMessage(other, ShowMessage(), 0, 0);
  }
  return false;
}

void RefreshInstalledVersion() {
  wchar_t path[MAX_PATH], known[MAX_PATH];
  const DWORD length = GetModuleFileName(nullptr, path, MAX_PATH);
  DWORD size = sizeof(known);
  if (length == 0 || length == MAX_PATH ||
      RegGetValue(HKEY_CURRENT_USER, kInstalled, L"DisplayIcon", RRF_RT_REG_SZ, nullptr, known, &size) != ERROR_SUCCESS ||
      _wcsicmp(path, known) != 0) {
    return;
  }
  const std::string version = std::to_string(FLUTTER_VERSION_MAJOR) + "." + std::to_string(FLUTTER_VERSION_MINOR) +
                              "." + std::to_string(FLUTTER_VERSION_PATCH);
  const std::wstring text(version.begin(), version.end());
  RegSetKeyValue(HKEY_CURRENT_USER, kInstalled, L"DisplayVersion", REG_SZ, text.c_str(),
                 static_cast<DWORD>((text.size() + 1) * sizeof(wchar_t)));
}

bool StartsWithSystem() {
  if (RegGetValue(HKEY_CURRENT_USER, kRun, kName, RRF_RT_REG_SZ, nullptr, nullptr, nullptr) != ERROR_SUCCESS) {
    return false;
  }
  BYTE state[12]{};
  DWORD size = sizeof(state);
  return RegGetValue(HKEY_CURRENT_USER, kApproved, kName, RRF_RT_REG_BINARY, nullptr, state, &size) != ERROR_SUCCESS ||
         (state[0] & 1) == 0;
}

bool SetStartWithSystem(bool on) {
  // Either way Task Manager's note about the old entry no longer applies.
  RegDeleteKeyValue(HKEY_CURRENT_USER, kApproved, kName);
  if (!on) {
    const LSTATUS status = RegDeleteKeyValue(HKEY_CURRENT_USER, kRun, kName);
    return status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
  }
  wchar_t path[MAX_PATH];
  const DWORD length = GetModuleFileName(nullptr, path, MAX_PATH);
  if (length == 0 || length == MAX_PATH) return false;
  const std::string argument = kStartupArgument;
  const std::wstring command = L"\"" + std::wstring(path) + L"\" " + std::wstring(argument.begin(), argument.end());
  return RegSetKeyValue(HKEY_CURRENT_USER, kRun, kName, REG_SZ, command.c_str(),
                        static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t))) == ERROR_SUCCESS;
}

void SetMenuLabels(std::wstring open, std::wstring exit) {
  g_open = std::move(open);
  g_exit = std::move(exit);
}

void SetTray(HWND window, bool on) {
  g_tray = on;
  on ? AddIcon(window) : RemoveIcon(window);
  // Without an icon a hidden window could not be reached.
  if (g_waiting && !g_icon) ShowWindow(window, SW_SHOWMINNOACTIVE);
  g_waiting = false;
}

void Notify(HWND window, const std::wstring& title, const std::wstring& text) {
  if (GetForegroundWindow() == window) return;
  AddIcon(window);
  NOTIFYICONDATA data = IconData(window);
  data.uFlags = NIF_INFO;
  data.dwInfoFlags = NIIF_NONE | NIIF_RESPECT_QUIET_TIME;
  wcsncpy_s(data.szInfoTitle, title.c_str(), _TRUNCATE);
  // An empty text would remove the notification.
  wcsncpy_s(data.szInfo, text.empty() ? kName : text.c_str(), _TRUNCATE);
  Shell_NotifyIcon(NIM_MODIFY, &data);
}

void CancelNotification(HWND window) {
  if (!g_icon) return;
  NOTIFYICONDATA data = IconData(window);
  data.uFlags = NIF_INFO;
  Shell_NotifyIcon(NIM_MODIFY, &data);
}

void FirstShow(HWND window, bool quietly) {
  WINDOWPLACEMENT place{};
  DWORD size = sizeof(place);
  const bool known = RegGetValue(HKEY_CURRENT_USER, kSettings, L"Window", RRF_RT_REG_BINARY, nullptr, &place, &size) ==
                         ERROR_SUCCESS &&
                     size == sizeof(place) && place.length == sizeof(place);
  if (known) {
    const bool large = place.showCmd == SW_SHOWMAXIMIZED || (place.flags & WPF_RESTORETOMAXIMIZED);
    place.showCmd = quietly ? SW_HIDE : large ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL;
    // Windows moves a position on a missing screen back into view.
    SetWindowPlacement(window, &place);
  } else if (!quietly) {
    ShowWindow(window, SW_SHOWNORMAL);
  }
  g_waiting = quietly && !g_icon;
}

void BringToFront(HWND window) {
  ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(window);
}

void Quit(HWND window) { PostMessage(window, kQuitMessage, 0, 0); }

bool Handle(HWND window, UINT message, WPARAM wparam, LPARAM lparam, const std::function<void(const char*)>& tell) {
  if (message == ShowMessage()) {
    BringToFront(window);
    return true;
  }
  if (message == QuitMessage()) {
    run_marker::Reason("external quit");
    // Asks first when a file is not saved.
    tell("quit");
    return true;
  }
  if (message == TaskbarMessage()) {
    // Explorer restarted and lost the icon.
    const bool had = g_icon;
    g_icon = false;
    if (had) AddIcon(window);
    return false;
  }
  switch (message) {
    case kIconMessage:
      switch (LOWORD(lparam)) {
        case WM_LBUTTONUP:
          BringToFront(window);
          break;
        case WM_RBUTTONUP:
          OpenMenu(window, tell);
          break;
        case NIN_BALLOONUSERCLICK:
          BringToFront(window);
          tell("alerts");
          [[fallthrough]];
        case NIN_BALLOONTIMEOUT:
          if (!g_tray) RemoveIcon(window);
          break;
      }
      return true;
    case kQuitMessage:
      DestroyWindow(window);
      return true;
    case WM_CLOSE:
      if (!g_tray || !g_icon) {
        run_marker::Reason("window closed");
        return false;
      }
      SavePlacement(window);
      ShowWindow(window, SW_HIDE);
      return true;
    case WM_ENDSESSION:
      if (wparam) {
        run_marker::Reason(lparam & ENDSESSION_LOGOFF ? "session end" : "shutdown");
        run_marker::End("session end");
        SavePlacement(window);
      }
      return false;
    case WM_DESTROY:
      if (IsWindowVisible(window)) SavePlacement(window);
      RemoveIcon(window);
      return false;
  }
  return false;
}

}  // namespace desktop
