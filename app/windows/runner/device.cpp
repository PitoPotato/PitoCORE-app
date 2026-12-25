#include "device.h"

#include <bcrypt.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <ncrypt.h>
#include <shobjidl.h>
#include <winrt/base.h>
#include <winrt/Windows.ApplicationModel.DataTransfer.h>
#include <winrt/Windows.Foundation.h>

#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "desktop.h"
#include "run_marker.h"
#include "utils.h"

namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;
using Result = std::shared_ptr<flutter::MethodResult<EncodableValue>>;
using Bytes = std::vector<uint8_t>;

std::unique_ptr<flutter::MethodChannel<EncodableValue>> g_channel;

struct Handle {
  NCRYPT_HANDLE value = 0;
  ~Handle() {
    if (value) NCryptFreeObject(value);
  }
};

std::wstring Wide(const std::string& text) {
  int size = MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
  std::wstring wide(size, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), wide.data(), size);
  return wide;
}

// The TPM holds the key when there is one; otherwise Windows keeps it encrypted for this account.
constexpr const wchar_t* kProviders[] = {MS_PLATFORM_CRYPTO_PROVIDER, MS_KEY_STORAGE_PROVIDER};

std::wstring KeyName(const std::string& name) { return L"PitoCORE." + Wide(name); }

bool OpenKey(const std::string& name, Handle* key) {
  for (const wchar_t* id : kProviders) {
    Handle provider;
    if (NCryptOpenStorageProvider(&provider.value, id, 0) == ERROR_SUCCESS &&
        NCryptOpenKey(provider.value, &key->value, KeyName(name).c_str(), 0, NCRYPT_SILENT_FLAG) == ERROR_SUCCESS) {
      return true;
    }
  }
  return false;
}

bool ExportPoint(NCRYPT_HANDLE key, Bytes* point) {
  uint8_t blob[sizeof(BCRYPT_ECCKEY_BLOB) + 64];
  DWORD size = 0;
  if (NCryptExportKey(key, 0, BCRYPT_ECCPUBLIC_BLOB, nullptr, blob, sizeof(blob), &size, 0) !=
          ERROR_SUCCESS || size != sizeof(blob)) {
    return false;
  }
  point->assign(blob + sizeof(BCRYPT_ECCKEY_BLOB), blob + sizeof(blob));
  return true;
}

bool CreateKey(const std::string& name, Bytes* point) {
  for (const wchar_t* id : kProviders) {
    Handle provider, key;
    if (NCryptOpenStorageProvider(&provider.value, id, 0) != ERROR_SUCCESS ||
        NCryptCreatePersistedKey(provider.value, &key.value, NCRYPT_ECDSA_P256_ALGORITHM, KeyName(name).c_str(), 0,
                                 0) != ERROR_SUCCESS ||
        NCryptFinalizeKey(key.value, NCRYPT_SILENT_FLAG) != ERROR_SUCCESS) {
      continue;
    }
    return ExportPoint(key.value, point);
  }
  return false;
}

bool Sign(const std::string& name, Bytes data, Bytes* signature) {
  Handle key;
  uint8_t hash[32];
  if (!OpenKey(name, &key) || BCryptHash(BCRYPT_SHA256_ALG_HANDLE, nullptr, 0, data.data(),
                                         static_cast<ULONG>(data.size()), hash, sizeof(hash)) != 0) {
    return false;
  }
  signature->resize(64);
  DWORD size = 0;
  return NCryptSignHash(key.value, nullptr, hash, sizeof(hash), signature->data(), 64, &size, NCRYPT_SILENT_FLAG) ==
             ERROR_SUCCESS &&
         size == 64;
}

