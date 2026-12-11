// The browser-process CefApp: command-line switches and startup.
#ifndef VEIL_BROWSER_APP_H_
#define VEIL_BROWSER_APP_H_

#include "include/cef_app.h"

namespace veil {

class App : public CefApp, public CefBrowserProcessHandler {
 public:
  App() = default;

  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  void OnBeforeCommandLineProcessing(const CefString& process_type, CefRefPtr<CefCommandLine> command_line) override;
  void OnContextInitialized() override;

 private:
  IMPLEMENT_REFCOUNTING(App);
};

}  // namespace veil

#endif  // VEIL_BROWSER_APP_H_
