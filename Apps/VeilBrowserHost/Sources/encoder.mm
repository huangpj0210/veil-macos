#include "encoder.h"

#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#include <dispatch/dispatch.h>

#include <cstring>
#include <limits>
#include <string>
#include <unordered_map>

#include "channel.h"
#include "protocol.h"

namespace veil {

namespace {

void PutU16(std::string& out, uint16_t value) {
  out.push_back(static_cast<char>(value >> 8));
  out.push_back(static_cast<char>(value & 0xFF));
}

void PutU32(std::string& out, uint32_t value) {
  for (int shift = 24; shift >= 0; shift -= 8) out.push_back(static_cast<char>((value >> shift) & 0xFF));
}

void PutI64(std::string& out, int64_t value) {
  uint64_t bits = static_cast<uint64_t>(value);
  for (int shift = 56; shift >= 0; shift -= 8) out.push_back(static_cast<char>((bits >> shift) & 0xFF));
}

std::mutex& CallbackRegistryMutex() {
  static auto* mutex = new std::mutex();
  return *mutex;
}

std::unordered_map<uint64_t, std::shared_ptr<VideoEncoder::CallbackContext>>& CallbackRegistry() {
  static auto* registry = new std::unordered_map<uint64_t, std::shared_ptr<VideoEncoder::CallbackContext>>();
  return *registry;
}

dispatch_queue_t EncoderQueue(void* queue) { return (__bridge dispatch_queue_t)queue; }

std::atomic<uint64_t>& NextCallbackID() {
  static auto* next = new std::atomic<uint64_t>(1);
  return *next;
}

void OnEncoded(void* refcon, void* source_refcon, OSStatus status, VTEncodeInfoFlags, CMSampleBufferRef sample) {
  uint64_t callback_id = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(refcon));
  uint64_t frame_gen = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(source_refcon));
  std::shared_ptr<VideoEncoder::CallbackContext> ctx;
  {
    std::lock_guard lock(CallbackRegistryMutex());
    auto it = CallbackRegistry().find(callback_id);
    if (it == CallbackRegistry().end()) return;
    ctx = it->second;
  }
  std::lock_guard lock(ctx->mutex);
  if (!ctx->alive.load() || !ctx->encoder || ctx->generation.load() != frame_gen) return;
  if (status != noErr) {
    ctx->encoder->OnEncodeFailed();
    return;
  }
  if (sample == nullptr) return;
  ctx->encoder->Emit(sample);
}

}  // namespace

VideoEncoder::VideoEncoder(int page) : page_(page) {
  callback_context_ = std::make_shared<CallbackContext>();
  callback_context_->encoder = this;
  callback_id_ = NextCallbackID().fetch_add(1);
  {
    std::lock_guard lock(CallbackRegistryMutex());
    CallbackRegistry()[callback_id_] = callback_context_;
  }
  dispatch_queue_attr_t attributes =
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
  queue_ = (__bridge_retained void*)dispatch_queue_create("com.veildawn.veil.browser.encoder", attributes);
}

VideoEncoder::~VideoEncoder() {
  {
    std::lock_guard lock(CallbackRegistryMutex());
    CallbackRegistry().erase(callback_id_);
  }
  if (callback_context_) {
    std::lock_guard lock(callback_context_->mutex);
    callback_context_->alive.store(false);
    callback_context_->encoder = nullptr;
    callback_context_->generation.fetch_add(1);
  }
  {
    std::lock_guard lock(slot_mutex_);
    if (slot_source_) {
      CFRelease(static_cast<CGImageSourceRef>(slot_source_));
      slot_source_ = nullptr;
    }
    slot_has_image_ = false;
  }
  // Wait for every block already queued on the encoder serial queue.
  dispatch_sync(EncoderQueue(queue_), ^{
    DestroySession();
    if (last_view_) CVPixelBufferRelease(last_view_);
    last_view_ = nullptr;
    if (pool_) CVPixelBufferPoolRelease(pool_);
    pool_ = nullptr;
  });
  CFBridgingRelease(queue_);
  queue_ = nullptr;
}

