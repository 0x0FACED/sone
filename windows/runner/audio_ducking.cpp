#include "audio_ducking.h"

#include <audioclient.h>
#include <audiopolicy.h>
#include <endpointvolume.h>
#include <mmdeviceapi.h>
#include <process.h>
#include <wrl.h>

#include <flutter/event_stream_handler_functions.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cwchar>
#include <list>
#include <new>
#include <optional>
#include <utility>
#include <vector>

namespace {

using Microsoft::WRL::ClassicCom;
using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Make;
using Microsoft::WRL::RuntimeClass;
using Microsoft::WRL::RuntimeClassFlags;

constexpr UINT kDuckingMessage = WM_APP + 0x54;
constexpr DWORD kMeterIntervalMs = 15;
constexpr auto kSilenceGrace = std::chrono::milliseconds(300);
constexpr float kSignalFloor = 0.0001f;  // -80 dBFS.

enum class Signal { kIdle, kSilent, kAudible };

struct CloseWinHandle {
  void operator()(HANDLE handle) const { CloseHandle(handle); }
};
using WinHandle = std::unique_ptr<void, CloseWinHandle>;

struct FreeTaskMemory {
  void operator()(wchar_t* value) const { CoTaskMemFree(value); }
};

// A COM callback can outlive its registration while a call is in flight.
// Keep the event alive with the callback, not just with the worker.
struct WakeEvent {
  const WinHandle handle{CreateEventW(nullptr, FALSE, FALSE, nullptr)};
  void Signal() const { SetEvent(handle.get()); }
};

class DeviceNotifications final
    : public RuntimeClass<RuntimeClassFlags<ClassicCom>, IMMNotificationClient> {
 public:
  explicit DeviceNotifications(const std::shared_ptr<WakeEvent>& wake)
      : wake_(wake) {}

  bool TakeChanges() { return changed_.exchange(false); }

  IFACEMETHODIMP OnDeviceStateChanged(LPCWSTR, DWORD) override {
    return Notify();
  }
  IFACEMETHODIMP OnDeviceAdded(LPCWSTR) override { return Notify(); }
  IFACEMETHODIMP OnDeviceRemoved(LPCWSTR) override { return Notify(); }
  IFACEMETHODIMP OnDefaultDeviceChanged(EDataFlow flow, ERole, LPCWSTR) override {
    // The set can stay unchanged while Windows moves streams between outputs.
    return flow == eRender ? Notify() : S_OK;
  }
  IFACEMETHODIMP OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) override {
    return S_OK;
  }

 private:
  HRESULT Notify() {
    changed_.store(true);
    wake_->Signal();
    return S_OK;
  }

  const std::shared_ptr<WakeEvent> wake_;
  std::atomic<bool> changed_{true};
};

struct PendingSession {
  ComPtr<IAudioSessionControl> control;
  PendingSession* next;
};

class SessionNotifications final
    : public RuntimeClass<RuntimeClassFlags<ClassicCom>,
                          IAudioSessionNotification, IAudioSessionEvents> {
 public:
  explicit SessionNotifications(const std::shared_ptr<WakeEvent>& wake)
      : wake_(wake) {}

  ~SessionNotifications() {
    auto* entry = TakePending();
    while (entry) {
      auto* next = entry->next;
      delete entry;
      entry = next;
    }
  }

  PendingSession* TakePending() { return pending_.exchange(nullptr); }
  bool TakeChanges() { return changed_.exchange(false); }

  IFACEMETHODIMP OnSessionCreated(IAudioSessionControl* session) override {
    // The enumerator can miss sessions delivered here. Retain the supplied
    // control for the MTA worker without waiting or making audio API calls.
    auto* entry = new (std::nothrow)
        PendingSession{ComPtr<IAudioSessionControl>(session), pending_.load()};
    if (!entry) {
      return E_OUTOFMEMORY;
    }
    while (!pending_.compare_exchange_weak(entry->next, entry)) {
    }
    wake_->Signal();
    return S_OK;
  }

  IFACEMETHODIMP OnStateChanged(AudioSessionState) override { return Notify(); }
  IFACEMETHODIMP OnSessionDisconnected(AudioSessionDisconnectReason) override {
    return Notify();
  }
  IFACEMETHODIMP OnSimpleVolumeChanged(float, BOOL, LPCGUID) override {
    return Notify();
  }
  IFACEMETHODIMP OnDisplayNameChanged(LPCWSTR, LPCGUID) override { return S_OK; }
  IFACEMETHODIMP OnIconPathChanged(LPCWSTR, LPCGUID) override { return S_OK; }
  IFACEMETHODIMP OnChannelVolumeChanged(DWORD, float*, DWORD, LPCGUID) override {
    return S_OK;
  }
  IFACEMETHODIMP OnGroupingParamChanged(LPCGUID, LPCGUID) override { return S_OK; }

 private:
  HRESULT Notify() {
    changed_.store(true);
    wake_->Signal();
    return S_OK;
  }

  const std::shared_ptr<WakeEvent> wake_;
  std::atomic<PendingSession*> pending_{nullptr};
  std::atomic<bool> changed_{false};
};

