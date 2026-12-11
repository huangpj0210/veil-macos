#include "channel.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <unistd.h>

#include "json.h"
#include "protocol.h"

namespace veil {

namespace {

// Video is dropped (and a keyframe requested) beyond this much backlog.
constexpr size_t kDropThresholdBytes = 16u << 20;
// Hard ceiling for outbound queue memory across all frame kinds.
constexpr size_t kMaxQueuedBytes = 64u << 20;

bool ReadExact(int fd, int wake_fd, uint8_t* buffer, size_t size, const std::atomic<bool>& stop) {
  size_t done = 0;
  while (done < size) {
    if (stop.load()) {
      return false;
    }
    if (wake_fd >= 0) {
      struct pollfd fds[2];
      fds[0].fd = fd;
      fds[0].events = POLLIN;
      fds[0].revents = 0;
      fds[1].fd = wake_fd;
      fds[1].events = POLLIN;
      fds[1].revents = 0;
      int pr = poll(fds, 2, -1);
      if (pr < 0) {
        if (errno == EINTR) continue;
        return false;
      }
      if (stop.load() || (fds[1].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
        return false;
      }
      if (!(fds[0].revents & POLLIN) && (fds[0].revents & (POLLHUP | POLLERR | POLLNVAL))) {
        return false;
      }
    }
    ssize_t n = read(fd, buffer + done, size - done);
    if (n > 0) {
      done += static_cast<size_t>(n);
    } else if (n < 0 && errno == EINTR) {
      continue;
    } else {
      return false;
    }
  }
  return true;
}

bool WriteAll(int fd, const uint8_t* buffer, size_t size) {
  size_t done = 0;
  while (done < size) {
    ssize_t n = write(fd, buffer + done, size - done);
    if (n > 0) {
      done += static_cast<size_t>(n);
    } else if (n < 0 && errno == EINTR) {
      continue;
    } else {
      return false;
    }
  }
  return true;
}

}  // namespace

Channel& Channel::Get() {
  static Channel* channel = new Channel();
  return *channel;
}

bool Channel::Open() {
  signal(SIGPIPE, SIG_IGN);
  in_fd_ = dup(STDIN_FILENO);
  out_fd_ = dup(STDOUT_FILENO);
  if (in_fd_ < 0 || out_fd_ < 0) {
    return false;
  }
  fcntl(in_fd_, F_SETFD, FD_CLOEXEC);
  fcntl(out_fd_, F_SETFD, FD_CLOEXEC);
  if (pipe(wake_fds_) == 0) {
    fcntl(wake_fds_[0], F_SETFD, FD_CLOEXEC);
    fcntl(wake_fds_[1], F_SETFD, FD_CLOEXEC);
    int flags = fcntl(wake_fds_[1], F_GETFL, 0);
    if (flags >= 0) fcntl(wake_fds_[1], F_SETFL, flags | O_NONBLOCK);
  }
  int null_fd = open("/dev/null", O_RDWR);
  if (null_fd >= 0) {
    dup2(null_fd, STDIN_FILENO);
    close(null_fd);
  }
  dup2(STDERR_FILENO, STDOUT_FILENO);
  return true;
}

void Channel::Start(FrameHandler on_frame, std::function<void()> on_closed) {
  on_frame_ = std::move(on_frame);
  on_closed_ = std::move(on_closed);
  read_thread_ = std::thread([this] { ReadLoop(); });
  write_thread_ = std::thread([this] { WriteLoop(); });
}

void Channel::Stop() {
  stop_requested_.store(true);
  {
    std::lock_guard<std::mutex> lock(mutex_);
    broken_ = true;
    queue_.clear();
    queued_bytes_ = 0;
  }
  wake_.notify_all();
  if (wake_fds_[1] >= 0) {
    uint8_t byte = 1;
    (void)write(wake_fds_[1], &byte, 1);
  }
  if (read_thread_.joinable() && read_thread_.get_id() != std::this_thread::get_id()) {
    read_thread_.join();
  }
  if (write_thread_.joinable() && write_thread_.get_id() != std::this_thread::get_id()) {
    write_thread_.join();
  }
  if (wake_fds_[0] >= 0) { close(wake_fds_[0]); wake_fds_[0] = -1; }
  if (wake_fds_[1] >= 0) { close(wake_fds_[1]); wake_fds_[1] = -1; }
}

void Channel::ReadLoop() {
  std::string payload;
  while (!stop_requested_.load()) {
    uint8_t header[4];
    if (!ReadExact(in_fd_, wake_fds_[0], header, sizeof(header), stop_requested_)) {
      break;
    }
    uint32_t length = (uint32_t(header[0]) << 24) | (uint32_t(header[1]) << 16) |
                      (uint32_t(header[2]) << 8) | uint32_t(header[3]);
    if (length == 0 || length > kMaxFrameBytes) {
      break;
    }
    std::string body(length, '\0');
    if (!ReadExact(in_fd_, wake_fds_[0], reinterpret_cast<uint8_t*>(body.data()), length, stop_requested_)) {
      break;
    }
    uint8_t type = static_cast<uint8_t>(body[0]);
    if (stop_requested_.load()) break;
    on_frame_(type, body.substr(1));
  }
  if (!stop_requested_.load()) {
    NotifyClosed();
  }
}

void Channel::WriteLoop() {
  while (true) {
    std::string frame;
    {
      std::unique_lock<std::mutex> lock(mutex_);
      wake_.wait(lock, [this] { return !queue_.empty() || broken_; });
      if (broken_) {
        return;
      }
      frame = std::move(queue_.front());
      queue_.pop_front();
      queued_bytes_ -= frame.size();
    }
    if (!WriteAll(out_fd_, reinterpret_cast<const uint8_t*>(frame.data()), frame.size())) {
      {
        std::lock_guard<std::mutex> lock(mutex_);
        broken_ = true;
      }
      NotifyClosed();
      return;
    }
  }
}

bool Channel::Send(uint8_t type, const std::string& payload, bool droppable) {
  if (payload.size() + 1 > kMaxFrameBytes) {
    return false;
  }
  uint32_t length = static_cast<uint32_t>(payload.size() + 1);
  std::string frame;
  frame.reserve(payload.size() + 5);
  frame.push_back(static_cast<char>(length >> 24));
  frame.push_back(static_cast<char>((length >> 16) & 0xFF));
  frame.push_back(static_cast<char>((length >> 8) & 0xFF));
  frame.push_back(static_cast<char>(length & 0xFF));
  frame.push_back(static_cast<char>(type));
  frame.append(payload);
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (broken_) {
      return false;
    }
    if (droppable && queued_bytes_ > kDropThresholdBytes) {
      return false;
    }
    if (queued_bytes_ + frame.size() > kMaxQueuedBytes) {
      broken_ = true;
      wake_.notify_all();
      NotifyClosed();
      return false;
    }
    queued_bytes_ += frame.size();
    queue_.push_back(std::move(frame));
  }
  wake_.notify_one();
  return true;
}

bool Channel::IsBackpressured() {
  std::lock_guard<std::mutex> lock(mutex_);
  return queued_bytes_ > kDropThresholdBytes;
}

void Channel::SendEvent(CefRefPtr<CefDictionaryValue> event) {
  Send(kKernelEvent, WriteObject(event));
}

void Channel::NotifyClosed() {
  std::call_once(closed_once_, [this] {
    if (on_closed_) {
      on_closed_();
    }
  });
}

}  // namespace veil