CVPixelBufferRef VideoEncoder::Acquire(CVPixelBufferPoolRef& pool, int& pool_width, int& pool_height, int width,
                                       int height) {
  if (!pool || pool_width != width || pool_height != height) {
    if (pool) CVPixelBufferPoolRelease(pool);
    pool = nullptr;
    NSDictionary* attributes = @{
      (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
      (id)kCVPixelBufferWidthKey : @(width),
      (id)kCVPixelBufferHeightKey : @(height),
      (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    NSDictionary* poolAttributes = @{(id)kCVPixelBufferPoolMinimumBufferCountKey : @(4)};
    if (CVPixelBufferPoolCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttributes,
                                (__bridge CFDictionaryRef)attributes, &pool) != kCVReturnSuccess) {
      pool = nullptr;
      return nullptr;
    }
    pool_width = width;
    pool_height = height;
  }
  CVPixelBufferRef buffer = nullptr;
  if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) != kCVReturnSuccess) return nullptr;
  return buffer;
}

// MARK: UI thread

void VideoEncoder::ScheduleDrainLocked() {
  if (drain_scheduled_) return;
  drain_scheduled_ = true;
  dispatch_async(EncoderQueue(queue_), ^{ Drain(); });
}

void VideoEncoder::SubmitBase64Image(std::string base64, int64_t pts_us, int expected_width, int expected_height) {
  if (base64.empty()) return;
  NSData* raw = [[NSData alloc] initWithBytesNoCopy:const_cast<char*>(base64.data())
                                             length:base64.size()
                                       freeWhenDone:NO];
  if (!raw) return;
  NSData* data = [[NSData alloc] initWithBase64EncodedData:raw options:NSDataBase64DecodingIgnoreUnknownCharacters];
  if (!data || data.length == 0) return;
  CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, nullptr);
  if (!source) return;
  int width = 0;
  int height = 0;
  if (CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr)) {
    CFTypeRef w = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
    CFTypeRef h = CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
    if (w && CFGetTypeID(w) == CFNumberGetTypeID()) {
      CFNumberGetValue(static_cast<CFNumberRef>(w), kCFNumberIntType, &width);
    }
    if (h && CFGetTypeID(h) == CFNumberGetTypeID()) {
      CFNumberGetValue(static_cast<CFNumberRef>(h), kCFNumberIntType, &height);
    }
    CFRelease(props);
  }
  // Drop letterboxed or stale captures before taking the handoff slot so they
  // cannot overwrite a valid resize screenshot already queued for encoding.
  if (width <= 0 || height <= 0 ||
      (expected_width > 0 && expected_height > 0 && (width != expected_width || height != expected_height)) ||
      !CanQueueSize(width, height)) {
    CFRelease(source);
    return;
  }
  std::lock_guard lock(slot_mutex_);
  if (slot_source_) {
    CFRelease(static_cast<CGImageSourceRef>(slot_source_));
  }
  slot_source_ = source;
  slot_has_image_ = true;
  slot_width_ = width;
  slot_height_ = height;
  slot_pts_ = pts_us;
  ScheduleDrainLocked();
}

void VideoEncoder::AllowResizeGeneration(int primary_w, int primary_h, int alt_w, int alt_h) {
  if ((primary_w <= 0 || primary_h <= 0) && (alt_w <= 0 || alt_h <= 0)) return;
  std::lock_guard lock(allowed_sizes_mutex_);
  uint64_t seq = ++next_size_seq_;
  latest_requested_seq_ = seq;
  auto upsert = [&](int width, int height) {
    if (width <= 0 || height <= 0) return;
    for (auto& entry : allowed_sizes_) {
      if (entry.width == width && entry.height == height) {
        entry.seq = seq;
        return;
      }
    }
    if (allowed_sizes_.size() >= 64) allowed_sizes_.erase(allowed_sizes_.begin());
    allowed_sizes_.push_back({width, height, seq});
  };
  upsert(primary_w, primary_h);
  if (alt_w != primary_w || alt_h != primary_h) {
    upsert(alt_w, alt_h);
  }
}

bool VideoEncoder::IsAllowedSize(int width, int height) {
  std::lock_guard lock(allowed_sizes_mutex_);
  if (allowed_sizes_.empty()) return true;
  for (const auto& entry : allowed_sizes_) {
    if (entry.width == width && entry.height == height) {
      return entry.seq >= highest_decoded_seq_;
    }
  }
  return false;
}

