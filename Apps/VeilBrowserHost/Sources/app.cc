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
  // Pages from the same site (e.g. multiple routes on one local dev server) share one Renderer process.
  command_line->AppendSwitch("process-per-site");
}

void App::OnContextInitialized() { Kernel::Get().Start(); }

}  // namespace veil
