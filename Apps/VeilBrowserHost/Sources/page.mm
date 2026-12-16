#include "page.h"

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <time.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdlib>
#include <string_view>

#include "channel.h"
#include "include/base/cef_callback.h"
#include "include/cef_parser.h"
#include "include/wrapper/cef_closure_task.h"
#include "json.h"
#include "kernel.h"
#include "protocol.h"

@interface VeilDevToolsWindowDelegate : NSObject <NSWindowDelegate>
@property(nonatomic, assign) veil::Page* page;
@end

@implementation VeilDevToolsWindowDelegate

- (void)windowDidResize:(NSNotification*)notification {
  NSPanel* panel = (NSPanel*)notification.object;
  NSView* content = panel.contentView;
  for (NSView* subview in content.subviews) {
    subview.frame = content.bounds;
    subview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  }
}

- (void)windowWillClose:(NSNotification*)notification {
  (void)notification;
  if (_page) {
    veil::Page* page = _page;
    _page = nullptr;
    page->OnDevToolsWindowClosed();
  }
}

@end

namespace veil {

namespace {

class DevToolsClient : public CefClient {
 public:
  DevToolsClient() = default;

 private:
  IMPLEMENT_REFCOUNTING(DevToolsClient);
};

constexpr int kInternalDevToolsIdBase = 1000000000;
constexpr int kMaxInitialScreenshotRetries = 5;
constexpr int64_t kLayerFallbackMs = 5000;

std::string LowerAscii(std::string value) {
  std::transform(value.begin(), value.end(), value.begin(), [](unsigned char c) { return std::tolower(c); });
  return value;
}

bool IsHttpOrHttpsUrl(const std::string& url) {
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return false;
  std::string scheme = LowerAscii(CefString(&parts.scheme).ToString());
  return (scheme == "http" || scheme == "https") && parts.host.length > 0;
}

bool IsSubframeAllowedScheme(const std::string& url) {
  std::string lowered = LowerAscii(url);
  if (lowered == "about:blank" || lowered == "about:srcdoc") return true;
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return false;
  std::string scheme = LowerAscii(CefString(&parts.scheme).ToString());
  return scheme == "http" || scheme == "https" || scheme == "blob" || scheme == "data";
}

bool HasTopLevelMethod(std::string_view json, std::string_view expected_method) {
  auto skip_ws = [&](size_t& pos) {
    while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t' || json[pos] == '\r' || json[pos] == '\n')) {
      ++pos;
    }
  };
  auto read_string = [&](size_t& pos, std::string& out) -> bool {
    if (pos >= json.size() || json[pos] != '"') return false;
    ++pos;
    out.clear();
    while (pos < json.size()) {
      char c = json[pos++];
      if (c == '"') return true;
      if (c == '\\') {
        if (pos >= json.size()) return false;
        char esc = json[pos++];
        out.push_back(esc);
      } else {
        out.push_back(c);
      }
    }
    return false;
  };
  size_t pos = 0;
  skip_ws(pos);
  if (pos >= json.size() || json[pos] != '{') return false;
  ++pos;
  int depth = 1;
  bool expect_key = true;
  std::string token;
  while (pos < json.size() && depth > 0) {
    skip_ws(pos);
    if (pos >= json.size()) break;
    char c = json[pos];
    if (c == '"') {
      if (depth == 1 && expect_key) {
        if (!read_string(pos, token)) return false;
        skip_ws(pos);
        if (pos < json.size() && json[pos] == ':') {
          ++pos;
          skip_ws(pos);
          if (token == "method") {
            std::string val;
            return read_string(pos, val) && val == expected_method;
          }
          expect_key = false;
        }
      } else {
        if (!read_string(pos, token)) return false;
        expect_key = false;
      }
      continue;
    }
    ++pos;
    if (c == '{' || c == '[') {
      ++depth;
      expect_key = (c == '{');
    } else if (c == '}' || c == ']') {
      --depth;
      expect_key = false;
    } else if (c == ',') {
      expect_key = (depth == 1);
    } else if (c == ':') {
      expect_key = false;
    }
  }
  return false;
}

const char* CursorName(cef_cursor_type_t type) {
  switch (type) {
    case CT_CROSS: return "crosshair";
    case CT_HAND: return "pointer";
    case CT_IBEAM: return "text";
    case CT_VERTICALTEXT: return "verticalText";
    case CT_WAIT: return "wait";
    case CT_PROGRESS: return "progress";
    case CT_HELP: return "help";
    case CT_EASTRESIZE:
    case CT_WESTRESIZE:
    case CT_EASTWESTRESIZE:
    case CT_COLUMNRESIZE: return "ewResize";
    case CT_NORTHRESIZE:
    case CT_SOUTHRESIZE:
    case CT_NORTHSOUTHRESIZE:
    case CT_ROWRESIZE: return "nsResize";
    case CT_NORTHEASTRESIZE:
    case CT_SOUTHWESTRESIZE:
    case CT_NORTHEASTSOUTHWESTRESIZE: return "neswResize";
    case CT_NORTHWESTRESIZE:
    case CT_SOUTHEASTRESIZE:
    case CT_NORTHWESTSOUTHEASTRESIZE: return "nwseResize";
    case CT_MOVE: return "move";
    case CT_CELL: return "cell";
    case CT_CONTEXTMENU: return "contextMenu";
    case CT_ALIAS: return "alias";
    case CT_COPY: return "copy";
    case CT_NODROP:
    case CT_NOTALLOWED: return "notAllowed";
    case CT_NONE: return "none";
    case CT_ZOOMIN: return "zoomIn";
    case CT_ZOOMOUT: return "zoomOut";
    case CT_GRAB: return "grab";
    case CT_GRABBING: return "grabbing";
    default: return "default";
  }
}

std::vector<std::string> PermissionNames(uint32_t requested) {
  static const std::pair<uint32_t, const char*> kNames[] = {
      {CEF_PERMISSION_TYPE_AR_SESSION, "ar"},
      {CEF_PERMISSION_TYPE_CAMERA_PAN_TILT_ZOOM, "cameraPanTiltZoom"},
      {CEF_PERMISSION_TYPE_CAMERA_STREAM, "camera"},
      {CEF_PERMISSION_TYPE_CAPTURED_SURFACE_CONTROL, "capturedSurfaceControl"},
      {CEF_PERMISSION_TYPE_CLIPBOARD, "clipboard"},
      {CEF_PERMISSION_TYPE_TOP_LEVEL_STORAGE_ACCESS, "topLevelStorageAccess"},
      {CEF_PERMISSION_TYPE_DISK_QUOTA, "diskQuota"},
      {CEF_PERMISSION_TYPE_LOCAL_FONTS, "localFonts"},
      {CEF_PERMISSION_TYPE_GEOLOCATION, "geolocation"},
      {CEF_PERMISSION_TYPE_HAND_TRACKING, "handTracking"},
      {CEF_PERMISSION_TYPE_IDENTITY_PROVIDER, "identityProvider"},
      {CEF_PERMISSION_TYPE_IDLE_DETECTION, "idleDetection"},
      {CEF_PERMISSION_TYPE_MIC_STREAM, "microphone"},
      {CEF_PERMISSION_TYPE_MIDI_SYSEX, "midi"},
      {CEF_PERMISSION_TYPE_MULTIPLE_DOWNLOADS, "multipleDownloads"},
      {CEF_PERMISSION_TYPE_NOTIFICATIONS, "notifications"},
      {CEF_PERMISSION_TYPE_KEYBOARD_LOCK, "keyboardLock"},
      {CEF_PERMISSION_TYPE_POINTER_LOCK, "pointerLock"},
      {CEF_PERMISSION_TYPE_PROTECTED_MEDIA_IDENTIFIER, "protectedMediaIdentifier"},
      {CEF_PERMISSION_TYPE_REGISTER_PROTOCOL_HANDLER, "protocolHandler"},
      {CEF_PERMISSION_TYPE_STORAGE_ACCESS, "storageAccess"},
      {CEF_PERMISSION_TYPE_VR_SESSION, "vr"},
      {CEF_PERMISSION_TYPE_WEB_APP_INSTALLATION, "webAppInstallation"},
      {CEF_PERMISSION_TYPE_WINDOW_MANAGEMENT, "windowManagement"},
      {CEF_PERMISSION_TYPE_FILE_SYSTEM_ACCESS, "fileSystemAccess"},
      {CEF_PERMISSION_TYPE_LOCAL_NETWORK_ACCESS_DEPRECATED, "localNetworkAccess"},
      {CEF_PERMISSION_TYPE_LOCAL_NETWORK, "localNetwork"},
      {CEF_PERMISSION_TYPE_LOOPBACK_NETWORK, "loopbackNetwork"},
      {CEF_PERMISSION_TYPE_SENSORS, "sensors"},
  };
  std::vector<std::string> names;
  for (const auto& entry : kNames) {
    if (requested & entry.first) names.push_back(entry.second);
  }
  if (names.empty()) names.push_back("other");
  return names;
}

std::vector<std::string> MediaNames(uint32_t requested) {
  std::vector<std::string> names;
  if (requested & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) names.push_back("camera");
  if (requested & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) names.push_back("microphone");
  if (requested & (CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE | CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE)) {
    names.push_back("screenCapture");
  }
  if (names.empty()) names.push_back("other");
  return names;
}

// "report.pdf" -> "report (1).pdf" until the name is free in `directory`.
std::string UniquePath(const std::string& directory, std::string name) {
  for (char& c : name) {
    if (c == '/' || c == ':') c = '_';
  }
  NSString* folder = [[NSString alloc] initWithBytes:directory.data() length:directory.size() encoding:NSUTF8StringEncoding];
  if (!folder) return {};
  [[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
  NSString* base = [[NSString alloc] initWithBytes:name.data() length:name.size() encoding:NSUTF8StringEncoding];
  if (!base || base.length == 0 || [base isEqualToString:@"."] || [base isEqualToString:@".."]) {
    base = @"download";
  }
  NSString* stem = [base stringByDeletingPathExtension];
  NSString* extension = [base pathExtension];
  NSString* candidate = [folder stringByAppendingPathComponent:base];
  for (int i = 1; [[NSFileManager defaultManager] fileExistsAtPath:candidate] && i < 1000; ++i) {
    NSString* numbered = [NSString stringWithFormat:@"%@ (%d)", stem, i];
    if (extension.length > 0) numbered = [numbered stringByAppendingPathExtension:extension];
    candidate = [folder stringByAppendingPathComponent:numbered];
  }
  if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
    NSString* suffix = [[[NSUUID UUID] UUIDString] substringToIndex:8];
    NSString* fallbackName = [NSString stringWithFormat:@"%@ (%@)", stem, suffix];
    if (extension.length > 0) fallbackName = [fallbackName stringByAppendingPathExtension:extension];
    candidate = [folder stringByAppendingPathComponent:fallbackName];
  }
  const char* utf8 = candidate.UTF8String;
  return utf8 ? std::string(utf8) : std::string();
}

int ClampCoord(double value) {
  if (!std::isfinite(value)) return 0;
  double clamped = std::clamp(value, -1000000.0, 1000000.0);
  return static_cast<int>(std::llround(clamped));
}

void InvalidatePage(int page_id) {
  if (CefRefPtr<Page> target = Kernel::Get().Find(page_id)) target->Invalidate();
}

bool ExtractIntField(std::string_view raw, std::string_view key, int& out) {
  size_t pos = raw.find(key);
  if (pos == std::string_view::npos) return false;
  pos += key.size();
  while (pos < raw.size() && (raw[pos] == ' ' || raw[pos] == '\t' || raw[pos] == '\r' || raw[pos] == '\n')) ++pos;
  if (pos >= raw.size() || raw[pos] != ':') return false;
  ++pos;
  while (pos < raw.size() && (raw[pos] == ' ' || raw[pos] == '\t' || raw[pos] == '\r' || raw[pos] == '\n')) ++pos;
  if (pos >= raw.size()) return false;
  bool neg = false;
  if (raw[pos] == '-') {
    neg = true;
    ++pos;
  }
  if (pos >= raw.size() || raw[pos] < '0' || raw[pos] > '9') return false;
  int64_t val = 0;
  while (pos < raw.size() && raw[pos] >= '0' && raw[pos] <= '9') {
    val = val * 10 + (raw[pos] - '0');
    ++pos;
  }
  out = static_cast<int>(neg ? -val : val);
  return true;
}

bool ExtractDoubleField(std::string_view raw, std::string_view key, double& out) {
  size_t pos = raw.find(key);
  if (pos == std::string_view::npos) return false;
  pos += key.size();
  while (pos < raw.size() && (raw[pos] == ' ' || raw[pos] == '\t' || raw[pos] == '\r' || raw[pos] == '\n')) ++pos;
  if (pos >= raw.size() || raw[pos] != ':') return false;
  ++pos;
  while (pos < raw.size() && (raw[pos] == ' ' || raw[pos] == '\t' || raw[pos] == '\r' || raw[pos] == '\n')) ++pos;
  if (pos >= raw.size()) return false;
  size_t end = pos;
  if (raw[end] == '-') ++end;
  bool has_digit = false;
  while (end < raw.size() && raw[end] >= '0' && raw[end] <= '9') {
    has_digit = true;
    ++end;
  }
  if (!has_digit) return false;
  if (end < raw.size() && raw[end] == '.') {
    ++end;
    while (end < raw.size() && raw[end] >= '0' && raw[end] <= '9') ++end;
  }
  std::string buf(raw.substr(pos, end - pos));
  char* parsed_end = nullptr;
  double val = std::strtod(buf.c_str(), &parsed_end);
  if (parsed_end == buf.c_str() || !std::isfinite(val)) return false;
  out = val;
  return true;
}

bool ExtractStringField(std::string_view raw, std::string_view key, std::string& out) {
  size_t pos = raw.find(key);
  if (pos == std::string_view::npos) return false;
  pos += key.size();
  while (pos < raw.size() && (raw[pos] == ' ' || raw[pos] == '\t' || raw[pos] == '\r' || raw[pos] == '\n')) ++pos;
  if (pos >= raw.size() || raw[pos] != ':') return false;
  ++pos;
  while (pos < raw.size() && (raw[pos] == ' ' || raw[pos] == '\t' || raw[pos] == '\r' || raw[pos] == '\n')) ++pos;
  if (pos >= raw.size() || raw[pos] != '"') return false;
  ++pos;
  size_t end = raw.find('"', pos);
  if (end == std::string_view::npos) return false;
  out.assign(raw.substr(pos, end - pos));
  return true;
}

}  // namespace

Page::Page(const Options& options) : options_(options) {}

Page::~Page() = default;

int64_t Page::Now() { return static_cast<int64_t>(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000); }

CefRefPtr<CefDictionaryValue> Page::Event(const char* name) {
  CefRefPtr<CefDictionaryValue> event = Kernel::Event(name);
  event->SetInt("page", options_.page);
  return event;
}

void Page::Emit(CefRefPtr<CefDictionaryValue> event) { Kernel::Emit(event); }

void Page::PrepareWindow(CefWindowInfo& window_info) {
  window_host_ = std::make_unique<PageWindowHost>();
  CefRefPtr<Page> self(this);
  window_host_->on_context_changed = [self](uint32_t context_id) { self->OnContextChanged(context_id); };
  window_host_->PrepareWindow(window_info, options_.width, options_.height, options_.scale);
  double eff = window_host_->effective_scale();
  if (eff <= 0) eff = 1.0;
  target_pixel_width_ = static_cast<int>(std::lround(std::max(1, options_.width) * eff));
  target_pixel_height_ = static_cast<int>(std::lround(std::max(1, options_.height) * eff));
}

void Page::AllowTargetSizes() {
  if (!encoder_) return;
  int primary_w = target_pixel_width_;
  int primary_h = target_pixel_height_;
  int alt_w = 0;
  int alt_h = 0;
  double eff = window_host_ ? window_host_->effective_scale() : options_.scale;
  if (options_.scale > 0 && std::abs(options_.scale - eff) > 0.01) {
    alt_w = static_cast<int>(std::lround(std::max(1, options_.width) * options_.scale));
    alt_h = static_cast<int>(std::lround(std::max(1, options_.height) * options_.scale));
  }
  encoder_->AllowResizeGeneration(primary_w, primary_h, alt_w, alt_h);
}

void Page::EnsureInputFocus() {
  if (!browser_) return;
  visible_ = true;
  if (window_host_) window_host_->EnsureFocused();
  if (was_explicitly_unfocused_) {
    was_explicitly_unfocused_ = false;
    browser_->GetHost()->SetFocus(false);
  }
  browser_->GetHost()->SetFocus(true);
}

// MARK: Control

void Page::Close() {
  if (browser_) {
    browser_->GetHost()->CloseBrowser(true);
  } else if (window_host_) {
    window_host_->CloseWindow();
  }
}

void Page::Resize(int width, int height, double scale) {
  bool scale_changed = scale != options_.scale;
  options_.width = width;
  options_.height = height;
  options_.scale = scale;
  if (window_host_) {
    window_host_->Resize(width, height, scale);
  }
  double eff = window_host_ ? window_host_->effective_scale() : options_.scale;
  if (eff <= 0) eff = 1.0;
  int pixel_width = static_cast<int>(std::lround(std::max(1, width) * eff));
  int pixel_height = static_cast<int>(std::lround(std::max(1, height) * eff));
  bool size_changed = pixel_width != target_pixel_width_ || pixel_height != target_pixel_height_;
  target_pixel_width_ = pixel_width;
  target_pixel_height_ = pixel_height;
  if (encoder_) {
    AllowTargetSizes();
    if (size_changed) encoder_->ResetEncodedSize();
  }
  if (presenting_ && window_host_) {
    if (uint32_t cid = window_host_->context_id(); cid != 0) {
      // A same-size resize asks us to resync a viewer that missed the last
      // report. A static page may never change its context or size again.
      if (!size_changed) reported_context_ = -1;
      ReportLayer(cid, pixel_width, pixel_height, eff);
    }
  }
  if (browser_ && scale_changed) {
    browser_->GetHost()->NotifyScreenInfoChanged();
  }
  if (streaming_ && (size_changed || scale_changed || !encoder_ || !encoder_->HasEncodedSize(pixel_width, pixel_height))) {
    resize_capture_attempts_ = 0;
    if (!resize_timer_armed_) {
      resize_timer_armed_ = true;
      uint64_t gen = resize_screenshot_generation_;
      CefPostDelayedTask(TID_UI, base::BindOnce(&Page::OnResizeCaptureTimer, CefRefPtr<Page>(this), gen), 4);
    }
  }
}

void Page::CheckInitialScreenshot(uint64_t generation) {
  if (generation != initial_screenshot_generation_ || !streaming_ || !browser_ || has_stream_frame_) return;
  CaptureScreenshot();
}

void Page::OnResizeCaptureTimer(uint64_t generation) {
  if (generation != resize_screenshot_generation_) return;
  resize_timer_armed_ = false;
  if (!streaming_ || !browser_ || !encoder_) return;
  if (encoder_->HasEncodedSize(target_pixel_width_, target_pixel_height_)) return;
  CaptureScreenshot();
  if (resize_capture_attempts_ < 30) {
    ++resize_capture_attempts_;
    resize_timer_armed_ = true;
    CefPostDelayedTask(TID_UI, base::BindOnce(&Page::OnResizeCaptureTimer, CefRefPtr<Page>(this), generation), 16);
  }
}

void Page::SetVisible(bool visible) {
  visible_ = visible;
  if (visible) {
    EnsureInputFocus();
    return;
  }
  was_explicitly_unfocused_ = true;
  if (window_host_) {
    window_host_->SetVisible(false);
    window_host_->SetFocused(false);
  }
  if (browser_) browser_->GetHost()->SetFocus(false);
}

void Page::SetAudioMuted(bool muted) {
  audio_muted_ = muted;
  if (browser_) browser_->GetHost()->SetAudioMuted(muted);
}

int Page::SendInternalDevTools(const char* method, CefRefPtr<CefDictionaryValue> params) {
  if (!browser_) return 0;
  int id = next_internal_cdp_id_++;
  if (next_internal_cdp_id_ < kInternalDevToolsIdBase) next_internal_cdp_id_ = kInternalDevToolsIdBase;
  CefRefPtr<CefDictionaryValue> msg = CefDictionaryValue::Create();
  msg->SetInt("id", id);
  msg->SetString("method", method);
  if (params) msg->SetDictionary("params", params);
  std::string json = WriteObject(msg);
  internal_cdp_ids_.insert(id);
  browser_->GetHost()->SendDevToolsMessage(json.data(), json.size());
  return id;
}

void Page::StartScreencast() {
  if (!browser_ || screencast_started_) return;
  screencast_started_ = true;
  has_stream_frame_ = false;
  last_stream_frame_us_ = 0;
  initial_screenshot_retries_ = 0;
  SendInternalDevTools("Page.enable", nullptr);
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetString("format", "jpeg");
  params->SetInt("quality", 60);
  params->SetInt("everyNthFrame", 1);
  SendInternalDevTools("Page.startScreencast", params);
  uint64_t gen = ++initial_screenshot_generation_;
  CefPostDelayedTask(TID_UI, base::BindOnce(&Page::CheckInitialScreenshot, CefRefPtr<Page>(this), gen), 15);
}

void Page::StopScreencast() {
  ++initial_screenshot_generation_;
  ++resize_screenshot_generation_;
  resize_timer_armed_ = false;
  resize_capture_attempts_ = 0;
  ++ack_generation_;
  ack_scheduled_ = false;
  pending_ack_session_ = -1;
  screenshot_cdp_ids_.clear();
  if (browser_ && screencast_started_) {
    SendInternalDevTools("Page.stopScreencast", nullptr);
  }
  screencast_started_ = false;
  has_stream_frame_ = false;
  last_stream_frame_us_ = 0;
  initial_screenshot_retries_ = 0;
}

void Page::CaptureScreenshot() {
  if (!browser_ || !streaming_) return;
  if (!screenshot_cdp_ids_.empty()) return;
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetString("format", "jpeg");
  params->SetInt("quality", 60);
  params->SetBool("optimizeForSpeed", true);
  int id = SendInternalDevTools("Page.captureScreenshot", params);
  if (id > 0) screenshot_cdp_ids_.insert(id);
}

void Page::AckScreencast(int session_id) {
  if (!browser_ || !screencast_started_) return;
  // Ack slightly early so the next vsync-aligned frame lands on the target rate (120 Hz displays would otherwise double it).
  int64_t min_interval_us = std::max<int64_t>(0, 1000000LL / std::max(1, stream_fps_) - 1000);
  int64_t now = Now();
  if (min_interval_us <= 0 || last_ack_us_ == 0 || now - last_ack_us_ >= min_interval_us) {
    last_ack_us_ = now;
    pending_ack_session_ = -1;
    CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
    params->SetInt("sessionId", session_id);
    SendInternalDevTools("Page.screencastFrameAck", params);
    return;
  }
  pending_ack_session_ = session_id;
  if (!ack_scheduled_) {
    ack_scheduled_ = true;
    int64_t delay_ms = std::max<int64_t>(1, (min_interval_us - (now - last_ack_us_) + 999) / 1000);
    uint64_t gen = ++ack_generation_;
    CefPostDelayedTask(TID_UI, base::BindOnce(&Page::FlushPendingAck, CefRefPtr<Page>(this), gen), delay_ms);
  }
}

void Page::FlushPendingAck(uint64_t generation) {
  if (generation != ack_generation_) return;
  ack_scheduled_ = false;
  if (!browser_ || !screencast_started_ || pending_ack_session_ < 0) return;
  int session_id = pending_ack_session_;
  pending_ack_session_ = -1;
  last_ack_us_ = Now();
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetInt("sessionId", session_id);
  SendInternalDevTools("Page.screencastFrameAck", params);
}

void Page::SetStreaming(bool on, int fps, int bitrate, bool keyframe) {
  if (!on) {
    streaming_ = false;
    StopScreencast();
    encoder_.reset();
    return;
  }
  if (!encoder_) {
    encoder_ = std::make_unique<VideoEncoder>(options_.page);
    int page_id = options_.page;
    encoder_->repaint = [page_id] { CefPostTask(TID_UI, base::BindOnce(&InvalidatePage, page_id)); };
    AllowTargetSizes();
    keyframe = true;
  }
  if (bitrate > 0) encoder_->SetBitrate(bitrate);
  if (fps > 0) stream_fps_ = std::clamp(fps, 1, 60);
  bool was_streaming = streaming_;
  streaming_ = true;
  if (!was_streaming) {
    StartScreencast();
  } else if (keyframe) {
    if (has_stream_frame_) {
      encoder_->ReencodeLastFrame(Now());
    } else {
      CaptureScreenshot();
    }
  }
}

void Page::SetPresenting(bool on) {
  presenting_ = on;
  if (window_host_) window_host_->SetPresenting(on);
  if (!on) {
    ++present_generation_;
    reported_context_ = -1;
    return;
  }
  reported_context_ = -1;
  double eff = window_host_ ? window_host_->effective_scale() : options_.scale;
  if (eff <= 0) eff = 1.0;
  int pixel_width = static_cast<int>(std::lround(std::max(1, options_.width) * eff));
  int pixel_height = static_cast<int>(std::lround(std::max(1, options_.height) * eff));
  if (!PageWindowHost::Supported() || !window_host_) {
    ReportLayer(0, pixel_width, pixel_height, eff);
    return;
  }
  if (uint32_t cid = window_host_->context_id(); cid != 0) {
    ++present_generation_;
    ReportLayer(cid, pixel_width, pixel_height, eff);
    return;
  }
  uint64_t gen = ++present_generation_;
  CefPostDelayedTask(TID_UI, base::BindOnce(&Page::CheckLayerFallback, CefRefPtr<Page>(this), gen), kLayerFallbackMs);
}

void Page::CheckLayerFallback(uint64_t generation) {
  if (generation != present_generation_ || !presenting_) return;
  uint32_t cid = window_host_ ? window_host_->context_id() : 0;
  if (cid != 0) return;
  double eff = window_host_ ? window_host_->effective_scale() : options_.scale;
  if (eff <= 0) eff = 1.0;
  int pixel_width = static_cast<int>(std::lround(std::max(1, options_.width) * eff));
  int pixel_height = static_cast<int>(std::lround(std::max(1, options_.height) * eff));
  ReportLayer(0, pixel_width, pixel_height, eff);
}

void Page::OnContextChanged(uint32_t context_id) {
  if (!presenting_) return;
  if (context_id == 0) {
    // A navigation can briefly detach Chromium's layer. The first valid
    // context cancelled the startup timeout, so arm a new one on loss.
    const auto generation = ++present_generation_;
    CefPostDelayedTask(TID_UI, base::BindOnce(&Page::CheckLayerFallback,
                                            CefRefPtr<Page>(this), generation),
                       250);
    return;
  }
  ++present_generation_;
  double eff = window_host_ ? window_host_->effective_scale() : options_.scale;
  if (eff <= 0) eff = 1.0;
  int pixel_width = static_cast<int>(std::lround(std::max(1, options_.width) * eff));
  int pixel_height = static_cast<int>(std::lround(std::max(1, options_.height) * eff));
  ReportLayer(context_id, pixel_width, pixel_height, eff);
}

void Page::ReportLayer(uint32_t context, int pixel_width, int pixel_height, double scale) {
  if (reported_context_ == static_cast<int64_t>(context) && reported_width_ == pixel_width &&
      reported_height_ == pixel_height && reported_scale_ == scale) {
    return;
  }
  reported_context_ = context;
  reported_width_ = pixel_width;
  reported_height_ = pixel_height;
  reported_scale_ = scale;
  CefRefPtr<CefDictionaryValue> event = Event("layer");
  event->SetDouble("context", static_cast<double>(context));
  event->SetInt("width", pixel_width);
  event->SetInt("height", pixel_height);
  event->SetDouble("scale", scale);
  Emit(event);
}

void Page::Invalidate() {
  if (!streaming_) return;
  if (has_stream_frame_ && Now() - last_stream_frame_us_ < 150000 && encoder_ &&
      (target_pixel_width_ <= 0 || encoder_->HasEncodedSize(target_pixel_width_, target_pixel_height_))) {
    encoder_->ReencodeLastFrame(Now());
    return;
  }
  CaptureScreenshot();
}

void Page::Navigate(const std::string& url) {
  if (browser_) {
    if (auto frame = browser_->GetMainFrame()) frame->LoadURL(url);
  }
}

void Page::Back() {
  if (browser_) browser_->GoBack();
}

void Page::Forward() {
  if (browser_) browser_->GoForward();
}

void Page::Reload(bool ignore_cache) {
  if (!browser_) return;
  if (ignore_cache) {
    browser_->ReloadIgnoreCache();
  } else {
    browser_->Reload();
  }
}

void Page::Stop() {
  if (browser_) browser_->StopLoad();
}

void Page::Zoom(double level) {
  if (browser_) browser_->GetHost()->SetZoomLevel(level);
}

void Page::Find(const std::string& text, bool forward, bool match_case, bool next) {
  if (browser_) browser_->GetHost()->Find(text, forward, match_case, next);
}

void Page::StopFind(bool clear) {
  if (browser_) browser_->GetHost()->StopFinding(clear);
}

void Page::Mouse(CefRefPtr<CefDictionaryValue> message) {
  if (!browser_) return;
  CefMouseEvent event;
  event.x = ClampCoord(GetDouble(message, "x"));
  event.y = ClampCoord(GetDouble(message, "y"));
  event.modifiers = static_cast<uint32_t>(GetInt(message, "modifiers"));
  std::string kind = GetString(message, "kind");
  CefRefPtr<CefBrowserHost> host = browser_->GetHost();
  if (kind == "move" || kind == "leave") {
    host->SendMouseMoveEvent(event, kind == "leave");
  } else if (kind == "down" || kind == "up") {
    if (kind == "down") {
      EnsureInputFocus();
    }
    int button = GetInt(message, "button");
    cef_mouse_button_type_t type = button == 1 ? MBT_MIDDLE : (button == 2 ? MBT_RIGHT : MBT_LEFT);
    host->SendMouseClickEvent(event, type, kind == "up", std::max(1, GetInt(message, "clicks", 1)));
  } else if (kind == "wheel") {
    host->SendMouseWheelEvent(event, ClampCoord(GetDouble(message, "dx")), ClampCoord(GetDouble(message, "dy")));
  }
}

void Page::Key(CefRefPtr<CefDictionaryValue> message) {
  if (!browser_) return;
  CefKeyEvent event;
  std::string kind = GetString(message, "kind");
  if (kind != "up") EnsureInputFocus();
  event.type = kind == "up" ? KEYEVENT_KEYUP : (kind == "char" ? KEYEVENT_CHAR : (kind == "down" ? KEYEVENT_KEYDOWN : KEYEVENT_RAWKEYDOWN));
  event.windows_key_code = GetInt(message, "windowsKeyCode");
  event.native_key_code = GetInt(message, "nativeKeyCode");
  event.modifiers = static_cast<uint32_t>(GetInt(message, "modifiers"));
  event.is_system_key = GetBool(message, "systemKey") ? 1 : 0;
  event.character = static_cast<char16_t>(GetInt(message, "character"));
  event.unmodified_character = static_cast<char16_t>(GetInt(message, "unmodifiedCharacter", GetInt(message, "character")));
  browser_->GetHost()->SendKeyEvent(event);
}

void Page::Text(const std::string& text) {
  if (!browser_ || text.empty()) return;
  EnsureInputFocus();
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetString("text", text);
  SendInternalDevTools("Input.insertText", params);
}

void Page::Focus(bool focused) {
  if (focused) {
    EnsureInputFocus();
    return;
  }
  was_explicitly_unfocused_ = true;
  if (window_host_) window_host_->SetFocused(false);
  if (browser_) browser_->GetHost()->SetFocus(false);
}

void Page::AnswerDialog(int id, bool accept, const std::string& text) {
  auto it = dialogs_.find(id);
  if (it == dialogs_.end()) return;
  CefRefPtr<CefJSDialogCallback> callback = it->second;
  dialogs_.erase(it);
  callback->Continue(accept, text);
  CefRefPtr<CefDictionaryValue> event = Event("dialogClosed");
  event->SetInt("id", id);
  Emit(event);
}

void Page::AnswerPermission(int id, bool accept) {
  auto it = prompts_.find(id);
  if (it == prompts_.end()) return;
  Prompt prompt = it->second;
  prompts_.erase(it);
  if (prompt.prompt) {
    prompt.prompt->Continue(accept ? CEF_PERMISSION_RESULT_ACCEPT : CEF_PERMISSION_RESULT_DENY);
  } else if (prompt.media) {
    if (accept) {
      prompt.media->Continue(prompt.requested);
    } else {
      prompt.media->Cancel();
    }
  }
}

void Page::SetPolicy(bool allow_all, std::vector<std::string> hosts, std::vector<std::string> denied_hosts) {
  policy_.Set(allow_all, std::move(hosts), std::move(denied_hosts));
}

void Page::SendDevTools(const std::string& json) {
  if (!browser_) {
    pending_devtools_.push_back(json);
    return;
  }
  browser_->GetHost()->SendDevToolsMessage(json.data(), json.size());
}

void Page::ShowDevTools(bool open) {
  if (!browser_) return;
  if (!open) {
    CloseDevToolsWindow();
    return;
  }
  if (devtools_window_ != nullptr) {
    NSPanel* existing = (__bridge NSPanel*)devtools_window_;
    if (browser_->GetHost()->HasDevTools()) {
      [existing makeKeyAndOrderFront:nil];
      [existing orderFrontRegardless];
      return;
    }
    CloseDevToolsWindow();
  }

  NSPanel* panel = [[NSPanel alloc]
      initWithContentRect:NSMakeRect(160, 120, 1040, 740)
                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                          NSWindowStyleMaskResizable
                  backing:NSBackingStoreBuffered
                    defer:NO];
  panel.releasedWhenClosed = NO;
  panel.hidesOnDeactivate = NO;
  panel.title = @"Veil DevTools";
  panel.minSize = NSMakeSize(520, 360);
  panel.contentView.autoresizesSubviews = YES;

  VeilDevToolsWindowDelegate* delegate = [[VeilDevToolsWindowDelegate alloc] init];
  delegate.page = this;
  panel.delegate = delegate;

  devtools_window_ = (__bridge_retained void*)panel;
  devtools_delegate_ = (__bridge_retained void*)delegate;

  CefWindowInfo window_info;
  window_info.SetAsChild(CAST_NSVIEW_TO_CEF_WINDOW_HANDLE(panel.contentView), CefRect(0, 0, 1040, 740));
  CefBrowserSettings settings;
  browser_->GetHost()->ShowDevTools(window_info, new DevToolsClient(), settings, CefPoint());

  NSView* content = panel.contentView;
  for (NSView* subview in content.subviews) {
    subview.frame = content.bounds;
    subview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  }
  [panel makeKeyAndOrderFront:nil];
  [panel orderFrontRegardless];
}

void Page::CloseDevToolsWindow() {
  if (devtools_delegate_ != nullptr) {
    VeilDevToolsWindowDelegate* delegate = (__bridge_transfer VeilDevToolsWindowDelegate*)devtools_delegate_;
    devtools_delegate_ = nullptr;
    delegate.page = nullptr;
  }
  NSPanel* panel = nil;
  if (devtools_window_ != nullptr) {
    panel = (__bridge_transfer NSPanel*)devtools_window_;
    devtools_window_ = nullptr;
    panel.delegate = nil;
  }
  if (browser_ && browser_->GetHost()->HasDevTools()) {
    browser_->GetHost()->CloseDevTools();
  }
  if (panel != nil) {
    [panel orderOut:nil];
    [panel close];
  }
}

void Page::OnDevToolsWindowClosed() {
  if (devtools_delegate_ != nullptr) {
    VeilDevToolsWindowDelegate* delegate = (__bridge_transfer VeilDevToolsWindowDelegate*)devtools_delegate_;
    devtools_delegate_ = nullptr;
    delegate.page = nullptr;
  }
  if (devtools_window_ != nullptr) {
    NSPanel* panel = (__bridge_transfer NSPanel*)devtools_window_;
    devtools_window_ = nullptr;
    panel.delegate = nil;
  }
  if (browser_ && browser_->GetHost()->HasDevTools()) {
    browser_->GetHost()->CloseDevTools();
  }
}

// MARK: Life span

bool Page::OnBeforePopup(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int popup_id,
                         const CefString& target_url, const CefString& target_frame_name,
                         WindowOpenDisposition target_disposition, bool user_gesture, const CefPopupFeatures& features,
                         CefWindowInfo& window_info, CefRefPtr<CefClient>& client, CefBrowserSettings& settings,
                         CefRefPtr<CefDictionaryValue>& extra_info, bool* no_javascript_access) {
  if (!user_gesture) return true;
  std::string url = target_url.ToString();
  if (!policy_.Allows(url)) {
    if (IsHttpOrHttpsUrl(url)) {
      CefRefPtr<CefDictionaryValue> event = Event("navigationBlocked");
      event->SetString("url", url);
      event->SetBool("popup", true);
      Emit(event);
    }
    return true;
  }
  if (!Kernel::Get().CanOpenPopup(options_.profile)) return true;
  Options options = options_;
  options.page = Kernel::Get().NextKernelPage();
  options.opener = options_.page;
  options.initial_url = url;
  CefRefPtr<Page> popup = new Page(options);
  popup->InheritPolicy(policy_);
  Kernel::Get().Creating(popup);
  popups_[popup_id] = options.page;
  popup->PrepareWindow(window_info);
  settings.background_color = CefColorSetARGB(255, 255, 255, 255);
  client = popup;
  return false;
}

void Page::OnBeforePopupAborted(CefRefPtr<CefBrowser> browser, int popup_id) {
  auto it = popups_.find(popup_id);
  if (it == popups_.end()) return;
  if (CefRefPtr<Page> pending = Kernel::Get().Find(it->second)) {
    pending->DetachForShutdown();
  }
  Kernel::Get().Detached(it->second);
  popups_.erase(it);
}

void Page::ClearPopup(int page_id) {
  for (auto it = popups_.begin(); it != popups_.end(); ++it) {
    if (it->second == page_id) {
      popups_.erase(it);
      return;
    }
  }
}

void Page::DetachForShutdown() {
  CloseDevToolsWindow();
  ++present_generation_;
  ++initial_screenshot_generation_;
  ++resize_screenshot_generation_;
  resize_timer_armed_ = false;
  resize_capture_attempts_ = 0;
  was_explicitly_unfocused_ = false;
  ++ack_generation_;
  ack_scheduled_ = false;
  pending_ack_session_ = -1;
  screencast_started_ = false;
  streaming_ = false;
  presenting_ = false;
  initial_screenshot_retries_ = 0;
  internal_cdp_ids_.clear();
  screenshot_cdp_ids_.clear();
  dialogs_.clear();
  prompts_.clear();
  popups_.clear();
  encoder_.reset();
  if (window_host_) {
    window_host_->CloseWindow();
    window_host_.reset();
  }
  devtools_ = nullptr;
  browser_ = nullptr;
}

void Page::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
  browser_ = browser;
  devtools_ = browser->GetHost()->AddDevToolsMessageObserver(this);
  if (window_host_) {
    window_host_->AttachBrowserView(CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(browser->GetHost()->GetWindowHandle()));
  }
  if (visible_) {
    EnsureInputFocus();
  } else {
    if (window_host_) {
      window_host_->SetVisible(false);
      window_host_->SetFocused(false);
    }
    browser->GetHost()->SetFocus(false);
  }
  browser->GetHost()->SetAudioMuted(audio_muted_);
  if (options_.opener != 0) {
    if (auto opener = Kernel::Get().Find(options_.opener)) opener->ClearPopup(options_.page);
  }
  Kernel::Get().Attached(this);
  CefRefPtr<CefDictionaryValue> event = Event("created");
  if (options_.opener != 0) {
    event->SetInt("opener", options_.opener);
    event->SetString("url", options_.initial_url);
    event->SetBool("popup", true);
  }
  Emit(event);
  for (const auto& message : pending_devtools_) browser->GetHost()->SendDevToolsMessage(message.data(), message.size());
  pending_devtools_.clear();
  if (streaming_) StartScreencast();
}