bool IsObservedSession(IAudioSessionControl2* session) {
  if (session->IsSystemSoundsSession() == S_OK) {
    return true;
  }
  DWORD pid = 0;
  // S_OK identifies the owner of single-process sessions only.
  if (session->GetProcessId(&pid) != S_OK || !pid ||
      pid == GetCurrentProcessId()) {
    return false;
  }
  const WinHandle process{OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION,
                                      FALSE, pid)};
  if (!process) {
    return false;
  }
  wchar_t path[32768];
  DWORD length = static_cast<DWORD>(sizeof(path) / sizeof(*path));
  if (!QueryFullProcessImageNameW(process.get(), 0, path, &length)) {
    return false;
  }
  const wchar_t* separator = std::wcsrchr(path, L'\\');
  const wchar_t* basename = separator ? separator + 1 : path;
  return CompareStringOrdinal(basename, -1, L"Telegram.exe", -1, TRUE) ==
         CSTR_EQUAL;
}

struct WatchedSession {
  ComPtr<IAudioSessionControl> control;
  ComPtr<IAudioMeterInformation> meter;
  ComPtr<ISimpleAudioVolume> volume;
  std::unique_ptr<wchar_t, FreeTaskMemory> id;
  bool active = false;

  bool Refresh() {
    AudioSessionState state;
    if (FAILED(control->GetState(&state)) || state == AudioSessionStateExpired) {
      return false;
    }
    active = state == AudioSessionStateActive;
    if (active && volume) {
      BOOL muted;
      float level;
      active = SUCCEEDED(volume->GetMute(&muted)) && !muted &&
               SUCCEEDED(volume->GetMasterVolume(&level)) && level > 0.0f;
    }
    return true;
  }
};

class RenderEndpoint {
 public:
  RenderEndpoint(IMMDevice* device, const std::shared_ptr<WakeEvent>& wake) {
    if (FAILED(device->Activate(
            __uuidof(IAudioSessionManager2), CLSCTX_ALL, nullptr,
            reinterpret_cast<void**>(manager_.GetAddressOf())))) {
      return;
    }
    notifications_ = Make<SessionNotifications>(wake);
    if (!notifications_ ||
        FAILED(manager_->RegisterSessionNotification(notifications_.Get()))) {
      notifications_.Reset();
      return;
    }

    ComPtr<IAudioSessionEnumerator> enumerator;
    int count;
    // GetCount enables session creation notifications after registration.
    if (FAILED(manager_->GetSessionEnumerator(enumerator.GetAddressOf())) ||
        FAILED(enumerator->GetCount(&count))) {
      manager_->UnregisterSessionNotification(notifications_.Get());
      notifications_.Reset();
      return;
    }
    for (int i = 0; i < count; ++i) {
      ComPtr<IAudioSessionControl> control;
      if (SUCCEEDED(enumerator->GetSession(i, control.GetAddressOf()))) {
        AddSession(std::move(control));
      }
    }
  }

