#include "app.h"

#include "kernel.h"

namespace veil {

void App::OnBeforeCommandLineProcessing(const CefString& process_type, CefRefPtr<CefCommandLine> command_line) {
  if (!process_type.empty()) return;
  // Profiles are Veil's own: never ask the user for Keychain access.
  command_line->AppendSwitch("use-mock-keychain");
  // Keep Mach process QoS responsive when a viewer attaches; idle pages are
  // occluded and muted explicitly via VeilPageWindow.veilVisible = NO.
  command_line->AppendSwitch("disable-renderer-backgrounding");
  command_line->AppendSwitch("disable-component-update");
  // Pages surface through Veil's own attention system, so chromium must not
  // register for macOS notification delivery: the registration makes macOS
  // launch "veil-browser Helper (Alerts).app" directly as an app (parented to
  // launchd, no --type arguments), and the generic helper main then dies in
  // browser-process initialization inside a bundle that cannot support it.
  command_line->AppendSwitchWithValue("disable-features", "SystemNotifications");
  // Pages from the same site (e.g. multiple routes on one local dev server) share one Renderer process.
  command_line->AppendSwitch("process-per-site");
}

void App::OnContextInitialized() { Kernel::Get().Start(); }

}  // namespace veil
