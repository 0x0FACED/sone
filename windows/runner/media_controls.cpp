#include "media_controls.h"

#include <flutter/standard_method_codec.h>
#include <roapi.h>
#include <systemmediatransportcontrolsinterop.h>
#include <winrt/Windows.Foundation.h>

#include <string>

namespace {
using flutter::EncodableMap;
using flutter::EncodableValue;
using namespace winrt::Windows::Media;

template <typename T>
const T& Field(const EncodableMap& state, const char* key) {
  return std::get<T>(state.at(EncodableValue(key)));
}
}  // namespace

MediaControls::MediaControls(HWND window, flutter::BinaryMessenger* messenger)
    : window_(window),
      channel_(std::make_unique<flutter::MethodChannel<EncodableValue>>(
          messenger, "dev.sone.sone/media",
          &flutter::StandardMethodCodec::GetInstance())) {
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        try {
          if (call.method_name() == "initialize") {
            Initialize();
          } else if (call.method_name() == "updateState") {
            const auto* state = call.arguments()
                                    ? std::get_if<EncodableMap>(call.arguments())
                                    : nullptr;
            if (!state || !controls_) {
              result->Error("media_state", "No initialized media session or state.");
              return;
            }
            Update(*state);
          } else if (call.method_name() == "dispose") {
            Dispose();
          } else {
            result->NotImplemented();
            return;
          }
          result->Success();
        } catch (const winrt::hresult_error& error) {
          Dispose();
          result->Error("media_session", winrt::to_string(error.message()));
        } catch (const std::exception& error) {
          result->Error("media_state", error.what());
        }
      });
}

MediaControls::~MediaControls() {
  channel_->SetMethodCallHandler(nullptr);
  Dispose();
}

void MediaControls::Initialize() {
  if (controls_) return;
  winrt::check_hresult(RoInitialize(RO_INIT_SINGLETHREADED));
  apartment_initialized_ = true;
  const auto interop = winrt::get_activation_factory<
      SystemMediaTransportControls, ISystemMediaTransportControlsInterop>();
  winrt::check_hresult(interop->GetForWindow(
      window_, winrt::guid_of<SystemMediaTransportControls>(),
      winrt::put_abi(controls_)));
  // SMTC invokes this on a worker thread. Only post the enum; Flutter method
  // channels and session updates stay on the platform/UI thread.
  button_token_ = controls_.ButtonPressed(
      [window = window_](const SystemMediaTransportControls&,
                         const SystemMediaTransportControlsButtonPressedEventArgs& args) {
        PostMessage(window, kButtonMessage, static_cast<WPARAM>(args.Button()), 0);
      });
  subscribed_ = true;
  controls_.IsEnabled(false);
}

void MediaControls::Update(const EncodableMap& state) {
  const bool has_track = Field<bool>(state, "hasTrack");
  controls_.IsPlayEnabled(Field<bool>(state, "canPlay"));
  controls_.IsPauseEnabled(Field<bool>(state, "canPause"));
  controls_.IsStopEnabled(has_track);
  controls_.IsNextEnabled(Field<bool>(state, "canNext"));
  controls_.IsPreviousEnabled(Field<bool>(state, "canPrevious"));
  const auto& status = Field<std::string>(state, "status");
  controls_.PlaybackStatus(
      !has_track ? MediaPlaybackStatus::Closed
      : Field<bool>(state, "loading") ? MediaPlaybackStatus::Changing
      : status == "playing" ? MediaPlaybackStatus::Playing
      : status == "paused" ? MediaPlaybackStatus::Paused
                           : MediaPlaybackStatus::Stopped);
  const auto& title = Field<std::string>(state, "title");
  const auto& artist = Field<std::string>(state, "artist");
  const auto& album = Field<std::string>(state, "album");
  if (!has_published_metadata_ ||
      last_has_track_ != has_track ||
      (has_track &&
       (last_title_ != title ||
        last_artist_ != artist ||
        last_album_ != album))) {
    auto updater = controls_.DisplayUpdater();
    if (has_track) {
      updater.Type(MediaPlaybackType::Music);
      const auto properties = updater.MusicProperties();
      properties.Title(winrt::to_hstring(title));
      properties.Artist(winrt::to_hstring(artist));
      properties.AlbumTitle(winrt::to_hstring(album));
    } else {
      updater.ClearAll();
    }
    updater.Update();
    has_published_metadata_ = true;
    last_has_track_ = has_track;
    if (has_track) {
      last_title_ = title;
      last_artist_ = artist;
      last_album_ = album;
    } else {
      last_title_.clear();
      last_artist_.clear();
      last_album_.clear();
    }
  }
  controls_.IsEnabled(has_track);
}

bool MediaControls::HandleMessage(UINT message, WPARAM button) {
  if (message != kButtonMessage) return false;
  if (!controls_) return true;
  const char* command = nullptr;
  switch (static_cast<SystemMediaTransportControlsButton>(button)) {
    case SystemMediaTransportControlsButton::Play:
      command = "play";
      break;
    case SystemMediaTransportControlsButton::Pause:
      command = "pause";
      break;
    case SystemMediaTransportControlsButton::Stop:
      command = "stop";
      break;
    case SystemMediaTransportControlsButton::Next:
      command = "next";
      break;
    case SystemMediaTransportControlsButton::Previous:
      command = "previous";
      break;
    default:
      return true;
  }
  channel_->InvokeMethod(command, nullptr);
  return true;
}

void MediaControls::Dispose() {
  if (controls_) {
    // Cleanup must also be safe while unwinding a failed WinRT call.
    try {
      if (subscribed_) controls_.ButtonPressed(button_token_);
      controls_.IsEnabled(false);
      controls_.PlaybackStatus(MediaPlaybackStatus::Closed);
      controls_.DisplayUpdater().ClearAll();
      controls_.DisplayUpdater().Update();
    } catch (const winrt::hresult_error&) {
      // The window or OS media session can already have been destroyed.
    }
    subscribed_ = false;
    controls_ = nullptr;
  }
  has_published_metadata_ = false;
  last_has_track_ = false;
  last_title_.clear();
  last_artist_.clear();
  last_album_.clear();
  if (apartment_initialized_) {
    RoUninitialize();
    apartment_initialized_ = false;
  }
}
