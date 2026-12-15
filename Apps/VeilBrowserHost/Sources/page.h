// One native windowed Alloy browser: a page in veild's terms. Every CEF
// callback becomes an event for veild, and nothing native is ever shown: dialogs,
// prompts, file choers, tooltips and context menus are reported or suppressed
// (architecture §7.2.9). Frames go to Veil.app directly from Chromium's GPU
// CAContext via CALayerHost (presenter.h), or via on-demand CDP screencast
// encoded to H.264 (encoder.h).
#ifndef VEIL_BROWSER_PAGE_H_
#define VEIL_BROWSER_PAGE_H_

#include <cstdint>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>

#include "encoder.h"
#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "policy.h"
#include "presenter.h"

namespace veil {

class Page : public CefClient,
             public CefLifeSpanHandler,
             public CefLoadHandler,
             public CefDisplayHandler,
             public CefRequestHandler,
             public CefJSDialogHandler,
             public CefDialogHandler,
             public CefDownloadHandler,
             public CefPermissionHandler,
             public CefContextMenuHandler,
             public CefFindHandler,
             public CefDevToolsMessageObserver {
 public:
  struct Options {
    int page = 0;
    int opener = 0;
    int width = 1280;
    int height = 800;
    double scale = 1.0;
    std::string downloads;
    std::string initial_url;
    std::string profile;
  };

  explicit Page(const Options& options);
  ~Page() override;

  int id() const { return options_.page; }
  int width() const { return options_.width; }
  int height() const { return options_.height; }
  double scale() const { return window_host_ ? window_host_->effective_scale() : options_.scale; }
  const std::string& profile() const { return options_.profile; }
  const std::string& downloads() const { return options_.downloads; }
  CefRefPtr<CefBrowser> browser() const { return browser_; }
  const NavigationPolicy& policy() const { return policy_; }
  void InheritPolicy(const NavigationPolicy& policy) { policy_ = policy; }

  // Creates the backing NSWindow/NSView and populates `window_info` as a child.
  void PrepareWindow(CefWindowInfo& window_info);

  // Control from veild, on the UI thread.
  void Close();
  void Resize(int width, int height, double scale);
  void SetVisible(bool visible);
  void SetAudioMuted(bool muted);
  void SetStreaming(bool on, int fps, int bitrate, bool keyframe);
  // Exposes Chromium's GPU CAContext to viewers on this Mac (see presenter.h).
  void SetPresenting(bool on);
  void Navigate(const std::string& url);
  void Back();
  void Forward();
  void Reload(bool ignore_cache);
  void Stop();
  void Zoom(double level);
  void Find(const std::string& text, bool forward, bool match_case, bool next);
  void StopFind(bool clear);
  void Mouse(CefRefPtr<CefDictionaryValue> message);
  void Key(CefRefPtr<CefDictionaryValue> message);
  void Text(const std::string& text);
  void Focus(bool focused);
  void AnswerDialog(int id, bool accept, const std::string& text);
  void AnswerPermission(int id, bool accept);
  void SetPolicy(bool allow_all, std::vector<std::string> hosts, std::vector<std::string> denied_hosts = {});
  void SendDevTools(const std::string& json);
  void ShowDevTools(bool open);
  void OnDevToolsWindowClosed();
  void Invalidate();
  void ClearPopup(int page_id);
  void DetachForShutdown();

  // CefClient
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  CefRefPtr<CefDialogHandler> GetDialogHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
  CefRefPtr<CefFindHandler> GetFindHandler() override { return this; }

  // CefLifeSpanHandler
  bool OnBeforePopup(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int popup_id, const CefString& target_url,
                     const CefString& target_frame_name, WindowOpenDisposition target_disposition, bool user_gesture,
                     const CefPopupFeatures& features, CefWindowInfo& window_info, CefRefPtr<CefClient>& client,
                     CefBrowserSettings& settings, CefRefPtr<CefDictionaryValue>& extra_info,
                     bool* no_javascript_access) override;
  void OnBeforePopupAborted(CefRefPtr<CefBrowser> browser, int popup_id) override;
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override;
  bool DoClose(CefRefPtr<CefBrowser> browser) override;
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;

  // CefLoadHandler
  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool loading, bool can_go_back, bool can_go_forward) override;
  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int status) override;
  void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, ErrorCode code, const CefString& text,
                   const CefString& url) override;

  // CefDisplayHandler
  void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& url) override;
  void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override;
  bool OnTooltip(CefRefPtr<CefBrowser> browser, CefString& text) override { return true; }
  bool OnCursorChange(CefRefPtr<CefBrowser> browser, CefCursorHandle cursor, cef_cursor_type_t type,
                      const CefCursorInfo& custom) override;
  bool OnConsoleMessage(CefRefPtr<CefBrowser> browser, cef_log_severity_t level, const CefString& message,
                        const CefString& source, int line) override {
    return true;
  }

  // CefRequestHandler
  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request,
                      bool user_gesture, bool is_redirect) override;
  bool OnOpenURLFromTab(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& target_url,
                        WindowOpenDisposition disposition, bool user_gesture) override;
  bool GetAuthCredentials(CefRefPtr<CefBrowser> browser, const CefString& origin_url, bool is_proxy,
                          const CefString& host, int port, const CefString& realm, const CefString& scheme,
                          CefRefPtr<CefAuthCallback> callback) override;
  bool OnCertificateError(CefRefPtr<CefBrowser> browser, cef_errorcode_t error, const CefString& url,
                          CefRefPtr<CefSSLInfo> ssl_info, CefRefPtr<CefCallback> callback) override;
  bool OnSelectClientCertificate(CefRefPtr<CefBrowser> browser, bool is_proxy, const CefString& host, int port,
                                 const X509CertificateList& certificates,
                                 CefRefPtr<CefSelectClientCertificateCallback> callback) override;
  void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser, TerminationStatus status, int error_code,
                                 const CefString& error_string) override;
  bool OnRenderProcessUnresponsive(CefRefPtr<CefBrowser> browser,
                                   CefRefPtr<CefUnresponsiveProcessCallback> callback) override;
  void OnRenderProcessResponsive(CefRefPtr<CefBrowser> browser) override;

  // CefJSDialogHandler
  bool OnJSDialog(CefRefPtr<CefBrowser> browser, const CefString& origin_url, JSDialogType type,
                  const CefString& message, const CefString& default_prompt, CefRefPtr<CefJSDialogCallback> callback,
                  bool& suppress_message) override;
  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser, const CefString& message, bool is_reload,
                            CefRefPtr<CefJSDialogCallback> callback) override;
  void OnResetDialogState(CefRefPtr<CefBrowser> browser) override;

  // CefDialogHandler
  bool OnFileDialog(CefRefPtr<CefBrowser> browser, FileDialogMode mode, const CefString& title,
                    const CefString& default_path, const std::vector<CefString>& accept_filters,
                    const std::vector<CefString>& accept_extensions, const std::vector<CefString>& accept_descriptions,
                    CefRefPtr<CefFileDialogCallback> callback) override;

  // CefDownloadHandler
  bool CanDownload(CefRefPtr<CefBrowser> browser, const CefString& url, const CefString& method) override {
    return true;
  }
  bool OnBeforeDownload(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDownloadItem> item, const CefString& suggested_name,
                        CefRefPtr<CefBeforeDownloadCallback> callback) override;
  void OnDownloadUpdated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDownloadItem> item,
                         CefRefPtr<CefDownloadItemCallback> callback) override;

  // CefPermissionHandler
  bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                                      const CefString& origin, uint32_t requested,
                                      CefRefPtr<CefMediaAccessCallback> callback) override;
  bool OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser, uint64_t prompt_id, const CefString& origin,
                              uint32_t requested, CefRefPtr<CefPermissionPromptCallback> callback) override;
  void OnDismissPermissionPrompt(CefRefPtr<CefBrowser> browser, uint64_t prompt_id,
                                 cef_permission_request_result_t result) override;

  // CefContextMenuHandler
  void OnBeforeContextMenu(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                           CefRefPtr<CefContextMenuParams> params, CefRefPtr<CefMenuModel> model) override;

  // CefFindHandler
  void OnFindResult(CefRefPtr<CefBrowser> browser, int identifier, int count, const CefRect& selection, int active,
                    bool final_update) override;

  // CefDevToolsMessageObserver
  bool OnDevToolsMessage(CefRefPtr<CefBrowser> browser, const void* message, size_t message_size) override;

 private:
  CefRefPtr<CefDictionaryValue> Event(const char* name);
  void Emit(CefRefPtr<CefDictionaryValue> event);
  void ReportLayer(uint32_t context, int pixel_width, int pixel_height, double scale);
  void CheckLayerFallback(uint64_t generation);
  void OnContextChanged(uint32_t context_id);
  void StartScreencast();
  void StopScreencast();
  void CaptureScreenshot();
  void CheckInitialScreenshot(uint64_t generation);
  void OnResizeCaptureTimer(uint64_t generation);
  void AllowTargetSizes();
  void EnsureInputFocus();
  void AckScreencast(int session_id);
  void FlushPendingAck(uint64_t generation);
  int SendInternalDevTools(const char* method, CefRefPtr<CefDictionaryValue> params);
  void CloseDevToolsWindow();
  void OpenPage(const std::string& url);
  static int64_t Now();

  Options options_;
  CefRefPtr<CefBrowser> browser_;
  CefRefPtr<CefRegistration> devtools_;
  void* devtools_window_ = nullptr;
  void* devtools_delegate_ = nullptr;
  std::vector<std::string> pending_devtools_;
  NavigationPolicy policy_;
  bool visible_ = true;
  bool audio_muted_ = true;
  bool streaming_ = false;
  bool presenting_ = false;
  int stream_fps_ = 60;
  bool screencast_started_ = false;
  bool has_stream_frame_ = false;
  bool was_explicitly_unfocused_ = false;
  bool resize_timer_armed_ = false;
  uint64_t present_generation_ = 0;
  uint64_t initial_screenshot_generation_ = 0;
  uint64_t resize_screenshot_generation_ = 0;
  int resize_capture_attempts_ = 0;
  int target_pixel_width_ = 0;
  int target_pixel_height_ = 0;
  int next_internal_cdp_id_ = 1000000000;
  int initial_screenshot_retries_ = 0;
  std::set<int> internal_cdp_ids_;
  std::set<int> screenshot_cdp_ids_;
  int64_t last_ack_us_ = 0;
  int64_t last_stream_frame_us_ = 0;
  int pending_ack_session_ = -1;
  uint64_t ack_generation_ = 0;
  bool ack_scheduled_ = false;
  std::unique_ptr<VideoEncoder> encoder_;
  std::unique_ptr<PageWindowHost> window_host_;
  // The last `layer` event: context and page size in pixels (-1 before the first).
  int64_t reported_context_ = -1;
  int reported_width_ = 0;
  int reported_height_ = 0;
  double reported_scale_ = 0;
  std::map<int, int> popups_;  // CEF popup id -> page id, until created or aborted

  int next_dialog_ = 0;
  std::map<int, CefRefPtr<CefJSDialogCallback>> dialogs_;
  int next_permission_ = 0;
  struct Prompt {
    uint64_t native_id = 0;
    uint32_t requested = 0;
    CefRefPtr<CefPermissionPromptCallback> prompt;
    CefRefPtr<CefMediaAccessCallback> media;
  };
  std::map<int, Prompt> prompts_;

  IMPLEMENT_REFCOUNTING(Page);
};

}  // namespace veil

#endif  // VEIL_BROWSER_PAGE_H_