bool Page::DoClose(CefRefPtr<CefBrowser> browser) {
  CloseDevToolsWindow();
  StopScreencast();
  if (window_host_) window_host_->CloseWindow();
  return true;
}

void Page::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
  CloseDevToolsWindow();
  for (auto& entry : dialogs_) {
    CefRefPtr<CefDictionaryValue> event = Event("dialogClosed");
    event->SetInt("id", entry.first);
    Emit(event);
  }
  ++present_generation_;
  ++initial_screenshot_generation_;
  ++resize_screenshot_generation_;
  resize_timer_armed_ = false;
  resize_capture_attempts_ = 0;
  was_explicitly_unfocused_ = false;
  ++ack_generation_;
  ack_scheduled_ = false;
  pending_ack_session_ = -1;
  screencast_started_ = false;
  streaming_ = false;
  presenting_ = false;
  initial_screenshot_retries_ = 0;
  internal_cdp_ids_.clear();
  screenshot_cdp_ids_.clear();
  dialogs_.clear();
  prompts_.clear();
  encoder_.reset();
  if (window_host_) {
    window_host_->CloseWindow();
    window_host_.reset();
  }
  devtools_ = nullptr;
  browser_ = nullptr;
  CefRefPtr<CefDictionaryValue> closed = Event("closed");
  if (Kernel::Get().IsShuttingDown()) closed->SetString("reason", "shutdown");
  Emit(closed);
  Kernel::Get().Detached(options_.page);
}