bool VerifyRelease(const Bytes& point, Bytes data, Bytes signature) {
  constexpr size_t kStatementPrefix = sizeof("pitocore/v1/statement\n") - 1;
  if (point.size() != 64 || signature.size() != 64 || data.empty() || data.size() > 16384 + kStatementPrefix) {
    return false;
  }
  uint8_t hash[32];
  if (BCryptHash(BCRYPT_SHA256_ALG_HANDLE, nullptr, 0, data.data(), static_cast<ULONG>(data.size()),
                 hash, sizeof(hash)) != 0) return false;
  BCRYPT_ECCKEY_BLOB header = {BCRYPT_ECDSA_PUBLIC_P256_MAGIC, 32};
  uint8_t blob[sizeof(header) + 64];
  std::memcpy(blob, &header, sizeof(header));
  std::memcpy(blob + sizeof(header), point.data(), point.size());
  BCRYPT_ALG_HANDLE algorithm = nullptr;
  BCRYPT_KEY_HANDLE key = nullptr;
  if (BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_ECDSA_P256_ALGORITHM, nullptr, 0) != 0) return false;
  const bool verified = BCryptImportKeyPair(algorithm, nullptr, BCRYPT_ECCPUBLIC_BLOB, &key, blob, sizeof(blob), 0) == 0 &&
      BCryptVerifySignature(key, nullptr, hash, sizeof(hash), signature.data(), 64, 0) == 0;
  if (key) BCryptDestroyKey(key);
  BCryptCloseAlgorithmProvider(algorithm, 0);
  return verified;
}

void DeleteKey(const std::string& name) {
  Handle key;
  if (OpenKey(name, &key) && NCryptDeleteKey(key.value, NCRYPT_SILENT_FLAG) == ERROR_SUCCESS) {
    key.value = 0;  // A successful delete also frees the handle.
  }
}

void ReplySignature(const Result& result, const std::string& name, const Bytes& data) {
  Bytes signature;
  if (Sign(name, data, &signature)) {
    result->Success(EncodableValue(signature));
  } else {
    result->Error("key_failed", "Windows could not use the key");
  }
}

EncodableList PickFiles(HWND window) {
  EncodableList files;
  winrt::com_ptr<IFileOpenDialog> dialog;
  if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(dialog.put()))) ||
      FAILED(dialog->SetOptions(FOS_ALLOWMULTISELECT | FOS_FILEMUSTEXIST | FOS_FORCEFILESYSTEM)) ||
      FAILED(dialog->Show(window))) {
    return files;
  }
  winrt::com_ptr<IShellItemArray> items;
  DWORD count = 0;
  if (FAILED(dialog->GetResults(items.put())) || FAILED(items->GetCount(&count))) return files;
  for (DWORD i = 0; i < count; i++) {
    winrt::com_ptr<IShellItem> item;
    PWSTR path = nullptr;
    if (SUCCEEDED(items->GetItemAt(i, item.put())) && SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &path))) {
      files.push_back(EncodableValue(Utf8FromUtf16(path)));
      CoTaskMemFree(path);
    }
  }
  return files;
}

template <typename T>
T Argument(const EncodableMap& arguments, const char* key) {
  auto found = arguments.find(EncodableValue(key));
  if (found != arguments.end()) {
    if (const T* value = std::get_if<T>(&found->second)) return *value;
  }
  return T{};
}

void ShareText(HWND window, const EncodableMap& arguments) {
  using namespace winrt::Windows::ApplicationModel::DataTransfer;
  const auto interop = winrt::get_activation_factory<DataTransferManager, IDataTransferManagerInterop>();
  DataTransferManager manager{nullptr};
  winrt::check_hresult(interop->GetForWindow(window, winrt::guid_of<DataTransferManager>(),
                                             winrt::put_abi(manager)));
  static winrt::event_token previous{};
  if (previous.value) manager.DataRequested(previous);
  previous = manager.DataRequested(
      [text = Wide(Argument<std::string>(arguments, "text")),
       title = Wide(Argument<std::string>(arguments, "title"))](
          const DataTransferManager& sender, const DataRequestedEventArgs& args) {
        const auto data = args.Request().Data();
        data.Properties().Title(title);
        data.SetText(text);
        sender.DataRequested(previous);
        previous = {};
      });
  const auto status = interop->ShowShareUIForWindow(window);
  if (FAILED(status)) {
    manager.DataRequested(previous);
    previous = {};
    winrt::throw_hresult(status);
  }
}

}  // namespace

void TellApp(const char* method) {
  if (g_channel) g_channel->InvokeMethod(method, nullptr);
}

static bool window_visible = true;

void TellWindowVisibility(bool visible) {
  if (!g_channel || window_visible == visible) return;
  window_visible = visible;
  g_channel->InvokeMethod("runtime", std::make_unique<EncodableValue>(EncodableMap{
      {EncodableValue("type"), EncodableValue("windowVisibility")},
      {EncodableValue("visible"), EncodableValue(visible)},
  }));
}

