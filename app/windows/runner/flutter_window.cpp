#include "flutter_window.h"
#include "run_marker.h"

#include <optional>

#include "desktop.h"
#include "device.h"
#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project, bool quietly)
    : project_(project), quietly_(quietly) {}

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
    run_marker::Reason("engine failed");
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  RegisterDevice(flutter_controller_->engine()->messenger(), GetHandle(), !quietly_);
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    desktop::FirstShow(this->GetHandle(), quietly_);
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (flutter_controller_) {
    if (message == WM_SHOWWINDOW) {
      TellWindowVisibility(wparam && !IsIconic(hwnd));
    } else if (message == WM_SIZE) {
      if (wparam == SIZE_MINIMIZED) {
        TellWindowVisibility(false);
      } else if (IsWindowVisible(hwnd)) {
        TellWindowVisibility(true);
      }
    }
  }
  // Before Flutter, which would start to exit on WM_CLOSE.
  if (desktop::Handle(hwnd, message, wparam, lparam, TellApp)) {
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
    case WM_GETMINMAXINFO: {
      const double scale = GetDpiForWindow(hwnd) / 96.0;
      auto* info = reinterpret_cast<MINMAXINFO*>(lparam);
      info->ptMinTrackSize = {static_cast<LONG>(400 * scale), static_cast<LONG>(640 * scale)};
      return 0;
    }
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
