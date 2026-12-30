#ifndef RUNNER_MEDIA_CONTROLS_H_
#define RUNNER_MEDIA_CONTROLS_H_

#include <flutter/method_channel.h>
#include <flutter/encodable_value.h>
#include <flutter/binary_messenger.h>
#include <windows.h>
#include <winrt/Windows.Media.h>

#include <memory>
#include <string>

// Uses the OS session for this HWND, not a second audio player.
class MediaControls {
 public:
  static constexpr UINT kButtonMessage = WM_APP + 0x53;

  MediaControls(HWND window, flutter::BinaryMessenger* messenger);
  ~MediaControls();
  bool HandleMessage(UINT message, WPARAM button);

 private:
  void Initialize();
  void Update(const flutter::EncodableMap& state);
  void Dispose();

  HWND window_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  winrt::Windows::Media::SystemMediaTransportControls controls_{nullptr};
  winrt::event_token button_token_{};
  bool subscribed_ = false;
  bool apartment_initialized_ = false;
  bool has_published_metadata_ = false;
  bool last_has_track_ = false;
  std::string last_title_;
  std::string last_artist_;
  std::string last_album_;
};

#endif  // RUNNER_MEDIA_CONTROLS_H_