void RegisterDevice(flutter::BinaryMessenger* messenger, HWND window, bool visible) {
  window_visible = visible;
  g_channel = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "pitocore/device", &flutter::StandardMethodCodec::GetInstance());
  g_channel->SetMethodCallHandler([window](const auto& call, auto reply) {
    Result result(std::move(reply));
    const auto* map = std::get_if<EncodableMap>(call.arguments());
    const EncodableMap arguments = map ? *map : EncodableMap();
    const std::string name = Argument<std::string>(arguments, "name");
    if (call.method_name() == "windowVisible") {
      result->Success(EncodableValue(window_visible));
    } else if (call.method_name() == "shareText") {
      try {
        ShareText(window, arguments);
        result->Success();
      } catch (const winrt::hresult_error&) {
        result->Error("share_failed", "Could not open the share window");
      }
    } else if (call.method_name() == "createKey") {
      Bytes point;
      if (CreateKey(name, &point)) {
        result->Success(EncodableValue(point));
      } else {
        result->Error("key_failed", "Windows could not create the key");
      }
    } else if (call.method_name() == "sign") {
      ReplySignature(result, name, Argument<Bytes>(arguments, "data"));
    } else if (call.method_name() == "publicKey") {
      Handle key;
      Bytes point;
      if (OpenKey(Argument<std::string>(arguments, "name"), &key) && ExportPoint(key.value, &point)) {
        result->Success(EncodableValue(point));
      } else {
        result->Success();
      }
    } else if (call.method_name() == "verifyRelease") {
      result->Success(EncodableValue(VerifyRelease(Argument<Bytes>(arguments, "key"),
          Argument<Bytes>(arguments, "data"), Argument<Bytes>(arguments, "signature"))));
    } else if (call.method_name() == "deleteKey") {
      DeleteKey(name);
      result->Success();
    } else if (call.method_name() == "pick") {
      result->Success(EncodableValue(PickFiles(window)));
    } else if (call.method_name() == "startup") {
      result->Success(EncodableValue(desktop::StartsWithSystem()));
    } else if (call.method_name() == "setStartup") {
      if (desktop::SetStartWithSystem(Argument<bool>(arguments, "on"))) {
        result->Success();
      } else {
        result->Error("startup_failed", "Windows could not change the startup entry");
      }
    } else if (call.method_name() == "setLanguage") {
      const auto open = Argument<std::string>(arguments, "Open PitoCORE");
      const auto exit = Argument<std::string>(arguments, "Exit");
      desktop::SetMenuLabels(open.empty() ? L"Open PitoCORE" : Wide(open), exit.empty() ? L"Exit" : Wide(exit));
      result->Success();
    } else if (call.method_name() == "tray") {
      desktop::SetTray(window, Argument<bool>(arguments, "on"));
      result->Success();
    } else if (call.method_name() == "notify") {
      desktop::Notify(window, Wide(Argument<std::string>(arguments, "title")),
                      Wide(Argument<std::string>(arguments, "text")));
      result->Success();
    } else if (call.method_name() == "cancelNotification") {
      desktop::CancelNotification(window);
      result->Success();
    } else if (call.method_name() == "show") {
      desktop::BringToFront(window);
      result->Success();
    } else if (call.method_name() == "model") {
      wchar_t value[256] = {};
      DWORD size = sizeof(value);
      RegGetValueW(HKEY_LOCAL_MACHINE, L"HARDWARE\\DESCRIPTION\\System\\BIOS", L"SystemProductName",
                   RRF_RT_REG_SZ | RRF_ZEROONFAILURE, nullptr, value, &size);
      result->Success(EncodableValue(Utf8FromUtf16(value)));
    } else if (call.method_name() == "saveReport") {
      const auto text = Argument<std::string>(arguments, "text");
      bool saved = false;
      run_marker::SaveReport(window, text.c_str(), static_cast<DWORD>(text.size()), &saved);
      result->Success(EncodableValue(saved));
    } else if (call.method_name() == "cancelQuit") {
      run_marker::Reason(nullptr);
      result->Success();
    } else if (call.method_name() == "quit") {
      if (Argument<bool>(arguments, "update")) run_marker::Reason("update");
      desktop::Quit(window);
      result->Success();
    } else {
      result->NotImplemented();
    }
  });
}
