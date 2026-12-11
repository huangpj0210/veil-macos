#include "presenter.h"

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <dispatch/dispatch.h>
#include <objc/message.h>

#include <algorithm>
#include <cmath>
#include <vector>

@protocol VeilLayerHostRead <NSObject>
@property(readonly) uint32_t contextId;
@end

@interface VeilPageWindow : NSWindow
@property(nonatomic) BOOL veilVisible;
@property(nonatomic) BOOL veilFocused;
@property(nonatomic) CGFloat preferredScale;
@end

@implementation VeilPageWindow

- (BOOL)canBecomeKeyWindow {
  return NO;
}

- (BOOL)canBecomeMainWindow {
  return NO;
}

- (BOOL)isKeyWindow {
  return self.veilFocused;
}

- (BOOL)isMainWindow {
  return self.veilFocused;
}

- (NSWindowOcclusionState)occlusionState {
  return self.veilVisible ? NSWindowOcclusionStateVisible : 0;
}

- (NSScreen*)screen {
  if (self.preferredScale >= 1.0) {
    for (NSScreen* candidate in [NSScreen screens]) {
      if (std::abs(candidate.backingScaleFactor - self.preferredScale) < 0.01) {
        return candidate;
      }
    }
  }
  NSScreen* base = [super screen];
  if (base) return base;
  NSScreen* main = [NSScreen mainScreen];
  if (main) return main;
  return [NSScreen screens].firstObject;
}

@end

namespace {

struct ObservedBinding {
  id object = nil;
  NSString* key_path = nil;
};

uint32_t ReadContextID(CALayer* layer) {
  if (!layer) return 0;
  SEL sel = @selector(contextId);
  if (![layer respondsToSelector:sel]) return 0;
  return ((uint32_t(*)(id, SEL))objc_msgSend)(layer, sel);
}

Class LayerHostClass() {
  static Class cls = NSClassFromString(@"CALayerHost");
  return cls;
}

NSView* FindFirstResponderTarget(NSView* root) {
  if (!root || root.isHidden) return nil;
  NSArray<NSView*>* subviews = [root.subviews copy];
  for (NSView* sub in [subviews reverseObjectEnumerator]) {
    if (NSView* found = FindFirstResponderTarget(sub)) return found;
  }
  return root.acceptsFirstResponder ? root : nil;
}

}  // namespace

@interface VeilLayerTreeObserver : NSObject
- (instancetype)initWithCallback:(void (^)(uint32_t contextID, CALayer* hostLayer))callback;
- (void)attachToRootView:(NSView*)rootView;
- (void)scan;
- (void)invalidate;
@end

@implementation VeilLayerTreeObserver {
  __weak NSView* rootView_;
  void (^callback_)(uint32_t, CALayer*);
  std::vector<ObservedBinding> bindings_;
  dispatch_source_t timer_;
  uint64_t pollStartNs_;
  uint64_t pollIntervalNs_;
  BOOL scanScheduled_;
  BOOL invalidated_;
  uint32_t lastContextID_;
  __weak CALayer* lastHostLayer_;
}

- (instancetype)initWithCallback:(void (^)(uint32_t contextID, CALayer* hostLayer))callback {
  self = [super init];
  if (self) {
    callback_ = [callback copy];
  }
  return self;
}

- (void)dealloc {
  [self invalidate];
}

- (void)attachToRootView:(NSView*)rootView {
  rootView_ = rootView;
  [self scan];
  if (lastContextID_ == 0 && !invalidated_) {
    [self startTimerWithIntervalNs:16000000ULL];
  }
}

- (void)clearBindings {
  for (const auto& binding : bindings_) {
    if (binding.object && binding.key_path) {
      [binding.object removeObserver:self forKeyPath:binding.key_path context:nullptr];
    }
  }
  bindings_.clear();
}

- (void)addObserverTo:(id)object keyPath:(NSString*)keyPath {
  if (!object || !keyPath) return;
  for (const auto& existing : bindings_) {
    if (existing.object == object && [existing.key_path isEqualToString:keyPath]) return;
  }
  [object addObserver:self forKeyPath:keyPath options:0 context:nullptr];
  bindings_.push_back({object, keyPath});
}

