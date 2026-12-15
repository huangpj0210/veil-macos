#include "kernel.h"

#import <Foundation/Foundation.h>

#include <unistd.h>

#include <cstdlib>
#include <vector>

#include "channel.h"
#include "include/base/cef_callback.h"
#include "include/cef_app.h"
#include "include/cef_version.h"
#include "include/wrapper/cef_closure_task.h"
#include "json.h"
#include "presenter.h"
#include "protocol.h"

namespace veil {

namespace {

std::string ProfileDirectory(const std::string& root, const std::string& profile) {
  std::string safe;
  for (char c : profile) safe.push_back((isalnum(static_cast<unsigned char>(c)) || c == '-' || c == '_') ? c : '_');
  if (safe.empty()) safe = "default";
  std::string base = root;
  NSString* ns_root = [[NSString alloc] initWithBytes:root.data() length:root.size() encoding:NSUTF8StringEncoding];
  if (ns_root) {
    [[NSFileManager defaultManager] createDirectoryAtPath:ns_root
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
  }
  if (char* resolved = ::realpath(root.c_str(), nullptr)) {
    base = resolved;
    std::free(resolved);
  } else if (ns_root) {
    NSString* resolved = [ns_root stringByResolvingSymlinksInPath];
    if (const char* utf8 = resolved.UTF8String) base = utf8;
  }
  // CEF 150 Chrome runtime requires cache_path to be a direct 1-level child of root_cache_path
  // and distinct from Chrome's reserved "Default" directory.
  return base + "/profile-" + safe;
}

void ForceQuit() { CefQuitMessageLoop(); }

}  // namespace

Kernel& Kernel::Get() {
  static Kernel* kernel = new Kernel();
  return *kernel;
}

CefRefPtr<CefDictionaryValue> Kernel::Event(const char* name) {
  CefRefPtr<CefDictionaryValue> event = CefDictionaryValue::Create();
  event->SetString("ev", name);
  return event;
}

void Kernel::Emit(CefRefPtr<CefDictionaryValue> event) { Channel::Get().SendEvent(event); }

void Kernel::Start() {
  next_kernel_page_ = kKernelPageBase;
  Channel::Get().Start(
      [this](uint8_t type, std::string payload) {
        CefPostTask(TID_UI, base::BindOnce(&Kernel::OnFrame, base::Unretained(this), type, std::move(payload)));
      },
      [this] { CefPostTask(TID_UI, base::BindOnce(&Kernel::Shutdown, base::Unretained(this))); });
  CefRefPtr<CefDictionaryValue> ready = Event("ready");
  ready->SetString("cef", CEF_VERSION);
  ready->SetString("chromium", [[NSString stringWithFormat:@"%d.%d.%d.%d", CHROME_VERSION_MAJOR, CHROME_VERSION_MINOR,
                                                           CHROME_VERSION_BUILD, CHROME_VERSION_PATCH] UTF8String]);
  ready->SetInt("pid", getpid());
  // Whether pages can be presented via Chromium's GPU CAContext (`present`);
  // otherwise viewers get on-demand screencast video.
  ready->SetBool("layer", PageWindowHost::Supported());
  Emit(ready);
}

void Kernel::OnFrame(uint8_t type, std::string payload) {
  if (type == kHostControl) {
    CefRefPtr<CefDictionaryValue> message = ParseObject(payload);
    if (message) HandleControl(message);
  } else if (type == kHostCDP && payload.size() > 4) {
    uint32_t raw = (static_cast<uint32_t>(static_cast<uint8_t>(payload[0])) << 24) |
                   (static_cast<uint32_t>(static_cast<uint8_t>(payload[1])) << 16) |
                   (static_cast<uint32_t>(static_cast<uint8_t>(payload[2])) << 8) |
                   static_cast<uint32_t>(static_cast<uint8_t>(payload[3]));
    HandleDevTools(static_cast<int>(raw), payload.substr(4));
  }
}

CefRefPtr<Page> Kernel::Find(int page) {
  auto it = pages_.find(page);
  if (it != pages_.end()) return it->second;
  auto pending = creating_.find(page);
  return pending != creating_.end() ? pending->second : nullptr;
}

void Kernel::Attached(CefRefPtr<Page> page) {
  creating_.erase(page->id());
  pages_[page->id()] = page;
  if (shutting_down_) page->Close();
}

void Kernel::Detached(int page) {
  std::string profile;
  if (auto it = pages_.find(page); it != pages_.end()) {
    if (it->second) profile = it->second->profile();
    pages_.erase(it);
  }
  if (auto it = creating_.find(page); it != creating_.end()) {
    if (profile.empty() && it->second) profile = it->second->profile();
    creating_.erase(it);
  }
  if (profile.rfind("ephemeral", 0) == 0) {
    bool in_use = false;
    for (const auto& entry : pages_) {
      if (entry.second && entry.second->profile() == profile) {
        in_use = true;
        break;
      }
    }
    if (!in_use) {
      for (const auto& entry : creating_) {
        if (entry.second && entry.second->profile() == profile) {
          in_use = true;
          break;
        }
      }
    }
    if (!in_use) contexts_.erase(profile);
  }
  if (shutting_down_ && pages_.empty() && creating_.empty()) CefQuitMessageLoop();
}

bool Kernel::CanOpenPopup(const std::string& profile) const {
  if (shutting_down_) return false;
  if (pages_.size() + creating_.size() >= kMaxTotalPages) return false;
  if (profile.rfind("ephemeral", 0) == 0) {
    size_t count = 0;
    for (const auto& entry : pages_) {
      if (entry.second && entry.second->profile() == profile) ++count;
    }
    for (const auto& entry : creating_) {
      if (entry.second && entry.second->profile() == profile) ++count;
    }
    if (count >= kMaxPagesPerEphemeralProfile) return false;
  }
  return true;
}

CefRefPtr<CefRequestContext> Kernel::Context(const std::string& profile) {
  std::string key = profile.empty() ? "default" : profile;
  auto it = contexts_.find(key);
  if (it != contexts_.end()) return it->second;
  CefRequestContextSettings settings;
  // "ephemeral…" profiles keep nothing on disk (BRW-15).
  if (key.rfind("ephemeral", 0) != 0) {
    CefString(&settings.cache_path) = ProfileDirectory(options_.root, key);
    settings.persist_session_cookies = true;
  }
  CefRefPtr<CefRequestContext> context = CefRequestContext::CreateContext(settings, nullptr);
  contexts_[key] = context;
  return context;
}

void Kernel::Create(CefRefPtr<CefDictionaryValue> message) {
  Page::Options options;
  options.page = GetInt(message, "page");
  options.width = GetInt(message, "width", 1280);
  options.height = GetInt(message, "height", 800);
  options.scale = GetDouble(message, "scale", 1.0);
  options.downloads = GetString(message, "downloads");
  std::string profile = GetString(message, "profile");
  options.profile = profile.empty() ? "default" : profile;
  std::string url = GetString(message, "url");
  if (url.empty()) url = "about:blank";
  if (options.page <= 0 || options.page >= kKernelPageBase || Find(options.page)) {
    CefRefPtr<CefDictionaryValue> failed = Event("createFailed");
    failed->SetInt("page", options.page);
    Emit(failed);
    return;
  }
  CefRefPtr<Page> page = new Page(options);
  if (message->HasKey("policy")) {
    CefRefPtr<CefDictionaryValue> policy = message->GetDictionary("policy");
    page->SetPolicy(GetBool(policy, "allowAll", true), GetStrings(policy, "hosts"), GetStrings(policy, "deniedHosts"));
  }
  creating_[options.page] = page;
  CefWindowInfo window_info;
  page->PrepareWindow(window_info);
  CefBrowserSettings settings;
  settings.background_color = CefColorSetARGB(255, 255, 255, 255);
  if (!CefBrowserHost::CreateBrowser(window_info, page, url, settings, nullptr, Context(options.profile))) {
    page->DetachForShutdown();
    creating_.erase(options.page);
    CefRefPtr<CefDictionaryValue> failed = Event("createFailed");
    failed->SetInt("page", options.page);
    Emit(failed);
  }
}

void Kernel::OpenFrom(CefRefPtr<Page> opener, const std::string& url) {
  if (!opener || !CanOpenPopup(opener->profile())) return;
  Page::Options options;
  options.page = NextKernelPage();
  options.opener = opener->id();
  options.initial_url = url;
  options.downloads = opener->downloads();
  options.profile = opener->profile();
  options.width = opener->width();
  options.height = opener->height();
  options.scale = opener->scale();
  CefRefPtr<Page> page = new Page(options);
  page->InheritPolicy(opener->policy());
  creating_[options.page] = page;
  CefWindowInfo window_info;
  page->PrepareWindow(window_info);
  CefBrowserSettings settings;
  settings.background_color = CefColorSetARGB(255, 255, 255, 255);
  CefRefPtr<CefRequestContext> context = opener->browser() ? opener->browser()->GetHost()->GetRequestContext() : nullptr;
  if (!CefBrowserHost::CreateBrowser(window_info, page, url, settings, nullptr, context)) {
    page->DetachForShutdown();
    creating_.erase(options.page);
  }
}

void Kernel::HandleDevTools(int page, std::string json) {
  CefRefPtr<Page> target = Find(page);
  if (target) target->SendDevTools(json);
}

void Kernel::HandleControl(CefRefPtr<CefDictionaryValue> message) {
  std::string op = GetString(message, "op");
  if (op == "create") return Create(message);
  if (op == "shutdown") return Shutdown();
  CefRefPtr<Page> page = Find(GetInt(message, "page"));
  if (!page) return;
  if (op == "close") {
    page->Close();
  } else if (op == "resize") {
    page->Resize(GetInt(message, "width", 1280), GetInt(message, "height", 800), GetDouble(message, "scale", 1.0));
  } else if (op == "present") {
    page->SetPresenting(GetBool(message, "on", false));
  } else if (op == "visible") {
    bool visible = GetBool(message, "visible", true);
    page->SetVisible(visible);
    if (message->HasKey("muted")) {
      page->SetAudioMuted(GetBool(message, "muted", !visible));
    }
  } else if (op == "stream") {
    page->SetStreaming(GetBool(message, "on"), GetInt(message, "fps"), GetInt(message, "bitrate"), GetBool(message, "keyframe"));
  } else if (op == "navigate") {
    page->Navigate(GetString(message, "url"));
  } else if (op == "back") {
    page->Back();
  } else if (op == "forward") {
    page->Forward();
  } else if (op == "reload") {
    page->Reload(GetBool(message, "ignoreCache"));
  } else if (op == "stop") {
    page->Stop();
  } else if (op == "zoom") {
    page->Zoom(GetDouble(message, "level"));
  } else if (op == "find") {
    page->Find(GetString(message, "text"), GetBool(message, "forward", true), GetBool(message, "matchCase"),
               GetBool(message, "next"));
  } else if (op == "stopFind") {
    page->StopFind(GetBool(message, "clear", true));
  } else if (op == "mouse") {
    page->Mouse(message);
  } else if (op == "key") {
    page->Key(message);
  } else if (op == "text") {
    page->Text(GetString(message, "text"));
  } else if (op == "focus") {
    page->Focus(GetBool(message, "focused", true));
  } else if (op == "dialog") {
    page->AnswerDialog(GetInt(message, "id"), GetBool(message, "accept"), GetString(message, "text"));
  } else if (op == "permission") {
    page->AnswerPermission(GetInt(message, "id"), GetBool(message, "accept"));
  } else if (op == "policy") {
    page->SetPolicy(GetBool(message, "allowAll", true), GetStrings(message, "hosts"), GetStrings(message, "deniedHosts"));
  } else if (op == "devtools") {
    page->ShowDevTools(GetBool(message, "open", true));
  } else if (op == "invalidate") {
    page->Invalidate();
  }
}

void Kernel::Release() {
  for (auto& entry : pages_) {
    if (entry.second) entry.second->DetachForShutdown();
  }
  for (auto& entry : creating_) {
    if (entry.second) entry.second->DetachForShutdown();
  }
  pages_.clear();
  creating_.clear();
  contexts_.clear();
}

void Kernel::Shutdown() {
  if (shutting_down_) return;
  shutting_down_ = true;
  if (pages_.empty() && creating_.empty()) {
    CefQuitMessageLoop();
    return;
  }
  // Closing can finish synchronously and erase from `pages_`; iterate a copy.
  std::vector<CefRefPtr<Page>> open;
  for (auto& entry : pages_) open.push_back(entry.second);
  for (auto& page : open) page->Close();
  // Pages that never finish closing must not keep the process alive.
  CefPostDelayedTask(TID_UI, base::BindOnce(&ForceQuit), 3000);
}

}  // namespace veil
