// The pipe protocol between veild (VeilSurfaces.BrowserKernel) and veil-browser.
//
// veild starts veil-browser with the channel on stdin/stdout. Each frame is a
// 4-byte big-endian length of (type + payload), one type byte, then the payload.
// Control messages and events are UTF-8 JSON objects; DevTools messages are
// passed through untouched; video is H.264 in AVCC form (length-prefixed NAL
// units), with SPS/PPS sent as a configuration frame before each keyframe.
//
// Host -> kernel control ops ("op"):
//   create    {page, url, width, height, scale, profile, downloads, focus}
//   close     {page}
//   resize    {page, width, height, scale}
//   visible   {page, visible}
//   stream    {page, on, fps?, bitrate?, keyframe?}   on-demand CDP screencast -> H.264
//   present   {page, on}                       expose Chromium GPU CAContext layer (presenter.h)
//   navigate  {page, url} | back {page} | forward {page} | reload {page, ignoreCache} | stop {page}
//   zoom      {page, level}
//   find      {page, id, text, forward, matchCase, next} | stopFind {page, clear}
//   mouse     {page, kind: move|down|up|wheel|leave, x, y, button, clicks, dx, dy, modifiers}
//   key       {page, kind: rawdown|down|up|char, windowsKeyCode, nativeKeyCode, character,
//              unmodifiedCharacter, modifiers, systemKey}
//   text      {page, text}                    committed text (an IME's result)
//   focus     {page, focused}
//   dialog    {page, id, accept, text}         answers a JavaScript dialog
//   permission {page, id, accept}              answers a permission prompt
//   policy    {page, allowAll, hosts: [...]}   which main-frame navigations may proceed
//   invalidate {page}
//   shutdown  {}
// Page ids are chosen by the host; pages the kernel opens itself (popups,
// new-tab links) get ids from kKernelPageBase upwards.
//
// Kernel -> host events ("ev"):
//   ready     {cef, chromium, pid, layer}     layer: whether `present` can work here
//   created   {page, opener?, url?, popup?}   opener is set for pages the kernel opened
//   createFailed {page}
//   closed    {page}
//   address {page, url} | title {page, title} | loading {page, loading, back, forward}
//   loadEnd {page, status} | loadError {page, code, text, url}
//   cursor    {page, type}
//   dialogOpened {page, id, type: alert|confirm|prompt|beforeunload, message, defaultPrompt, url}
//   dialogClosed {page, id}
//   fileChooser {page, mode, accept: [...]}  (always cancelled; uploads go through DevTools)
//   download  {page, id, state: started|progress|complete|cancelled, name, path, url, received, total}
//   permissionPrompt {page, id, origin, permissions: [...], media?}
//   permissionDismissed {page, id}
//   navigationBlocked {page, url, popup}
//   authRequired {page, host, scheme, realm, proxy}
//   certificateError {page, url, code}
//   crashed   {page, status, code}
//   unresponsive {page} | responsive {page}
//   findResult {page, id, count, active, final}
//   layer     {page, context, width, height, scale}  Chromium GPU CAContext id (0: unavailable,
//              use video) and the page size in device pixels; sent when either changes
//   log       {level, message}
#ifndef VEIL_BROWSER_PROTOCOL_H_
#define VEIL_BROWSER_PROTOCOL_H_

#include <cstdint>

namespace veil {

enum FrameType : uint8_t {
  kHostControl = 0x01,  // JSON object
  kHostCDP = 0x02,      // u32 page, then one DevTools JSON message
  kKernelEvent = 0x81,  // JSON object
  kKernelCDP = 0x82,    // u32 page, then one DevTools JSON message
  kKernelVideo = 0x83,  // u32 page, i64 pts_us, u8 flags, u32 width, u32 height, payload
};

// Video frame flags.
constexpr uint8_t kVideoKeyframe = 1;
constexpr uint8_t kVideoConfig = 2;  // payload: u8 NAL length size, u16 sps length, sps, u16 pps length, pps

constexpr uint32_t kMaxFrameBytes = 64u << 20;
constexpr int kKernelPageBase = 1 << 30;

}  // namespace veil

#endif  // VEIL_BROWSER_PROTOCOL_H_