- (void)stopTimer {
  if (timer_) {
    dispatch_source_cancel(timer_);
    timer_ = nil;
  }
}

- (void)startTimerWithIntervalNs:(uint64_t)intervalNs {
  if (invalidated_) return;
  if (timer_ && pollIntervalNs_ == intervalNs) return;
  [self stopTimer];
  if (pollStartNs_ == 0) pollStartNs_ = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  pollIntervalNs_ = intervalNs;
  __weak VeilLayerTreeObserver* weakSelf = self;
  dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(source, dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(intervalNs)), intervalNs,
                            intervalNs / 4);
  dispatch_source_set_event_handler(source, ^{
    VeilLayerTreeObserver* strongSelf = weakSelf;
    if (!strongSelf) return;
    [strongSelf onPollTimer];
  });
  timer_ = source;
  dispatch_resume(source);
}

- (void)onPollTimer {
  if (invalidated_) {
    [self stopTimer];
    return;
  }
  [self scan];
  if (lastContextID_ != 0) {
    [self stopTimer];
    return;
  }
  uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - pollStartNs_;
  if (elapsed >= 2000000000ULL && pollIntervalNs_ < 250000000ULL) {
    [self startTimerWithIntervalNs:250000000ULL];
  }
}

- (void)scheduleScan {
  if (invalidated_ || scanScheduled_) return;
  scanScheduled_ = YES;
  __weak VeilLayerTreeObserver* weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    VeilLayerTreeObserver* strongSelf = weakSelf;
    if (!strongSelf || strongSelf->invalidated_) return;
    strongSelf->scanScheduled_ = NO;
    [strongSelf scan];
  });
}

- (void)observeValueForKeyPath:(NSString*)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id>*)change
                       context:(void*)context {
  (void)keyPath;
  (void)object;
  (void)change;
  (void)context;
  [self scheduleScan];
}

- (void)traverseLayer:(CALayer*)layer
             hostClass:(Class)hostClass
            foundLayer:(CALayer* __strong*)foundLayer
          foundContext:(uint32_t*)foundContext {
  if (!layer) return;
  [self addObserverTo:layer keyPath:@"sublayers"];
  if (hostClass && [layer isKindOfClass:hostClass]) {
    [self addObserverTo:layer keyPath:@"contextId"];
    uint32_t cid = ReadContextID(layer);
    if (cid != 0 && *foundContext == 0) {
      *foundContext = cid;
      *foundLayer = layer;
    }
  }
  NSArray<CALayer*>* sublayers = [layer.sublayers copy];
  for (CALayer* sub in sublayers) {
    [self traverseLayer:sub hostClass:hostClass foundLayer:foundLayer foundContext:foundContext];
  }
}

- (void)traverseView:(NSView*)view
           hostClass:(Class)hostClass
          foundLayer:(CALayer* __strong*)foundLayer
        foundContext:(uint32_t*)foundContext {
  if (!view) return;
  [self addObserverTo:view keyPath:@"subviews"];
  [self addObserverTo:view keyPath:@"layer"];
  if (view.layer) {
    [self traverseLayer:view.layer hostClass:hostClass foundLayer:foundLayer foundContext:foundContext];
  }
  NSArray<NSView*>* subviews = [view.subviews copy];
  for (NSView* sub in subviews) {
    [self traverseView:sub hostClass:hostClass foundLayer:foundLayer foundContext:foundContext];
  }
}

- (void)scan {
  if (invalidated_) return;
  NSView* root = rootView_;
  if (!root) {
    [self clearBindings];
    return;
  }

  [self clearBindings];
  Class hostClass = LayerHostClass();
  CALayer* foundLayer = nil;
  uint32_t foundContext = 0;
  [self traverseView:root hostClass:hostClass foundLayer:&foundLayer foundContext:&foundContext];

  if (foundContext != 0) {
    [self stopTimer];
  } else if (!timer_) {
    pollStartNs_ = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    [self startTimerWithIntervalNs:16000000ULL];
  }

  BOOL changed = (foundContext != lastContextID_) || (foundLayer != lastHostLayer_);
  lastContextID_ = foundContext;
  lastHostLayer_ = foundLayer;
  if (changed && callback_) {
    callback_(foundContext, foundLayer);
  }
}

