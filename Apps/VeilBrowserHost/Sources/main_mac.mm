// veil-browser main process. Started by veild with the channel on stdin/stdout:
//   veil-browser --veil-root=<dir> [--veil-downloads=<dir>] [--veil-log=<file>]
//                [--veil-locale=<bcp47>]
#import <Cocoa/Cocoa.h>

#include <cstdlib>
#include <string>

#include "app.h"
#include "channel.h"
#include "include/cef_application_mac.h"
#include "include/cef_command_line.h"
#include "include/wrapper/cef_library_loader.h"
#include "kernel.h"

// CEF requires the NSApplication to implement CefAppProtocol even when no
// window is ever shown.
@interface VeilBrowserApplication : NSApplication <CefAppProtocol> {
 @private
  BOOL handlingSendEvent_;
}
@end

@implementation VeilBrowserApplication
- (BOOL)isHandlingSendEvent {
  return handlingSendEvent_;
}
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  handlingSendEvent_ = handlingSendEvent;
}
- (void)sendEvent:(NSEvent*)event {
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}
- (BOOL)setActivationPolicy:(NSApplicationActivationPolicy)activationPolicy {
  (void)activationPolicy;
  return [super setActivationPolicy:NSApplicationActivationPolicyProhibited];
}
@end

int main(int argc, char* argv[]) {
  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInMain()) return 1;
  // Take the pipe away from stdout before anything can print to it.
  if (!veil::Channel::Get().Open()) return 2;

  CefMainArgs main_args(argc, argv);
  CefRefPtr<CefCommandLine> command_line = CefCommandLine::CreateCommandLine();
  command_line->InitFromArgv(argc, argv);
  std::string root = command_line->GetSwitchValue("veil-root").ToString();
  if (root.empty()) return 64;

  auto canonical_directory = [](const std::string& raw) -> std::string {
    if (raw.empty()) return {};
    NSString* ns_path = [[NSString alloc] initWithBytes:raw.data() length:raw.size() encoding:NSUTF8StringEncoding];
    if (ns_path) {
      [[NSFileManager defaultManager] createDirectoryAtPath:ns_path
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
    }
    if (char* resolved = ::realpath(raw.c_str(), nullptr)) {
      std::string out(resolved);
      std::free(resolved);
      return out;
    }
    if (ns_path) {
      NSString* resolved = [ns_path stringByResolvingSymlinksInPath];
      if (const char* utf8 = resolved.UTF8String) return std::string(utf8);
    }
    return raw;
  };

  root = canonical_directory(root);
  veil::Kernel::Options options;
  options.root = root;
  std::string downloads = command_line->GetSwitchValue("veil-downloads").ToString();
  options.downloads = canonical_directory(downloads.empty() ? root + "/downloads" : downloads);
  veil::Kernel::Get().Configure(options);

  @autoreleasepool {
    NSApplication* ns_app = [VeilBrowserApplication sharedApplication];
    // Embedded in Veil.app/Contents/MacOS, CFBundleMainBundle resolves to
    // Veil.app's foreground Info.plist instead of veil-browser.app's
    // LSBackgroundOnly plist. Prohibit activation before CEF initializes so
    // macOS never adds a second Dock icon.
    [ns_app setActivationPolicy:NSApplicationActivationPolicyProhibited];

    CefSettings settings;
    settings.windowless_rendering_enabled = false;
    settings.no_sandbox = false;
    settings.remote_debugging_port = 0;  // DevTools only through the channel; no TCP port.
    settings.persist_session_cookies = false;
    CefString(&settings.root_cache_path) = root;
    std::string log = command_line->GetSwitchValue("veil-log").ToString();
    if (log.empty()) {
      settings.log_severity = LOGSEVERITY_DISABLE;
    } else {
      settings.log_severity = LOGSEVERITY_WARNING;
      CefString(&settings.log_file) = log;
    }
    std::string locale = command_line->GetSwitchValue("veil-locale").ToString();
    if (!locale.empty()) CefString(&settings.locale) = locale;

    CefRefPtr<veil::App> app(new veil::App());
    if (!CefInitialize(main_args, settings, app.get(), nullptr)) return CefGetExitCode();
    CefRunMessageLoop();
    veil::Channel::Get().Stop();
    veil::Kernel::Get().Release();
    CefShutdown();
  }
  return 0;
}