  RenderEndpoint(const RenderEndpoint&) = delete;
  RenderEndpoint& operator=(const RenderEndpoint&) = delete;

  ~RenderEndpoint() {
    if (notifications_) {
      manager_->UnregisterSessionNotification(notifications_.Get());
      for (auto& session : sessions_) {
        session.control->UnregisterAudioSessionNotification(notifications_.Get());
      }
    }
  }

  Signal ReadSignal() {
    if (!notifications_) {
      return Signal::kIdle;
    }
    auto* entry = notifications_->TakePending();
    while (entry) {
      auto* next = entry->next;
      AddSession(std::move(entry->control));
      delete entry;
      entry = next;
    }
    if (notifications_->TakeChanges()) {
      for (size_t i = 0; i < sessions_.size();) {
        if (sessions_[i].Refresh()) {
          ++i;
        } else {
          sessions_[i].control->UnregisterAudioSessionNotification(
              notifications_.Get());
          if (i + 1 < sessions_.size()) {
            sessions_[i] = std::move(sessions_.back());
          }
          sessions_.pop_back();
        }
      }
    }
    Signal signal = Signal::kIdle;
    for (const auto& session : sessions_) {
      float peak;
      if (session.active && SUCCEEDED(session.meter->GetPeakValue(&peak))) {
        if (peak > kSignalFloor) {
          return Signal::kAudible;
        }
        signal = Signal::kSilent;
      }
    }
    return signal;
  }

 private:
  void AddSession(ComPtr<IAudioSessionControl> control) {
    ComPtr<IAudioSessionControl2> identity;
    if (FAILED(control.As(&identity)) || !IsObservedSession(identity.Get())) {
      return;
    }
    wchar_t* id = nullptr;
    const auto id_result = identity->GetSessionInstanceIdentifier(&id);
    WatchedSession session;
    session.id.reset(id);
    if (FAILED(id_result) || !id ||
        std::any_of(sessions_.begin(), sessions_.end(), [&](const auto& item) {
          return std::wcscmp(item.id.get(), id) == 0;
        }) ||
        FAILED(control.As(&session.meter))) {
      return;
    }

    // Metering still works if volume information is unavailable.
    control.As(&session.volume);
    session.control = std::move(control);
    if (SUCCEEDED(session.control->RegisterAudioSessionNotification(
            notifications_.Get()))) {
      if (session.Refresh()) {
        sessions_.push_back(std::move(session));
      } else {
        session.control->UnregisterAudioSessionNotification(notifications_.Get());
      }
    }
  }

  ComPtr<IAudioSessionManager2> manager_;
  ComPtr<SessionNotifications> notifications_;
  std::vector<WatchedSession> sessions_;
};

}  // namespace

class AudioDucking::Monitor {
 public:
  Monitor(HWND window, WPARAM generation)
      : window_(window), generation_(generation) {}

  ~Monitor() {
    if (thread_) {
      SetEvent(stop_.get());
      WaitForSingleObject(thread_.get(), INFINITE);
    }
  }

  bool Start() {
    if (!stop_ || !wake_->handle) {
      return false;
    }
    thread_.reset(reinterpret_cast<HANDLE>(
        _beginthreadex(nullptr, 0, &ThreadEntry, this, 0, nullptr)));
    return static_cast<bool>(thread_);
  }

