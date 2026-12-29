#ifndef RUNNER_AUDIO_DUCKING_H_
#define RUNNER_AUDIO_DUCKING_H_

#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <windows.h>

#include <memory>

// Observes render sessions only while Flutter is listening.
class AudioDucking {
 public:
  AudioDucking(HWND window, flutter::BinaryMessenger* messenger);
  ~AudioDucking();
  bool HandleMessage(UINT message, WPARAM generation, LPARAM active);

 private:
  class Monitor;
  void Stop();

  const HWND window_;
  flutter::EventChannel<flutter::EncodableValue> channel_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink_;
  std::unique_ptr<Monitor> monitor_;
  WPARAM generation_ = 0;
};

#endif  // RUNNER_AUDIO_DUCKING_H_
