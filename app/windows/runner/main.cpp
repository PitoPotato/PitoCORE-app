#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <algorithm>
#include <charconv>

#include "desktop.h"
#include "flutter_window.h"
#include "utils.h"
#include "run_marker.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  run_marker::Start();
  auto command_line_arguments = GetCommandLineArguments();
  constexpr char kAfterUpdate[] = "--after-update=";
  for (const auto& argument : command_line_arguments) {
    if (argument.rfind(kAfterUpdate, 0) != 0) continue;
    DWORD old = 0;
    const char* end = argument.data() + argument.size();
    const auto parsed = std::from_chars(argument.data() + sizeof(kAfterUpdate) - 1, end, old);
    if (parsed.ec != std::errc() || parsed.ptr != end || old == 0) {
      run_marker::End("invalid update");
      return EXIT_FAILURE;
    }
    HANDLE previous = OpenProcess(SYNCHRONIZE, FALSE, old);
    if (previous) {
      const DWORD waited = WaitForSingleObject(previous, 30000);
      CloseHandle(previous);
      if (waited != WAIT_OBJECT_0) {
        run_marker::End("update timeout");
        return EXIT_FAILURE;
      }
    }
  }
#ifdef _DEBUG
  constexpr wchar_t kTitle[] = L"PitoCORE debug";
#else
  constexpr wchar_t kTitle[] = L"PitoCORE";
#endif
  if (!desktop::Claim(kTitle)) {
    run_marker::End("second start");
    return EXIT_SUCCESS;
  }

  desktop::RefreshInstalledVersion();

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  const bool quietly = std::find(command_line_arguments.begin(), command_line_arguments.end(),
                                 desktop::kStartupArgument) != command_line_arguments.end();
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, quietly);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1296, 840);
  if (!window.Create(kTitle, origin, size)) {
    run_marker::End("window creation failed");
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  BOOL next;
  while ((next = ::GetMessage(&msg, nullptr, 0, 0)) > 0) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  run_marker::End(next == -1 ? "message loop failed" : "message loop ended");
  return EXIT_SUCCESS;
}