 private:
  static unsigned __stdcall ThreadEntry(void* context) {
    auto& monitor = *static_cast<Monitor*>(context);
    if (SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED))) {
      monitor.Run();
      CoUninitialize();
    } else {
      monitor.Publish(false);
    }
    return 0;
  }

  void Publish(bool active) {
    if (published_ != active &&
        PostMessageW(window_, kDuckingMessage, generation_, active ? 1 : 0)) {
      published_ = active;
    }
  }

  void RefreshEndpoints(IMMDeviceEnumerator* enumerator,
                        std::list<RenderEndpoint>& endpoints) {
    endpoints.clear();
    ComPtr<IMMDeviceCollection> devices;
    UINT count;
    if (FAILED(enumerator->EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE,
                                             devices.GetAddressOf())) ||
        FAILED(devices->GetCount(&count))) {
      return;
    }
    for (UINT i = 0; i < count; ++i) {
      if (WaitForSingleObject(stop_.get(), 0) == WAIT_OBJECT_0) {
        return;
      }
      ComPtr<IMMDevice> device;
      if (SUCCEEDED(devices->Item(i, device.GetAddressOf()))) {
        endpoints.emplace_back(device.Get(), wake_);
      }
    }
  }

  void Run() {
    if (WaitForSingleObject(stop_.get(), 0) == WAIT_OBJECT_0) {
      return;
    }
    const auto notifications = Make<DeviceNotifications>(wake_);
    ComPtr<IMMDeviceEnumerator> enumerator;
    if (!notifications ||
        FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
                                CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(enumerator.GetAddressOf()))) ||
        FAILED(enumerator->RegisterEndpointNotificationCallback(
            notifications.Get()))) {
      Publish(false);
      return;
    }

    std::list<RenderEndpoint> endpoints;
    const HANDLE handles[] = {stop_.get(), wake_->handle.get()};
    using Clock = std::chrono::steady_clock;
    Clock::time_point audible_until{};
    for (;;) {
      if (notifications->TakeChanges()) {
        RefreshEndpoints(enumerator.Get(), endpoints);
      }
      Signal signal = Signal::kIdle;
      for (auto& endpoint : endpoints) {
        signal = std::max(signal, endpoint.ReadSignal());
      }
      const bool sample = signal != Signal::kIdle;
      if (sample) {
        // A running stream can render silence. Hold across brief gaps in
        // speech but only poll peak metadata while a target is running.
        const auto now = Clock::now();
        if (signal == Signal::kAudible) {
          audible_until = now + kSilenceGrace;
        }
        Publish(now < audible_until);
      } else {
        audible_until = Clock::time_point{};
        Publish(false);
      }

      const DWORD result = WaitForMultipleObjects(
          2, handles, FALSE, sample ? kMeterIntervalMs : INFINITE);
      if (result == WAIT_OBJECT_0) {
        break;
      }
      if (result != WAIT_OBJECT_0 + 1 && result != WAIT_TIMEOUT) {
        Publish(false);
        break;
      }
    }

    enumerator->UnregisterEndpointNotificationCallback(notifications.Get());
  }

  const HWND window_;
  const WPARAM generation_;
  const WinHandle stop_{CreateEventW(nullptr, TRUE, FALSE, nullptr)};
  const std::shared_ptr<WakeEvent> wake_ = std::make_shared<WakeEvent>();
  WinHandle thread_;
  std::optional<bool> published_;
};

AudioDucking::AudioDucking(HWND window, flutter::BinaryMessenger* messenger)
    : window_(window),
      channel_(messenger, "dev.sone.sone/audio_ducking",
               &flutter::StandardMethodCodec::GetInstance()) {
  using Value = flutter::EncodableValue;
  using Error = flutter::StreamHandlerError<Value>;
  channel_.SetStreamHandler(
      std::make_unique<flutter::StreamHandlerFunctions<Value>>(
          [this](const Value*,
                 std::unique_ptr<flutter::EventSink<Value>>&& sink)
              -> std::unique_ptr<Error> {
            Stop();
            sink_ = std::move(sink);
            monitor_ = std::make_unique<Monitor>(window_, ++generation_);
            if (!monitor_->Start()) {
              monitor_.reset();
              sink_->Success(Value(false));
            }
            return nullptr;
          },
          [this](const Value*) -> std::unique_ptr<Error> {
            Stop();
            return nullptr;
          }));
}

AudioDucking::~AudioDucking() {
  channel_.SetStreamHandler(nullptr);
  Stop();
}

bool AudioDucking::HandleMessage(UINT message, WPARAM generation,
                                 LPARAM active) {
  if (message != kDuckingMessage) {
    return false;
  }
  if (sink_ && generation == generation_) {
    sink_->Success(flutter::EncodableValue(active != 0));
  }
  return true;
}

void AudioDucking::Stop() {
  sink_.reset();
  monitor_.reset();
}
