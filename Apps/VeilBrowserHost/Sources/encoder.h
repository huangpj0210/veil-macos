// Hardware H.264 encoding of on-demand CDP screencast frames (architecture §10.4).
//
// In native windowed mode, local Mac viewers composite Chromium's GPU CAContext
// directly via CALayerHost with zero encoding. Only when `op: "stream"` is active
// (video recording, remote/non-layer viewers, or debug snapshot mirroring), the
// kernel enables CDP Page.startScreencast and feeds encoded JPEG/PNG bytes here.
//
// Threads: SubmitEncodedImage/ReencodeLastFrame are called from CEF's UI thread
// and only move the newest encoded payload into a single-slot handoff (latest
// wins). Image decoding, CVPixelBuffer pooling, and VTCompressionSession creation,
// encoding, and destruction all happen on the encoder's dedicated serial queue.
#ifndef VEIL_BROWSER_ENCODER_H_
#define VEIL_BROWSER_ENCODER_H_

#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace veil {

class VideoEncoder {
 public:
  explicit VideoEncoder(int page);
  ~VideoEncoder();

  VideoEncoder(const VideoEncoder&) = delete;
  VideoEncoder& operator=(const VideoEncoder&) = delete;

  // Queues the newest base64-encoded JPEG/PNG payload for off-thread base64 +
  // image decode and H.264 encode (latest wins).
  void SubmitBase64Image(std::string base64, int64_t pts_us, int expected_width = 0, int expected_height = 0);

  // Records a requested output pixel size generation so transitional/letterboxed
  // captures can be discarded without regressing across concurrent resizes.
  void AllowResizeGeneration(int primary_w, int primary_h, int alt_w = 0, int alt_h = 0);
  void ResetEncodedSize() { last_emitted_size_.store(0); }
  bool HasEncodedSize(int width, int height) const;

  // Forces a keyframe from the last decoded view (e.g. when a new watcher joins
  // on a static page). Calls `repaint` if no frame has arrived yet.
  void ReencodeLastFrame(int64_t pts_us);

  void RequestKeyframe() { force_keyframe_ = true; }
  void SetBitrate(int bits_per_second);

  // Called from VideoToolbox's output thread.
  void Emit(CMSampleBufferRef sample);
  void OnEncodeFailed();

  // Asks for a fresh frame (any thread); a static page otherwise never sends
  // the keyframe that repairs a dropped frame.
  std::function<void()> repaint;

 public:
  struct CallbackContext {
    std::mutex mutex;
    VideoEncoder* encoder = nullptr;
    std::atomic<bool> alive{true};
    std::atomic<uint64_t> generation{0};
  };

 private:
  struct Session {
    VTCompressionSessionRef session = nullptr;
    int width = 0;
    int height = 0;
    bool low_latency = false;
  };

  void ScheduleDrainLocked();
  bool IsAllowedSize(int width, int height);
  bool EvaluateDecodedSize(int width, int height, bool commit);
  bool CanQueueSize(int width, int height);
  bool AcceptDecodedSize(int width, int height);

  // Encoder queue.
  static CVPixelBufferRef Acquire(CVPixelBufferPoolRef& pool, int& pool_width, int& pool_height, int width, int height);
  CVPixelBufferRef DecodeImage(void* image_source, int width, int height);
  void Drain();
  void Encode(CVPixelBufferRef frame, int64_t pts_us);
  Session CreateSession(int width, int height);
  void EnsureSession(int width, int height);
  void DestroySession();
  static void Release(Session& session);

  const int page_;
  uint64_t callback_id_ = 0;
  std::shared_ptr<CallbackContext> callback_context_;
  void* queue_ = nullptr;  // dispatch_queue_t; opaque here because plain C++ may include this header

  // Handed from the UI thread to the encoder queue.
  std::mutex slot_mutex_;
  void* slot_source_ = nullptr;  // CGImageSourceRef retained across threads
  bool slot_has_image_ = false;
  bool slot_reencode_ = false;
  int64_t slot_pts_ = 0;
  int slot_width_ = 0;
  int slot_height_ = 0;
  bool drain_scheduled_ = false;

  struct Size {
    int width = 0;
    int height = 0;
    uint64_t seq = 0;
  };
  std::mutex allowed_sizes_mutex_;
  std::vector<Size> allowed_sizes_;
  uint64_t next_size_seq_ = 0;
  uint64_t latest_requested_seq_ = 0;
  uint64_t highest_decoded_seq_ = 0;

  // Encoder queue only.
  Session current_;
  CVPixelBufferPoolRef pool_ = nullptr;
  int pool_width_ = 0;
  int pool_height_ = 0;
  CVPixelBufferRef last_view_ = nullptr;
  int bitrate_ = 8'000'000;

  std::atomic<uint64_t> last_emitted_size_{0};
  std::atomic<bool> force_keyframe_{true};
  std::atomic<bool> low_latency_active_{false};
  std::atomic<bool> low_latency_failed_{false};
};

}  // namespace veil

#endif  // VEIL_BROWSER_ENCODER_H_
