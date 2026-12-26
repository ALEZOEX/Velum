#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <atomic>
#include <optional>
#include <string>
#include <variant>

#include "flutter/generated_plugin_registrant.h"
#include "qr_file.h"

struct QrRead {
  std::string path;
  std::vector<uint8_t> bytes;
  std::atomic<bool> done{false};
};

namespace {

constexpr UINT_PTR kQrTimer = 0x564c;

// Only the platform thread owns the reply. A slow read may outlive the
// window, so the worker owns only the path and the output buffer.
void CALLBACK ReadQr(PTP_CALLBACK_INSTANCE, void* context) {
  std::unique_ptr<std::shared_ptr<QrRead>> owner(
      static_cast<std::shared_ptr<QrRead>*>(context));
  auto& read = **owner;
  read.bytes = ReadLocalQrFile(read.path);
  read.done = true;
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
        if (method == "readLocalQrFile") {
          const auto* path = std::get_if<std::string>(call.arguments());
          if (!path || qr_read_ || !SetTimer(window, kQrTimer, 30, nullptr)) {
            result->Error("qr");
            return;
          }
          auto read = std::make_shared<QrRead>();
          read->path = *path;
          auto* context = new std::shared_ptr<QrRead>(read);
          if (!TrySubmitThreadpoolCallback(ReadQr, context, nullptr)) {
            delete context;
            KillTimer(window, kQrTimer);
            result->Error("qr");
            return;
          }
          qr_read_ = std::move(read);
          qr_result_ = std::move(result);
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
  if (qr_read_) {
    if (GetHandle()) KillTimer(GetHandle(), kQrTimer);
    qr_read_.reset();
    qr_result_.reset();
  }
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
  if (message == WM_TIMER && wparam == kQrTimer && qr_read_) {
    if (qr_read_->done) {
      KillTimer(hwnd, kQrTimer);
      auto read = std::move(qr_read_);
      auto reply = std::move(qr_result_);
      if (read->bytes.empty()) {
        reply->Error("qr");
      } else {
        reply->Success(flutter::EncodableValue(std::move(read->bytes)));
      }
    }
    return 0;
  }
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