bool VideoEncoder::EvaluateDecodedSize(int width, int height, bool commit) {
  std::lock_guard lock(allowed_sizes_mutex_);
  if (allowed_sizes_.empty()) return true;
  for (const auto& entry : allowed_sizes_) {
    if (entry.width == width && entry.height == height) {
      if (entry.seq < highest_decoded_seq_) return false;
      if (entry.seq + 2 < latest_requested_seq_) return false;
      if (entry.seq < latest_requested_seq_ && HasEncodedSize(width, height)) return false;
      if (commit) highest_decoded_seq_ = entry.seq;
      return true;
    }
  }
  return false;
}

bool VideoEncoder::CanQueueSize(int width, int height) {
  return EvaluateDecodedSize(width, height, false);
}

bool VideoEncoder::AcceptDecodedSize(int width, int height) {
  return EvaluateDecodedSize(width, height, true);
}

bool VideoEncoder::HasEncodedSize(int width, int height) const {
  if (width <= 0 || height <= 0) return false;
  uint64_t packed = (static_cast<uint64_t>(static_cast<uint32_t>(width)) << 32) |
                    static_cast<uint32_t>(height);
  return last_emitted_size_.load() == packed;
}

void VideoEncoder::ReencodeLastFrame(int64_t pts_us) {
  force_keyframe_ = true;
  {
    std::lock_guard lock(slot_mutex_);
    slot_reencode_ = true;
    slot_pts_ = pts_us;
    ScheduleDrainLocked();
  }
}

void VideoEncoder::SetBitrate(int bits_per_second) {
  dispatch_async(EncoderQueue(queue_), ^{
    bitrate_ = bits_per_second;
    if (current_.session) {
      VTSessionSetProperty(current_.session, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef) @(bitrate_));
    }
  });
}

void VideoEncoder::OnEncodeFailed() {
  if (low_latency_active_.load()) {
    low_latency_failed_.store(true);
    if (repaint) repaint();
  }
}

// MARK: Encoder queue

CVPixelBufferRef VideoEncoder::DecodeImage(void* image_source, int width, int height) {
  if (!image_source || width <= 0 || height <= 0) return nullptr;
  CGImageRef image = CGImageSourceCreateImageAtIndex(static_cast<CGImageSourceRef>(image_source), 0, nullptr);
  if (!image) return nullptr;

  CVPixelBufferRef pixel_buffer = Acquire(pool_, pool_width_, pool_height_, width, height);
  if (!pixel_buffer) {
    CGImageRelease(image);
    return nullptr;
  }
  if (CVPixelBufferLockBaseAddress(pixel_buffer, 0) != kCVReturnSuccess) {
    CVPixelBufferRelease(pixel_buffer);
    CGImageRelease(image);
    return nullptr;
  }

  void* base = CVPixelBufferGetBaseAddress(pixel_buffer);
  size_t bytes_per_row = CVPixelBufferGetBytesPerRow(pixel_buffer);
  static CGColorSpaceRef shared_srgb = []() -> CGColorSpaceRef {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    return cs ? cs : CGColorSpaceCreateDeviceRGB();
  }();
  uint32_t bitmap_info = static_cast<uint32_t>(kCGBitmapByteOrder32Little) |
                           static_cast<uint32_t>(kCGImageAlphaPremultipliedFirst);
  CGContextRef ctx = CGBitmapContextCreate(base, static_cast<size_t>(width), static_cast<size_t>(height), 8,
                                           bytes_per_row, shared_srgb, bitmap_info);
  if (!ctx) {
    CVPixelBufferUnlockBaseAddress(pixel_buffer, 0);
    CVPixelBufferRelease(pixel_buffer);
    CGImageRelease(image);
    return nullptr;
  }

  CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
  CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), image);
  CGContextRelease(ctx);
  CVPixelBufferUnlockBaseAddress(pixel_buffer, 0);
  CGImageRelease(image);
  return pixel_buffer;
}