// MARK: Loading and display

void Page::OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool loading, bool can_go_back, bool can_go_forward) {
  CefRefPtr<CefDictionaryValue> event = Event("loading");
  event->SetBool("loading", loading);
  event->SetBool("back", can_go_back);
  event->SetBool("forward", can_go_forward);
  Emit(event);
}

void Page::OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int status) {
  if (!frame->IsMain()) return;
  if (visible_) EnsureInputFocus();
  CefRefPtr<CefDictionaryValue> event = Event("loadEnd");
  event->SetInt("status", status);
  Emit(event);
}

void Page::OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, ErrorCode code, const CefString& text,
                       const CefString& url) {
  if (!frame->IsMain()) return;
  CefRefPtr<CefDictionaryValue> event = Event("loadError");
  event->SetInt("code", static_cast<int>(code));
  event->SetString("text", text);
  event->SetString("url", url);
  Emit(event);
}

void Page::OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& url) {
  if (!frame->IsMain()) return;
  CefRefPtr<CefDictionaryValue> event = Event("address");
  event->SetString("url", url);
  Emit(event);
}

void Page::OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) {
  CefRefPtr<CefDictionaryValue> event = Event("title");
  event->SetString("title", title);
  Emit(event);
}

bool Page::OnCursorChange(CefRefPtr<CefBrowser> browser, CefCursorHandle cursor, cef_cursor_type_t type,
                          const CefCursorInfo& custom) {
  CefRefPtr<CefDictionaryValue> event = Event("cursor");
  event->SetString("type", CursorName(type));
  Emit(event);
  return true;
}

