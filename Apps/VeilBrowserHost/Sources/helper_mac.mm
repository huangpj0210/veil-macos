// The helper bundles (renderer, GPU, utility, …) of veil-browser. Sandboxed.
#include "include/cef_app.h"
#include "include/cef_sandbox_mac.h"
#include <cstring>
#include "include/wrapper/cef_library_loader.h"

int main(int argc, char* argv[]) {
#if defined(CEF_USE_SANDBOX)
  CefScopedSandboxContext sandbox_context;
  if (!sandbox_context.Initialize(argc, argv)) return 1;
#endif
  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInHelper()) return 1;
  // Chromium only ever launches helpers with a --type argument. A launch
  // without one is not a subprocess at all: macOS may open the Alerts helper
  // bundle directly for notification delivery (parented to launchd), and
  // CefExecuteProcess would then run browser-process initialization inside a
  // bundle that cannot support it — the deterministic EXC_BREAKPOINT crash
  // seen in production. Exit quietly instead; with SystemNotifications
  // disabled there is no legitimate work here.
  bool has_type = false;
  for (int i = 1; i < argc; ++i) {
    if (strncmp(argv[i], "--type", 6) == 0) { has_type = true; break; }
  }
  if (!has_type) return 0;
  CefMainArgs main_args(argc, argv);
  return CefExecuteProcess(main_args, nullptr, nullptr);
}