void VideoEncoder::Drain() {
  void* raw_source = nullptr;
  bool has_image = false;
  bool reencode = false;
  int64_t pts_us = 0;
  int width = 0;
  int height = 0;
  {
    std::lock_guard lock(slot_mutex_);
    if (slot_has_image_) {
      raw_source = slot_source_;
      slot_source_ = nullptr;
      slot_has_image_ = false;
      has_image = true;
      width = slot_width_;
      height = slot_height_;
    }
    reencode = slot_reencode_;
    slot_reencode_ = false;
    pts_us = slot_pts_;
    drain_scheduled_ = false;
  }

  if (has_image && raw_source) {
    CVPixelBufferRef decoded = AcceptDecodedSize(width, height) ? DecodeImage(raw_source, width, height) : nullptr;
    CFRelease(static_cast<CGImageSourceRef>(raw_source));
    if (decoded) {
      if (last_view_) CVPixelBufferRelease(last_view_);
      last_view_ = decoded;
    } else if (!reencode) {
      return;
    } else if (last_view_) {
      int w = static_cast<int>(CVPixelBufferGetWidth(last_view_));
      int h = static_cast<int>(CVPixelBufferGetHeight(last_view_));
      if (!IsAllowedSize(w, h)) return;
    }
  } else if (!reencode) {
    return;
  }

  if (last_view_) {
    Encode(last_view_, pts_us);
  } else if (reencode && repaint) {
    repaint();
  }
}

VideoEncoder::Session VideoEncoder::CreateSession(int width, int height) {
  Session created;
  if (width <= 0 || height <= 0) return created;
  void* refcon = reinterpret_cast<void*>(static_cast<uintptr_t>(callback_id_));
  OSStatus status = -1;
  if (width <= 4096 && !low_latency_failed_.load()) {
    NSDictionary* specification = @{(id)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES};
    status = VTCompressionSessionCreate(kCFAllocatorDefault, width, height, kCMVideoCodecType_H264,
                                        (__bridge CFDictionaryRef)specification, nullptr, nullptr, OnEncoded,
                                        refcon, &created.session);
    created.low_latency = status == noErr;
  }
  if (status != noErr) {
    // Low-latency rate control is unavailable for this size; fall back to the default.
    created.session = nullptr;
    created.low_latency = false;
    status = VTCompressionSessionCreate(kCFAllocatorDefault, width, height, kCMVideoCodecType_H264, nullptr, nullptr,
                                        nullptr, OnEncoded, refcon, &created.session);
  }
  if (status != noErr) return Session();
  VTCompressionSessionRef session = created.session;
  VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
  VTSessionSetProperty(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
  VTSessionSetProperty(session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel);
  VTSessionSetProperty(session, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef) @(bitrate_));
  VTSessionSetProperty(session, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef) @60);
  VTSessionSetProperty(session, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (__bridge CFTypeRef) @10);
  VTCompressionSessionPrepareToEncodeFrames(session);
  created.width = width;
  created.height = height;
  return created;
}

void VideoEncoder::EnsureSession(int width, int height) {
  if (width <= 0 || height <= 0) return;
  bool fallback = low_latency_failed_.load();
  if (current_.session && current_.width == width && current_.height == height && !(fallback && current_.low_latency)) {
    return;
  }
  if (current_.session && !(fallback && current_.low_latency)) {
    // Flush any in-flight frame for the previous size before replacing the session
    // so rapid drags do not cancel keyframes mid-encode.
    VTCompressionSessionCompleteFrames(current_.session, kCMTimeInvalid);
  }
  DestroySession();
  current_ = CreateSession(width, height);
  if (!current_.session) return;
  low_latency_active_.store(current_.low_latency);
  if (!current_.low_latency) low_latency_failed_.store(false);
  force_keyframe_ = true;
}

void VideoEncoder::Release(Session& session) {
  if (session.session) {
    VTCompressionSessionInvalidate(session.session);
    CFRelease(session.session);
  }
  session = Session();
}

void VideoEncoder::DestroySession() {
  if (callback_context_) {
    callback_context_->generation.fetch_add(1);
  }
  Release(current_);
  low_latency_active_.store(false);
}