// MARK: Requests

bool Page::OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request,
                          bool user_gesture, bool is_redirect) {
  std::string url = request->GetURL().ToString();
  if (!frame->IsMain()) {
    if (policy_.IsDenied(url)) return true;
    if (policy_.allow_all() || IsSubframeAllowedScheme(url)) return false;
    return true;
  }
  if (policy_.Allows(url)) return false;
  if (IsHttpOrHttpsUrl(url)) {
    CefRefPtr<CefDictionaryValue> event = Event("navigationBlocked");
    event->SetString("url", url);
    event->SetBool("popup", false);
    Emit(event);
  }
  return true;
}

void Page::OpenPage(const std::string& url) {
  if (!policy_.Allows(url)) {
    if (IsHttpOrHttpsUrl(url)) {
      CefRefPtr<CefDictionaryValue> event = Event("navigationBlocked");
      event->SetString("url", url);
      event->SetBool("popup", true);
      Emit(event);
    }
    return;
  }
  if (!Kernel::Get().CanOpenPopup(options_.profile)) return;
  Kernel::Get().OpenFrom(this, url);
}

bool Page::OnOpenURLFromTab(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& target_url,
                            WindowOpenDisposition disposition, bool user_gesture) {
  switch (disposition) {
    case CEF_WOD_NEW_FOREGROUND_TAB:
    case CEF_WOD_NEW_BACKGROUND_TAB:
    case CEF_WOD_NEW_POPUP:
    case CEF_WOD_NEW_WINDOW:
      OpenPage(target_url.ToString());
      return true;
    default:
      return false;
  }
}

