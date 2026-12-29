#include "flutter_window.h"

#include <shlobj.h>

#include <cstring>
#include <optional>
#include <string>

#include "audio_ducking.h"
#include "flutter/generated_plugin_registrant.h"
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

namespace {

bool CopyFileToWindowsClipboard(HWND hwnd, const std::string& utf8_path) {
  if (utf8_path.empty()) return false;
  int len = MultiByteToWideChar(CP_UTF8, 0, utf8_path.c_str(), -1, nullptr, 0);
  if (len <= 1) return false;
  std::wstring wide_path(static_cast<size_t>(len - 1), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8_path.c_str(), -1, wide_path.data(), len);
  DWORD attrs = GetFileAttributesW(wide_path.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES || (attrs & FILE_ATTRIBUTE_DIRECTORY)) {
    return false;
  }
  size_t bytes =
      sizeof(DROPFILES) + (wide_path.size() + 2) * sizeof(wchar_t);
  HGLOBAL hglobal = GlobalAlloc(GHND, bytes);
  if (!hglobal) return false;
  auto* drop = static_cast<DROPFILES*>(GlobalLock(hglobal));
  if (!drop) {
    GlobalFree(hglobal);
    return false;
  }
  drop->pFiles = sizeof(DROPFILES);
  drop->fWide = TRUE;
  auto* dest = reinterpret_cast<wchar_t*>(
      reinterpret_cast<unsigned char*>(drop) + sizeof(DROPFILES));
  std::memcpy(dest, wide_path.c_str(), (wide_path.size() + 1) * sizeof(wchar_t));
  dest[wide_path.size() + 1] = L'\0';
  GlobalUnlock(hglobal);
  if (!OpenClipboard(hwnd)) {
    GlobalFree(hglobal);
    return false;
  }
  EmptyClipboard();
  bool ok = SetClipboardData(CF_HDROP, hglobal) != nullptr;
  CloseClipboard();
  if (!ok) {
    GlobalFree(hglobal);
  }
  return ok;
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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  media_controls_ = std::make_unique<MediaControls>(
      GetHandle(), flutter_controller_->engine()->messenger());
  audio_ducking_ = std::make_unique<AudioDucking>(
      GetHandle(), flutter_controller_->engine()->messenger());

  auto share_channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "dev.sone.sone/desktop_share",
          &flutter::StandardMethodCodec::GetInstance());
  share_channel->SetMethodCallHandler(
      [hwnd = GetHandle()](
          const flutter::MethodCall<flutter::EncodableValue>& call,
          std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
              result) {
        if (call.method_name() != "copyFileToClipboard") {
          result->NotImplemented();
          return;
        }
        const auto* path = std::get_if<std::string>(call.arguments());
        result->Success(flutter::EncodableValue(
            path != nullptr && CopyFileToWindowsClipboard(hwnd, *path)));
      });
  // Channel stays registered with BinaryMessenger; keep handle alive.
  static auto* kept_share_channel = share_channel.release();
  (void)kept_share_channel;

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
  audio_ducking_.reset();
  media_controls_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (media_controls_ && media_controls_->HandleMessage(message, wparam)) {
    return 0;
  }
  if (audio_ducking_ && audio_ducking_->HandleMessage(message, wparam, lparam)) {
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
