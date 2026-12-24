#ifndef RUNNER_DESKTOP_H_
#define RUNNER_DESKTOP_H_

#include <windows.h>

#include <functional>
#include <string>

// What Windows offers around the window: starting with the session, the icon next to the clock, notifications,
// a single running copy and the last window position.
namespace desktop {

// Passed by the entry that starts the app with Windows.
inline constexpr char kStartupArgument[] = "--startup";

// False when another copy already runs. That copy is then brought to the front.
bool Claim(const wchar_t* title);

// Keeps the version in the list of installed apps right after the app updated itself.
void RefreshInstalledVersion();

bool StartsWithSystem();
bool SetStartWithSystem(bool on);

// With |on|, closing the window hides it and the icon stays.
void SetTray(HWND window, bool on);
void SetMenuLabels(std::wstring open, std::wstring exit);
void Notify(HWND window, const std::wstring& title, const std::wstring& text);
void CancelNotification(HWND window);

// Shows the window for the first time. With |quietly| it waits until SetTray says whether there is an icon.
void FirstShow(HWND window, bool quietly);
void BringToFront(HWND window);
void Quit(HWND window);

// |tell| sends "alerts" or "quit" to the app.
bool Handle(HWND window, UINT message, WPARAM wparam, LPARAM lparam, const std::function<void(const char*)>& tell);

}  // namespace desktop

#endif  // RUNNER_DESKTOP_H_
