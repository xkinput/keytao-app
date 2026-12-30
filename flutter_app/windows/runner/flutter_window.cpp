#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>
#include <variant>

#include "flutter/generated_plugin_registrant.h"
#include "single_instance.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project, HWND dispatcher,
                             OpenQuick open, std::unique_ptr<flutter::EncodableValue> request)
    : dispatcher_(dispatcher), open_(std::move(open)), quick_(request != nullptr),
      request_(std::move(request)), project_(project) {}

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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  args_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "keytao/windows",
      &flutter::StandardMethodCodec::GetInstance());
  window_channel_ = std::make_unique<flutter::MethodChannel<>>(
      flutter_controller_->engine()->messenger(), "ink.rea.keytao/window",
      &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [window = GetHandle()](const flutter::MethodCall<>& call,
                             std::unique_ptr<flutter::MethodResult<>> result) {
        if (call.method_name() == "closeWindow") {
          result->Success();
          PostMessage(window, WM_CLOSE, 0, 0);
          return;
        }
        if (call.method_name() == "probeHotkeyTaken") {
          const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
          if (!args) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          const auto mod_it = args->find(flutter::EncodableValue("modifiers"));
          const auto vk_it = args->find(flutter::EncodableValue("vk"));
          if (mod_it == args->end() || vk_it == args->end()) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          const int64_t modifiers = mod_it->second.LongValue();
          const int64_t vk = vk_it->second.LongValue();
          if (modifiers <= 0 || vk <= 0) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          constexpr int kProbeHotkeyId = 0x5B4B;
          SetLastError(0);
          if (RegisterHotKey(nullptr, kProbeHotkeyId,
                             static_cast<UINT>(modifiers),
                             static_cast<UINT>(vk))) {
            UnregisterHotKey(nullptr, kProbeHotkeyId);
            result->Success(flutter::EncodableValue(false));
          } else {
            const DWORD err = GetLastError();
            result->Success(flutter::EncodableValue(
                err == ERROR_HOTKEY_ALREADY_REGISTERED));
          }
          return;
        }
        const auto* title = std::get_if<std::string>(call.arguments());
        if (call.method_name() != "setTitle" || !title) {
          result->NotImplemented();
          return;
        }
        const int length = MultiByteToWideChar(
            CP_UTF8, MB_ERR_INVALID_CHARS, title->c_str(), -1, nullptr, 0);
        if (length == 0) {
          result->Error("INVALID_TITLE", "Window title is not valid UTF-8.");
          return;
        }
        std::wstring wide_title(length, L'\0');
        if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, title->c_str(), -1,
                                wide_title.data(), length) == 0 ||
            !SetWindowTextW(window, wide_title.c_str())) {
          result->Error("SET_TITLE_FAILED", "Failed to set window title.");
          return;
        }
        result->Success();
      });

  quick_channel_ = std::make_unique<flutter::MethodChannel<>>(
      flutter_controller_->engine()->messenger(), "ink.rea.keytao/quick-add",
      &flutter::StandardMethodCodec::GetInstance());
  quick_channel_->SetMethodCallHandler([this](const flutter::MethodCall<>& call, OpenResult result) {
    const auto* map = std::get_if<flutter::EncodableMap>(call.arguments());
    const auto* flag = std::get_if<bool>(call.arguments());
    if (!quick_ && call.method_name() == "open" && map) {
      open_(*map, std::move(result));
    } else if (quick_ && call.method_name() == "takeRequest") {
      if (request_) result->Success(*request_);
      else result->Success();
      request_.reset();
    } else if (quick_ && call.method_name() == "setBusy" && flag) {
      busy_ = *flag;
      result->Success();
    } else if (quick_ && call.method_name() == "close" && flag) {
      saved_ = *flag;
      busy_ = false;
      result->Success();
      PostMessage(GetHandle(), WM_CLOSE, 0, 0);
    } else {
      result->NotImplemented();
    }
  });
  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    this->Show();
    PostMessage(GetHandle(), kKeyTaoFirstFrame, 0, 0);
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();
  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    args_channel_.reset();
    quick_channel_.reset();
    window_channel_.reset();
    flutter_controller_ = nullptr;
    PostMessage(dispatcher_, kKeyTaoWindowClosed, 0, 0);
  }

  Win32Window::OnDestroy();
}

bool FlutterWindow::ReceiveArgs(std::vector<std::string> values) {
  if (!args_channel_ || pending_args_.size() >= 64) return false;
  pending_args_.push_back(std::move(values));
  Present();
  DeliverPendingArgs();
  return true;
}

void FlutterWindow::Present() {
  if (!dart_ready_) return;
  ShowWindow(GetHandle(), IsIconic(GetHandle()) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(GetHandle());
  SetFocus(flutter_controller_->view()->GetNativeWindow());
}

void FlutterWindow::DeliverPendingArgs() {
  if (!dart_ready_ || !args_channel_) return;
  while (!pending_args_.empty()) {
    flutter::EncodableList values;
    for (const auto& arg : pending_args_.front()) values.emplace_back(arg);
    pending_args_.pop_front();
    args_channel_->InvokeMethod("appArgs",
        std::make_unique<flutter::EncodableValue>(std::move(values)));
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_CLOSE && quick_ && busy_) return 0;
  if (message == kKeyTaoFirstFrame) {
    dart_ready_ = true;
    DeliverPendingArgs();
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
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