bool Page::GetAuthCredentials(CefRefPtr<CefBrowser> browser, const CefString& origin_url, bool is_proxy,
                              const CefString& host, int port, const CefString& realm, const CefString& scheme,
                              CefRefPtr<CefAuthCallback> callback) {
  CefRefPtr<CefDictionaryValue> event = Event("authRequired");
  event->SetString("host", host);
  event->SetString("scheme", scheme);
  event->SetString("realm", realm);
  event->SetBool("proxy", is_proxy);
  Emit(event);
  return false;
}

bool Page::OnCertificateError(CefRefPtr<CefBrowser> browser, cef_errorcode_t error, const CefString& url,
                              CefRefPtr<CefSSLInfo> ssl_info, CefRefPtr<CefCallback> callback) {
  CefRefPtr<CefDictionaryValue> event = Event("certificateError");
  event->SetString("url", url);
  event->SetInt("code", static_cast<int>(error));
  Emit(event);
  return false;
}

bool Page::OnSelectClientCertificate(CefRefPtr<CefBrowser> browser, bool is_proxy, const CefString& host, int port,
                                     const X509CertificateList& certificates,
                                     CefRefPtr<CefSelectClientCertificateCallback> callback) {
  // Never pick a certificate on anyone's behalf.
  callback->Select(nullptr);
  return true;
}