- (void)invalidate {
  if (invalidated_) return;
  invalidated_ = YES;
  [self stopTimer];
  [self clearBindings];
  callback_ = nil;
  rootView_ = nil;
  lastHostLayer_ = nil;
}

@end

namespace veil {

struct PageWindowHost::Impl {
  VeilPageWindow* window = nil;
  NSView* host_view = nil;
  __weak NSView* browser_view = nil;
  VeilLayerTreeObserver* observer = nil;
  __weak CALayer* discovered_host_layer = nil;
  __weak NSResponder* last_focused_responder = nil;
  uint32_t context_id = 0;
  double scale = 1.0;
  int width = 1280;
  int height = 800;
  bool presenting = false;
  bool closed = false;
};

bool PageWindowHost::Supported() {
  Class cls = LayerHostClass();
  return cls && [cls instancesRespondToSelector:@selector(contextId)];
}

PageWindowHost::PageWindowHost() : impl_(std::make_unique<Impl>()) {}

PageWindowHost::~PageWindowHost() { CloseWindow(); }

void PageWindowHost::PrepareWindow(CefWindowInfo& window_info, int width, int height, double scale) {
  impl_->width = std::max(1, width);
  impl_->height = std::max(1, height);
  impl_->scale = scale >= 1.0 ? scale : 1.0;
  impl_->closed = false;

  NSRect rect = NSMakeRect(0, 0, impl_->width, impl_->height);
  VeilPageWindow* window = [[VeilPageWindow alloc] initWithContentRect:rect
                                                             styleMask:NSWindowStyleMaskBorderless
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
  window.releasedWhenClosed = NO;
  window.hasShadow = NO;
  window.opaque = NO;
  window.backgroundColor = [NSColor clearColor];
  window.ignoresMouseEvents = YES;
  window.sharingType = NSWindowSharingNone;
  window.hidesOnDeactivate = NO;
  window.veilVisible = YES;
  window.veilFocused = YES;
  window.preferredScale = impl_->scale;
  window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                              NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorTransient;

  NSView* host_view = [[NSView alloc] initWithFrame:rect];
  host_view.wantsLayer = YES;
  host_view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  window.contentView = host_view;

  impl_->window = window;
  impl_->host_view = host_view;

  window_info.SetAsChild(CAST_NSVIEW_TO_CEF_WINDOW_HANDLE(host_view), CefRect(0, 0, impl_->width, impl_->height));
  window_info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
}

void PageWindowHost::AttachBrowserView(NSView* browser_view) {
  if (!impl_ || impl_->closed || !impl_->host_view) return;
  impl_->browser_view = browser_view;
  if (browser_view) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    browser_view.frame = impl_->host_view.bounds;
    browser_view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [CATransaction commit];
  }
  if (impl_->window && impl_->window.veilFocused) {
    EnsureFocused();
  }

  if (impl_->observer) {
    [impl_->observer invalidate];
    impl_->observer = nil;
  }

  PageWindowHost* raw_self = this;
  impl_->observer = [[VeilLayerTreeObserver alloc] initWithCallback:^(uint32_t contextID, CALayer* hostLayer) {
    if (!raw_self || !raw_self->impl_ || raw_self->impl_->closed) return;
    uint32_t prev = raw_self->impl_->context_id;
    raw_self->impl_->context_id = contextID;
    raw_self->impl_->discovered_host_layer = hostLayer;
    if (prev != contextID && raw_self->on_context_changed) {
      raw_self->on_context_changed(contextID);
    }
  }];
  [impl_->observer attachToRootView:impl_->host_view];
}

uint32_t PageWindowHost::context_id() const { return impl_ ? impl_->context_id : 0; }

double PageWindowHost::effective_scale() const {
  if (!impl_) return 1.0;
  if (impl_->window) {
    NSScreen* screen = impl_->window.screen;
    if (screen && screen.backingScaleFactor >= 1.0) {
      return screen.backingScaleFactor;
    }
  }
  return impl_->scale >= 1.0 ? impl_->scale : 1.0;
}

void PageWindowHost::Resize(int width, int height, double scale) {
  if (!impl_ || impl_->closed) return;
  int next_width = std::max(1, width);
  int next_height = std::max(1, height);
  double next_scale = scale >= 1.0 ? scale : impl_->scale;
  if (next_width == impl_->width && next_height == impl_->height &&
      std::abs(next_scale - impl_->scale) < 0.001) {
    return;
  }
  impl_->width = next_width;
  impl_->height = next_height;
  impl_->scale = next_scale;
  if (impl_->window) {
    impl_->window.preferredScale = impl_->scale;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [impl_->window setContentSize:NSMakeSize(impl_->width, impl_->height)];
    NSRect bounds = NSMakeRect(0, 0, impl_->width, impl_->height);
    if (impl_->host_view) impl_->host_view.frame = bounds;
    if (NSView* browser_view = impl_->browser_view) browser_view.frame = bounds;
    [CATransaction commit];
    [CATransaction flush];
  }
  if (impl_->observer && (impl_->context_id == 0 || impl_->discovered_host_layer == nil)) {
    [impl_->observer scan];
  }
}

void PageWindowHost::SetVisible(bool visible) {
  if (!impl_ || impl_->closed || !impl_->window) return;
  impl_->window.veilVisible = visible ? YES : NO;
  [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidChangeOcclusionStateNotification
                                                      object:impl_->window];
}

void PageWindowHost::SetFocused(bool focused) {
  if (!impl_ || impl_->closed || !impl_->window) return;
  if (focused) {
    EnsureFocused();
    return;
  }
  if (!impl_->window.veilFocused) return;
  impl_->window.veilFocused = NO;
  impl_->last_focused_responder = nil;
  [[NSNotificationCenter defaultCenter]
      postNotificationName:NSWindowDidResignKeyNotification
                    object:impl_->window];
}

bool PageWindowHost::EnsureFocused() {
  if (!impl_ || impl_->closed || !impl_->window) return false;
  if (!impl_->window.veilVisible) {
    impl_->window.veilVisible = YES;
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidChangeOcclusionStateNotification
                                                        object:impl_->window];
  }
  BOOL was_focused = impl_->window.veilFocused;
  // Mark key/main before makeFirstResponder: so RenderWidgetHostViewCocoa sees
  // [window isKeyWindow] == YES inside becomeFirstResponder.
  impl_->window.veilFocused = YES;
  NSView* target = FindFirstResponderTarget(impl_->browser_view);
  if (target && impl_->window.firstResponder != target) {
    [impl_->window makeFirstResponder:target];
  }
  NSResponder* responder = impl_->window.firstResponder;
  BOOL changed = !was_focused || (responder != impl_->last_focused_responder);
  impl_->last_focused_responder = responder;
  if (changed) {
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidBecomeKeyNotification
                                                        object:impl_->window];
    [[NSNotificationCenter defaultCenter] postNotificationName:NSWindowDidBecomeMainNotification
                                                        object:impl_->window];
  }
  return changed ? true : false;
}

void PageWindowHost::SetPresenting(bool on) {
  if (!impl_ || impl_->closed) return;
  impl_->presenting = on;
  if (on && impl_->observer) {
    [impl_->observer scan];
  }
}

void PageWindowHost::CloseWindow() {
  if (!impl_ || impl_->closed) return;
  impl_->closed = true;
  on_context_changed = nullptr;
  impl_->context_id = 0;
  impl_->discovered_host_layer = nil;
  if (impl_->observer) {
    [impl_->observer invalidate];
    impl_->observer = nil;
  }
  impl_->browser_view = nil;
  if (impl_->window) {
    impl_->window.delegate = nil;
    [impl_->window close];
    impl_->window = nil;
  }
  impl_->host_view = nil;
}

}  // namespace veil
