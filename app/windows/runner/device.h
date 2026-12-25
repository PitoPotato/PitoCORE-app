#ifndef RUNNER_DEVICE_H_
#define RUNNER_DEVICE_H_

#include <flutter/binary_messenger.h>
#include <windows.h>

// Serves the "pitocore/device" channel: keys kept by Windows, the file dialog and the desktop.
void RegisterDevice(flutter::BinaryMessenger* messenger, HWND window, bool visible);
void TellWindowVisibility(bool visible);

// Calls |method| of the app without arguments.
void TellApp(const char* method);

#endif  // RUNNER_DEVICE_H_