void Page::OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser, TerminationStatus status, int error_code,
                                     const CefString& error_string) {
  CefRefPtr<CefDictionaryValue> event = Event("crashed");
  event->SetInt("status", static_cast<int>(status));
  event->SetInt("code", error_code);
  Emit(event);
}

bool Page::OnRenderProcessUnresponsive(CefRefPtr<CefBrowser> browser,
                                       CefRefPtr<CefUnresponsiveProcessCallback> callback) {
  Emit(Event("unresponsive"));
  return false;
}

void Page::OnRenderProcessResponsive(CefRefPtr<CefBrowser> browser) { Emit(Event("responsive")); }

// MARK: Dialogs

bool Page::OnJSDialog(CefRefPtr<CefBrowser> browser, const CefString& origin_url, JSDialogType type,
                      const CefString& message, const CefString& default_prompt,
                      CefRefPtr<CefJSDialogCallback> callback, bool& suppress_message) {
  int id = ++next_dialog_;
  dialogs_[id] = callback;
  CefRefPtr<CefDictionaryValue> event = Event("dialogOpened");
  event->SetInt("id", id);
  event->SetString("type", type == JSDIALOGTYPE_CONFIRM ? "confirm" : (type == JSDIALOGTYPE_PROMPT ? "prompt" : "alert"));
  event->SetString("message", message);
  event->SetString("defaultPrompt", default_prompt);
  event->SetString("url", origin_url);
  Emit(event);
  return true;
}

