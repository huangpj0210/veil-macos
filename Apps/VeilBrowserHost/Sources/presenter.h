// Hosts one page inside an offscreen/non-activating native NSWindow so
// Chromium/CEF creates its native windowed compositor tree (RenderWidgetHostViewCocoa
// -> DisplayCALayerTree -> CALayerHost backed by Chromium's GPU process CAContext).
//
// `Veil.app` hosts that GPU CAContext ID directly with its own CALayerHost,
// achieving zero-copy WindowServer compositing identical to Chromium and ChatGPT
// Atlas (architecture §10.4). UI thread only.
#ifndef VEIL_BROWSER_PRESENTER_H_
#define VEIL_BROWSER_PRESENTER_H_

#include <cstdint>
#include <functional>
#include <memory>

#include "include/internal/cef_mac.h"

#ifdef __OBJC__
@class NSView;
#else
using NSView = void;
#endif

namespace veil {

class PageWindowHost {
 public:
  static bool Supported();

  PageWindowHost();
  ~PageWindowHost();

  PageWindowHost(const PageWindowHost&) = delete;
  PageWindowHost& operator=(const PageWindowHost&) = delete;

  // Fires on the UI thread whenever the discovered GPU CAContext ID changes.
  std::function<void(uint32_t)> on_context_changed;

  // Creates the backing NSWindow + host NSView and populates `window_info`
  // with SetAsChild(..., CefRect(0, 0, width, height)) and Alloy style.
  void PrepareWindow(CefWindowInfo& window_info, int width, int height, double scale);

  // Attaches CEF's created browser NSView and starts observing the view/layer tree.
  void AttachBrowserView(NSView* browser_view);

  uint32_t context_id() const;
  double effective_scale() const;

  void Resize(int width, int height, double scale);
  void SetVisible(bool visible);
  void SetFocused(bool focused);
  bool EnsureFocused();
  void SetPresenting(bool on);
  void CloseWindow();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace veil

#endif  // VEIL_BROWSER_PRESENTER_H_