void VideoEncoder::Encode(CVPixelBufferRef frame, int64_t pts_us) {
  if (!frame) return;
  int width = static_cast<int>(CVPixelBufferGetWidth(frame));
  int height = static_cast<int>(CVPixelBufferGetHeight(frame));
  EnsureSession(width, height);
  if (!current_.session) return;

  bool was_forced = force_keyframe_.exchange(false);
  NSDictionary* options = was_forced ? @{(id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
  uint64_t frame_gen = callback_context_ ? callback_context_->generation.load() : 0;
  OSStatus status = VTCompressionSessionEncodeFrame(current_.session, frame, CMTimeMake(pts_us, 1000000), kCMTimeInvalid,
                                                    (__bridge CFDictionaryRef)options,
                                                    reinterpret_cast<void*>(static_cast<uintptr_t>(frame_gen)), nullptr);
  if (status != noErr) {
    if (current_.low_latency) {
      low_latency_failed_.store(true);
      EnsureSession(width, height);
      if (current_.session) {
        force_keyframe_.store(false);
        NSDictionary* retry_options = @{(id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES};
        uint64_t retry_gen = callback_context_ ? callback_context_->generation.load() : 0;
        OSStatus retry_status = VTCompressionSessionEncodeFrame(
            current_.session, frame, CMTimeMake(pts_us, 1000000), kCMTimeInvalid,
            (__bridge CFDictionaryRef)retry_options,
            reinterpret_cast<void*>(static_cast<uintptr_t>(retry_gen)), nullptr);
        if (retry_status != noErr) {
          force_keyframe_ = true;
        }
      } else {
        force_keyframe_ = true;
      }
    } else if (was_forced) {
      force_keyframe_ = true;
    }
  }
}

void VideoEncoder::Emit(CMSampleBufferRef sample) {
  if (!sample) return;
  CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
  bool keyframe = true;
  if (attachments && CFArrayGetCount(attachments) > 0) {
    CFDictionaryRef first = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(attachments, 0));
    if (first) {
      CFBooleanRef not_sync = static_cast<CFBooleanRef>(CFDictionaryGetValue(first, kCMSampleAttachmentKey_NotSync));
      keyframe = !(not_sync && CFBooleanGetValue(not_sync));
    }
  }
  CMVideoFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
  if (!format) return;
  CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format);
  if (dimensions.width <= 0 || dimensions.height <= 0) return;
  int64_t pts_us = static_cast<int64_t>(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) * 1e6);

  auto header = [&](uint8_t flags) {
    std::string out;
    PutU32(out, static_cast<uint32_t>(page_));
    PutI64(out, pts_us);
    out.push_back(static_cast<char>(flags));
    PutU32(out, static_cast<uint32_t>(dimensions.width));
    PutU32(out, static_cast<uint32_t>(dimensions.height));
    return out;
  };

  if (keyframe) {
    const uint8_t* sps = nullptr;
    const uint8_t* pps = nullptr;
    size_t sps_size = 0, pps_size = 0, count = 0;
    int nal_length = 4;
    if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, &sps, &sps_size, &count, &nal_length) == noErr &&
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 1, &pps, &pps_size, &count, &nal_length) == noErr &&
        sps && pps && sps_size > 0 && pps_size > 0 &&
        sps_size <= std::numeric_limits<uint16_t>::max() &&
        pps_size <= std::numeric_limits<uint16_t>::max() &&
        (nal_length == 1 || nal_length == 2 || nal_length == 4)) {
      std::string config = header(kVideoConfig);
      config.push_back(static_cast<char>(nal_length));
      PutU16(config, static_cast<uint16_t>(sps_size));
      config.append(reinterpret_cast<const char*>(sps), sps_size);
      PutU16(config, static_cast<uint16_t>(pps_size));
      config.append(reinterpret_cast<const char*>(pps), pps_size);
      if (!Channel::Get().Send(kKernelVideo, config)) {
        force_keyframe_ = true;
        return;
      }
    }
  }

  CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
  if (!block) return;
  size_t length = CMBlockBufferGetDataLength(block);
  if (length == 0) return;
  std::string payload = header(keyframe ? kVideoKeyframe : 0);
  size_t offset = payload.size();
  payload.resize(offset + length);
  if (CMBlockBufferCopyDataBytes(block, 0, length, payload.data() + offset) != kCMBlockBufferNoErr) return;
  if (!Channel::Get().Send(kKernelVideo, payload, /*droppable=*/!keyframe)) {
    bool already_pending = force_keyframe_.exchange(true);
    if (!already_pending && !Channel::Get().IsBackpressured() && repaint) repaint();
    return;
  }
  uint64_t packed = (static_cast<uint64_t>(static_cast<uint32_t>(dimensions.width)) << 32) |
                    static_cast<uint32_t>(dimensions.height);
  last_emitted_size_.store(packed);
}

}  // namespace veil
