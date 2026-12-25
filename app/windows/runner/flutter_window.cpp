#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <optional>
#include <string>
#include <variant>

#include "flutter/generated_plugin_registrant.h"

namespace {

// A file picker can return a mapped drive or a local path through a junction.
// Reject both before Dart opens the file or reads its length.
bool IsLocalQrFile(const std::string& path) {
  if (path.size() < 4 || path.size() > 32767 || path[1] != ':' ||
      path[2] != '\\' || path.find_first_of("/:", 2) != std::string::npos ||
      path.find('\0') != std::string::npos ||
      !((path[0] >= 'A' && path[0] <= 'Z') ||
        (path[0] >= 'a' && path[0] <= 'z'))) {
    return false;
  }
  std::wstring wide(path.size(), L'\0');
  const int count = MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, path.data(), static_cast<int>(path.size()),
      wide.data(), static_cast<int>(wide.size()));
  if (count < 4) return false;
  wide.resize(count);
  const UINT drive = GetDriveTypeW(wide.substr(0, 3).c_str());
  if (drive != DRIVE_FIXED && drive != DRIVE_REMOVABLE &&
      drive != DRIVE_CDROM && drive != DRIVE_RAMDISK) {
    return false;
  }
  constexpr DWORD excluded =
      FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_OFFLINE |
      FILE_ATTRIBUTE_RECALL_ON_OPEN | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS;
  size_t start = 3;
  for (;;) {
    const auto end = wide.find(L'\\', start);
    const auto part = wide.substr(start, end - start);
    if (part.empty() || part.back() == L'.' || part.back() == L' ') return false;
    const DWORD attributes = GetFileAttributesW(wide.substr(0, end).c_str());
    if (attributes == INVALID_FILE_ATTRIBUTES || (attributes & excluded) != 0) {
      return false;
    }
    if (end == std::wstring::npos) {
      return (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0;
    }
    start = end + 1;
  }
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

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
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "velum/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const std::string& method = call.method_name();
        HWND window = GetHandle();
        if (window == nullptr) {
          result->Error("window", "window is not available");
          return;
        }
        if (method == "isLocalQrFile") {
          const auto* path = std::get_if<std::string>(call.arguments());
          result->Success(flutter::EncodableValue(
              path != nullptr && IsLocalQrFile(*path)));
          return;
        }
        if (method == "minimize") {
          ShowWindow(window, SW_MINIMIZE);
        } else if (method == "maximize") {
          ShowWindow(window, IsZoomed(window) ? SW_RESTORE : SW_MAXIMIZE);
        } else if (method == "close") {
          PostMessage(window, WM_CLOSE, 0, 0);
        } else if (method == "closeConfirmed") {
          result->Success();
          if (!close_authorized_) {
            close_authorized_ = true;
            PostMessage(window, WM_CLOSE, 0, 0);
          }
          return;
        } else if (method == "hide") {
          ShowWindow(window, SW_HIDE);
        } else if (method == "show") {
          ShowWindow(window, SW_RESTORE);
          SetForegroundWindow(window);
        } else if (method == "isVisible") {
          bool visible = IsWindowVisible(window) != FALSE;
          result->Success(flutter::EncodableValue(visible));
          return;
        } else if (method == "drag") {
          ReleaseCapture();
          SendMessage(window, WM_NCLBUTTONDOWN, HTCAPTION, 0);
        } else {
          result->NotImplemented();
          return;
        }
        result->Success();
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (window_channel_) {
    window_channel_->SetMethodCallHandler(nullptr);
    window_channel_ = nullptr;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Intercept before plugins/default window handling can destroy the HWND.
  if (message == WM_CLOSE) {
    if (!close_authorized_) {
      if (window_channel_) window_channel_->InvokeMethod("closeRequested", nullptr);
      return 0;
    }
    return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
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
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
