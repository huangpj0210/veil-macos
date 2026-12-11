// The page registry and the dispatcher for veild's messages (UI thread only).
#ifndef VEIL_BROWSER_KERNEL_H_
#define VEIL_BROWSER_KERNEL_H_

#include <cstdint>
#include <map>
#include <string>

#include "include/cef_request_context.h"
#include "page.h"

namespace veil {

class Kernel {
 public:
  struct Options {
    std::string root;       // CefSettings.root_cache_path; profiles live below it
    std::string downloads;  // default download directory
  };

  static Kernel& Get();

  void Configure(const Options& options) { options_ = options; }
  const Options& options() const { return options_; }

  // Called once CEF's context exists: starts the channel and reports `ready`.
  void Start();

  // Pages the kernel opens on its own (popups, new-tab links).
  static constexpr size_t kMaxTotalPages = 64;
  static constexpr size_t kMaxPagesPerEphemeralProfile = 8;

  int NextKernelPage() { return next_kernel_page_++; }
  bool IsShuttingDown() const { return shutting_down_; }
  bool CanOpenPopup(const std::string& profile) const;
  void Creating(CefRefPtr<Page> page) { creating_[page->id()] = page; }
  void Attached(CefRefPtr<Page> page);
  void Detached(int page);
  CefRefPtr<Page> Find(int page);

  // Opens a page that a page asked for (new-tab link), in the opener's profile.
  void OpenFrom(CefRefPtr<Page> opener, const std::string& url);

  // Drops every CEF object the kernel holds; CefShutdown requires it.
  void Release();

  static void Emit(CefRefPtr<CefDictionaryValue> event);
  static CefRefPtr<CefDictionaryValue> Event(const char* name);

 private:
  Kernel() = default;
  void OnFrame(uint8_t type, std::string payload);
  void HandleControl(CefRefPtr<CefDictionaryValue> message);
  void HandleDevTools(int page, std::string json);
  void Create(CefRefPtr<CefDictionaryValue> message);
  void Shutdown();
  CefRefPtr<CefRequestContext> Context(const std::string& profile);

  Options options_;
  std::map<int, CefRefPtr<Page>> pages_;
  std::map<int, CefRefPtr<Page>> creating_;
  std::map<std::string, CefRefPtr<CefRequestContext>> contexts_;
  bool shutting_down_ = false;
  int next_kernel_page_ = 0;
};

}  // namespace veil

#endif  // VEIL_BROWSER_KERNEL_H_
