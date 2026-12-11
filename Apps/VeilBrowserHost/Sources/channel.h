// The framed pipe to veild (see protocol.h).
#ifndef VEIL_BROWSER_CHANNEL_H_
#define VEIL_BROWSER_CHANNEL_H_

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <thread>

#include "include/cef_values.h"

namespace veil {

class Channel {
 public:
  using FrameHandler = std::function<void(uint8_t type, std::string payload)>;

  static Channel& Get();

  // Moves the pipe off stdin/stdout to private descriptors and points the
  // standard ones at /dev/null and stderr, so stray output from Chromium or a
  // library can never corrupt the framing.
  bool Open();

  // Starts the reader and writer threads. `on_frame` runs on the reader
  // thread; `on_closed` runs once when the host goes away.
  void Start(FrameHandler on_frame, std::function<void()> on_closed);
  void Stop();

  // Thread-safe. A droppable frame (video) is discarded instead of queued
  // while the host is not keeping up; returns false when it was dropped.
  bool Send(uint8_t type, const std::string& payload, bool droppable = false);
  void SendEvent(CefRefPtr<CefDictionaryValue> event);
  bool IsBackpressured();

 private:
  Channel() = default;
  void ReadLoop();
  void WriteLoop();
  void NotifyClosed();

  int in_fd_ = -1;
  int out_fd_ = -1;
  int wake_fds_[2] = {-1, -1};
  std::thread read_thread_;
  std::thread write_thread_;
  std::atomic<bool> stop_requested_{false};
  FrameHandler on_frame_;
  std::function<void()> on_closed_;
  std::once_flag closed_once_;
  std::mutex mutex_;
  std::condition_variable wake_;
  std::deque<std::string> queue_;
  size_t queued_bytes_ = 0;
  bool broken_ = false;
};

}  // namespace veil

#endif  // VEIL_BROWSER_CHANNEL_H_