bool Page::OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser, const CefString& message, bool is_reload,
                                CefRefPtr<CefJSDialogCallback> callback) {
  int id = ++next_dialog_;
  dialogs_[id] = callback;
  CefRefPtr<CefDictionaryValue> event = Event("dialogOpened");
  event->SetInt("id", id);
  event->SetString("type", "beforeunload");
  event->SetString("message", message);
  event->SetString("defaultPrompt", "");
  auto frame = browser->GetMainFrame();
  event->SetString("url", frame ? frame->GetURL() : "");
  Emit(event);
  return true;
}

void Page::OnResetDialogState(CefRefPtr<CefBrowser> browser) {
  for (auto& entry : dialogs_) {
    CefRefPtr<CefDictionaryValue> event = Event("dialogClosed");
    event->SetInt("id", entry.first);
    Emit(event);
  }
  dialogs_.clear();
}

bool Page::OnFileDialog(CefRefPtr<CefBrowser> browser, FileDialogMode mode, const CefString& title,
                        const CefString& default_path, const std::vector<CefString>& accept_filters,
                        const std::vector<CefString>& accept_extensions,
                        const std::vector<CefString>& accept_descriptions, CefRefPtr<CefFileDialogCallback> callback) {
  CefRefPtr<CefDictionaryValue> event = Event("fileChooser");
  event->SetString("mode", mode == FILE_DIALOG_OPEN_MULTIPLE ? "multiple" : (mode == FILE_DIALOG_OPEN_FOLDER ? "folder" : (mode == FILE_DIALOG_SAVE ? "save" : "single")));
  std::vector<std::string> accept;
  for (const auto& filter : accept_filters) accept.push_back(filter.ToString());
  event->SetList("accept", MakeList(accept));
  Emit(event);
  callback->Cancel();
  return true;
}

// MARK: Downloads

bool Page::OnBeforeDownload(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDownloadItem> item,
                            const CefString& suggested_name, CefRefPtr<CefBeforeDownloadCallback> callback) {
  std::string directory = options_.downloads.empty() ? Kernel::Get().options().downloads : options_.downloads;
  std::string path = UniquePath(directory, suggested_name.ToString());
  callback->Continue(path, false);
  CefRefPtr<CefDictionaryValue> event = Event("download");
  event->SetInt("id", static_cast<int>(item->GetId()));
  event->SetString("state", "started");
  event->SetString("name", suggested_name);
  event->SetString("path", path);
  event->SetString("url", item->GetURL());
  event->SetDouble("total", static_cast<double>(item->GetTotalBytes()));
  Emit(event);
  return true;
}

void Page::OnDownloadUpdated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDownloadItem> item,
                             CefRefPtr<CefDownloadItemCallback> callback) {
  const char* state = nullptr;
  if (item->IsComplete()) {
    state = "complete";
  } else if (item->IsCanceled()) {
    state = "cancelled";
  } else if (item->IsInterrupted()) {
    state = "interrupted";
  }
  if (!state) return;
  CefRefPtr<CefDictionaryValue> event = Event("download");
  event->SetInt("id", static_cast<int>(item->GetId()));
  event->SetString("state", state);
  event->SetString("path", item->GetFullPath());
  event->SetString("url", item->GetURL());
  event->SetDouble("received", static_cast<double>(item->GetReceivedBytes()));
  event->SetDouble("total", static_cast<double>(item->GetTotalBytes()));
  Emit(event);
}

// MARK: Permissions

bool Page::OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                                          const CefString& origin, uint32_t requested,
                                          CefRefPtr<CefMediaAccessCallback> callback) {
  int id = ++next_permission_;
  Prompt prompt;
  prompt.requested = requested;
  prompt.media = callback;
  prompts_[id] = prompt;
  CefRefPtr<CefDictionaryValue> event = Event("permissionPrompt");
  event->SetInt("id", id);
  event->SetString("origin", origin);
  event->SetList("permissions", MakeList(MediaNames(requested)));
  event->SetBool("media", true);
  Emit(event);
  return true;
}

bool Page::OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser, uint64_t prompt_id, const CefString& origin,
                                  uint32_t requested, CefRefPtr<CefPermissionPromptCallback> callback) {
  int id = ++next_permission_;
  Prompt prompt;
  prompt.native_id = prompt_id;
  prompt.requested = requested;
  prompt.prompt = callback;
  prompts_[id] = prompt;
  CefRefPtr<CefDictionaryValue> event = Event("permissionPrompt");
  event->SetInt("id", id);
  event->SetString("origin", origin);
  event->SetList("permissions", MakeList(PermissionNames(requested)));
  event->SetBool("media", false);
  Emit(event);
  return true;
}

void Page::OnDismissPermissionPrompt(CefRefPtr<CefBrowser> browser, uint64_t prompt_id,
                                     cef_permission_request_result_t result) {
  for (auto it = prompts_.begin(); it != prompts_.end(); ++it) {
    if (it->second.prompt && it->second.native_id == prompt_id) {
      CefRefPtr<CefDictionaryValue> event = Event("permissionDismissed");
      event->SetInt("id", it->first);
      Emit(event);
      prompts_.erase(it);
      return;
    }
  }
}

// MARK: Menus, find, DevTools

void Page::OnBeforeContextMenu(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                               CefRefPtr<CefContextMenuParams> params, CefRefPtr<CefMenuModel> model) {
  model->Clear();
}

void Page::OnFindResult(CefRefPtr<CefBrowser> browser, int identifier, int count, const CefRect& selection, int active,
                        bool final_update) {
  CefRefPtr<CefDictionaryValue> event = Event("findResult");
  event->SetInt("id", identifier);
  event->SetInt("count", count);
  event->SetInt("active", active);
  event->SetBool("final", final_update);
  Emit(event);
}

bool Page::OnDevToolsMessage(CefRefPtr<CefBrowser> browser, const void* message, size_t message_size) {
  if (!message || message_size == 0) return true;
  std::string_view raw(static_cast<const char*>(message), message_size);
  if (raw.find("\"Page.screencastFrame\"") != std::string_view::npos &&
      HasTopLevelMethod(raw, "Page.screencastFrame")) {
    int session_id = -1;
    if (ExtractIntField(raw, "\"sessionId\"", session_id) && session_id >= 0) {
      CefPostTask(TID_UI, base::BindOnce(&Page::AckScreencast, CefRefPtr<Page>(this), session_id));
    }
    int expected_width = 0;
    int expected_height = 0;
    double device_width = 0;
    double device_height = 0;
    double eff = window_host_ ? window_host_->effective_scale() : options_.scale;
    if (eff <= 0) eff = 1.0;
    if (ExtractDoubleField(raw, "\"deviceWidth\"", device_width) &&
        ExtractDoubleField(raw, "\"deviceHeight\"", device_height) &&
        device_width > 0 && device_height > 0 &&
        (options_.scale <= 0 || std::abs(options_.scale - eff) < 0.01)) {
      expected_width = static_cast<int>(std::lround(device_width * eff));
      expected_height = static_cast<int>(std::lround(device_height * eff));
    }
    std::string b64;
    if (encoder_ && ExtractStringField(raw, "\"data\"", b64) && !b64.empty()) {
      int64_t now = Now();
      encoder_->SubmitBase64Image(std::move(b64), now, expected_width, expected_height);
      has_stream_frame_ = true;
      last_stream_frame_us_ = now;
    }
    return true;
  }

  if (!internal_cdp_ids_.empty()) {
    int id = 0;
    if (ExtractIntField(raw, "\"id\"", id) && id >= kInternalDevToolsIdBase && internal_cdp_ids_.erase(id) > 0) {
      if (screenshot_cdp_ids_.erase(id) > 0 && encoder_) {
        std::string b64;
        if (ExtractStringField(raw, "\"data\"", b64) && !b64.empty()) {
          initial_screenshot_retries_ = 0;
          int64_t now = Now();
          encoder_->SubmitBase64Image(std::move(b64), now);
          has_stream_frame_ = true;
          last_stream_frame_us_ = now;
        } else if (streaming_ && !has_stream_frame_ && initial_screenshot_retries_ < kMaxInitialScreenshotRetries) {
          ++initial_screenshot_retries_;
          uint64_t gen = ++initial_screenshot_generation_;
          CefPostDelayedTask(TID_UI, base::BindOnce(&Page::CheckInitialScreenshot, CefRefPtr<Page>(this), gen), 150);
        }
        if (streaming_ && encoder_ && target_pixel_width_ > 0 &&
            !encoder_->HasEncodedSize(target_pixel_width_, target_pixel_height_) && !resize_timer_armed_) {
          resize_timer_armed_ = true;
          CefPostDelayedTask(TID_UI,
                             base::BindOnce(&Page::OnResizeCaptureTimer, CefRefPtr<Page>(this), resize_screenshot_generation_),
                             10);
        }
      }
      return true;
    }
  }

  std::string payload;
  payload.reserve(message_size + 4);
  uint32_t page = static_cast<uint32_t>(options_.page);
  payload.push_back(static_cast<char>(page >> 24));
  payload.push_back(static_cast<char>((page >> 16) & 0xFF));
  payload.push_back(static_cast<char>((page >> 8) & 0xFF));
  payload.push_back(static_cast<char>(page & 0xFF));
  payload.append(static_cast<const char*>(message), message_size);
  Channel::Get().Send(kKernelCDP, payload);
  return true;
}

}  // namespace veil
