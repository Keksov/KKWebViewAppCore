/* The Cocoa and WebKit side of AppCore on macOS. See AppShell.h. */
#import "AppShell.h"

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>

static NSString *const kPopupKey = @"AppCorePopup-";
static const CGFloat kButtonWidth = 44, kBarHeight = 30;
static const CGFloat kBarIdle = 60 / 255.0; /* faint, but it can still be found */
static const CGFloat kSplashWidth = 470, kSplashHeight = 214;
static const NSUInteger kSplashRows = 5;

static ACCallbacks gCallbacks;
static NSString *gTitle;
static BOOL gEnglish, gDevMode;
static BOOL gTerminating; /* asked the page, waiting for its answer */
static BOOL gPageDone;
static int gStyle = AC_STYLE_NORMAL;

static NSString *str(const char *utf8) {
    return utf8 ? ([NSString stringWithUTF8String:utf8] ?: @"") : @"";
}

static NSString *tr(NSString *ru, NSString *en) { return gEnglish ? en : ru; }

/* Runs block on the main thread, after the current event. Not the main queue: it stands still
   while one of its own blocks waits, and leaving the app is such a wait (NSTerminateLater). */
static void later(dispatch_block_t block) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, block);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

static void onMain(dispatch_block_t block) {
    if (NSThread.isMainThread) {
        block();
    } else {
        later(block);
    }
}

/* ---------------------------------------------------------------- coordinates */

static CGFloat primaryHeight(void) {
    NSScreen *primary = NSScreen.screens.firstObject;
    return primary ? NSMaxY(primary.frame) : 0;
}

static ACRect toAC(NSRect r) {
    CGFloat h = primaryHeight();
    ACRect out = {(int32_t)lround(NSMinX(r)), (int32_t)lround(h - NSMaxY(r)),
                  (int32_t)lround(NSMaxX(r)), (int32_t)lround(h - NSMinY(r))};
    return out;
}

static NSRect fromAC(ACRect r) {
    return NSMakeRect(r.left, primaryHeight() - r.bottom, r.right - r.left, r.bottom - r.top);
}

static NSScreen *screenAtMouse(void) {
    for (NSScreen *screen in NSScreen.screens) {
        if (NSMouseInRect(NSEvent.mouseLocation, screen.frame, NO)) {
            return screen;
        }
    }
    return NSScreen.mainScreen;
}

/* The part of a screen without the menu bar and the Dock. A fullscreen kiosk hides both, and
   for a moment after it they are still reported as absent, so the last value seen before the
   kiosk is used; otherwise the normal window would grow with every switch. */
static NSMutableDictionary<NSNumber *, NSArray<NSValue *> *> *gWorkAreas;
static NSTimeInterval gWorkAreasOldUntil;

static NSRect workArea(NSScreen *screen) {
    NSNumber *number = screen.deviceDescription[@"NSScreenNumber"];
    NSArray<NSValue *> *known = gWorkAreas[number];
    BOOL hidden = gStyle == AC_STYLE_KIOSK_FULL ||
                  NSProcessInfo.processInfo.systemUptime < gWorkAreasOldUntil;
    if (hidden && known && NSEqualRects(known[0].rectValue, screen.frame)) {
        return known[1].rectValue;
    }
    if (!gWorkAreas) {
        gWorkAreas = [NSMutableDictionary new];
    }
    gWorkAreas[number] = @[ [NSValue valueWithRect:screen.frame], [NSValue valueWithRect:screen.visibleFrame] ];
    return screen.visibleFrame;
}

/* ---------------------------------------------------------------- classes */

/* Borderless windows refuse the keyboard unless told otherwise. */
@interface ACWindow : NSWindow
@end

@implementation ACWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (NSRect)constrainFrameRect:(NSRect)frame toScreen:(NSScreen *)screen {
    return gStyle == AC_STYLE_NORMAL ? [super constrainFrameRect:frame toScreen:screen] : frame;
}
@end

/* Holds the page; in fullscreen kiosk it keeps the page below a camera notch. */
@interface ACContentView : NSView
@end

@implementation ACContentView
- (BOOL)isFlipped { return YES; }
- (CGFloat)topInset {
    return gStyle == AC_STYLE_KIOSK_FULL ? self.window.screen.safeAreaInsets.top : 0;
}
- (void)layoutPage {
    NSRect area = self.bounds;
    CGFloat inset = [self topInset];
    area.origin.y += inset;
    area.size.height = MAX(0, area.size.height - inset);
    for (NSView *view in self.subviews) {
        view.frame = area;
    }
}
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    [self layoutPage];
}
@end

@interface ACBar : NSPanel
@end

/* Dragging the first button moves the main window, in fullscreen kiosk too. */
@interface ACMoveButton : NSButton
@end

@interface ACDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, WKUIDelegate,
                                  WKNavigationDelegate, WKDownloadDelegate, NSMenuItemValidation>
@property(strong) NSMutableArray<NSWindow *> *popups;
@property(strong) NSURL *lastUrl;
@property(assign) NSTimeInterval lastCrash;
@end

static ACWindow *gWindow;
static ACContentView *gContent;
static WKWebView *gPage;
static ACBar *gBar;
static ACDelegate *gDelegate;
static NSTimer *gCloseTimer;
static dispatch_source_t gSigTerm, gSigInt;

static NSPanel *gSplash;
static NSTextField *gSplashTitle;
static NSMutableArray<NSString *> *gSplashPhases;
static NSMutableArray<NSTextField *> *gSplashLabels;

/* ---------------------------------------------------------------- kiosk bar */

@implementation ACMoveButton
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)mouseDown:(NSEvent *)event {
    NSPoint start = NSEvent.mouseLocation, origin = gWindow.frame.origin;
    for (;;) {
        NSEvent *next = [self.window nextEventMatchingMask:NSEventMaskLeftMouseDragged |
                                                           NSEventMaskLeftMouseUp];
        if (next.type == NSEventTypeLeftMouseUp) {
            break;
        }
        NSPoint now = NSEvent.mouseLocation;
        [gWindow setFrameOrigin:NSMakePoint(origin.x + now.x - start.x, origin.y + now.y - start.y)];
    }
}
@end

@implementation ACBar

- (instancetype)initWithDevTools:(BOOL)devTools {
    NSUInteger count = devTools ? 5 : 4;
    NSRect frame = NSMakeRect(0, 0, kButtonWidth * count, kBarHeight);
    self = [super initWithContentRect:frame
                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (!self) {
        return nil;
    }
    self.releasedWhenClosed = NO;
    self.opaque = NO;
    self.backgroundColor = NSColor.clearColor;
    self.alphaValue = kBarIdle;
    NSView *view = [[NSView alloc] initWithFrame:frame];
    view.wantsLayer = YES;
    view.layer.backgroundColor = [NSColor colorWithWhite:0.93 alpha:1].CGColor;
    view.layer.cornerRadius = 6;
    view.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    self.contentView = view;
    self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];

    NSUInteger at = 0;
    [self add:[ACMoveButton new] symbol:@"arrow.up.and.down.and.arrow.left.and.right"
          tip:tr(@"Переместить", @"Move") action:NULL at:at++];
    [self add:[NSButton new] symbol:@"minus" tip:tr(@"Свернуть", @"Minimize")
       action:@selector(barMinimize:) at:at++];
    [self add:[NSButton new] symbol:@"square"
          tip:tr(@"Развернуть или восстановить (с Cmd — обычное окно)",
                 @"Fullscreen or restore (with Cmd: normal window)")
       action:@selector(barFull:) at:at++];
    if (devTools) {
        [self add:[NSButton new] symbol:@"chevron.left.forwardslash.chevron.right"
              tip:tr(@"Инструменты разработчика", @"Developer tools")
           action:@selector(showDevTools:) at:at++];
    }
    [self add:[NSButton new] symbol:@"xmark" tip:tr(@"Закрыть", @"Close")
       action:@selector(barClose:) at:at++];

    [view addTrackingArea:[[NSTrackingArea alloc]
                              initWithRect:NSZeroRect
                                   options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways |
                                           NSTrackingInVisibleRect
                                     owner:self
                                  userInfo:nil]];
    return self;
}

- (void)add:(NSButton *)button symbol:(NSString *)symbol tip:(NSString *)tip action:(SEL)action
         at:(NSUInteger)index {
    button.frame = NSMakeRect(kButtonWidth * index, 0, kButtonWidth, kBarHeight);
    button.bordered = NO;
    button.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tip];
    button.imagePosition = NSImageOnly;
    button.toolTip = tip;
    button.target = gDelegate;
    button.action = action;
    [self.contentView addSubview:button];
}

- (BOOL)canBecomeKeyWindow { return NO; }
- (void)fadeTo:(CGFloat)alpha {
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.25;
        self.animator.alphaValue = alpha;
    }];
}
- (void)mouseEntered:(NSEvent *)event { [self fadeTo:1]; }
- (void)mouseExited:(NSEvent *)event { [self fadeTo:kBarIdle]; }
@end

static void placeBar(void) {
    if (!gBar) {
        return;
    }
    NSRect frame = gWindow.frame;
    NSSize size = gBar.frame.size;
    [gBar setFrameOrigin:NSMakePoint(NSMidX(frame) - size.width / 2,
                                     NSMaxY(frame) - [gContent topInset] - size.height)];
}

/* The bar is a child window: it moves, hides and minimizes together with the main one. */
static void updateBar(void) {
    BOOL wanted = gStyle != AC_STYLE_NORMAL && gWindow.visible;
    if (!wanted) {
        if (gBar.parentWindow) {
            [gWindow removeChildWindow:gBar];
        }
        [gBar orderOut:nil];
        return;
    }
    if (!gBar) {
        gBar = [[ACBar alloc] initWithDevTools:gDevMode];
    }
    placeBar();
    if (!gBar.parentWindow) {
        [gWindow addChildWindow:gBar ordered:NSWindowAbove];
    }
}

/* ---------------------------------------------------------------- delegate */

@implementation ACDelegate

- (instancetype)init {
    self = [super init];
    _popups = [NSMutableArray new];
    return self;
}

/* --- leaving --- */

/* Every way out - the X, Cmd+Q, the Dock, a logout, SIGTERM - ends up here, so the page is
   always asked to write down what it has not written yet. */
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    if (gPageDone || !ac_has_page()) {
        return NSTerminateNow;
    }
    if (gTerminating) {
        return NSTerminateCancel;
    }
    gTerminating = YES;
    /* After the return: the reply must not arrive before AppKit starts waiting for it. */
    later(^{ gCallbacks.closeRequested(); });
    return NSTerminateLater;
}

- (void)applicationWillTerminate:(NSNotification *)note {
    [gCloseTimer invalidate];
    gCallbacks.willTerminate();
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return NO; }

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)app { return YES; }

- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    if (gWindow.miniaturized) {
        [gWindow deminiaturize:nil];
    }
    return NO;
}

- (void)applicationDidChangeScreenParameters:(NSNotification *)note {
    [gContent layoutPage];
    gCallbacks.screensChanged();
    placeBar();
}

- (void)closeTick:(NSTimer *)timer { gCallbacks.closeTick(); }

/* --- main window --- */

- (BOOL)windowShouldClose:(NSWindow *)window {
    if (window != gWindow) {
        return YES;
    }
    [NSApp terminate:nil];
    return NO;
}

- (void)windowWillClose:(NSNotification *)note {
    NSWindow *window = note.object;
    if (window != gWindow) {
        [window.contentView removeObserver:self forKeyPath:@"title"];
        [self.popups removeObject:window];
    }
}

- (void)windowDidMove:(NSNotification *)note { [self moved:note.object]; }
- (void)windowDidResize:(NSNotification *)note { [self moved:note.object]; }

- (void)moved:(NSWindow *)window {
    if (window != gWindow) {
        return;
    }
    placeBar();
    [self waitUntilSettled];
}

- (void)waitUntilSettled {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(settled) object:nil];
    [self performSelector:@selector(settled) withObject:nil afterDelay:0.25
                  inModes:@[ NSRunLoopCommonModes ]];
}

- (void)settled {
    if (NSEvent.pressedMouseButtons & 1) {
        [self waitUntilSettled]; /* still being dragged */
    } else if (gWindow.visible && !ac_is_native_fullscreen()) {
        gCallbacks.settled();
    }
}

/* --- menu and bar actions --- */

- (void)barMinimize:(id)sender { [gWindow miniaturize:nil]; }
- (void)barClose:(id)sender { [NSApp terminate:nil]; }
- (void)barFull:(id)sender {
    if (NSApp.currentEvent.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) {
        gCallbacks.toggleMode();
    } else {
        gCallbacks.toggleFull();
    }
}
- (void)toggleKiosk:(id)sender { gCallbacks.toggleMode(); }
- (void)showDevTools:(id)sender { ac_open_devtools(); }

- (WKWebView *)activePage {
    NSView *view = NSApp.keyWindow.contentView;
    return [view isKindOfClass:WKWebView.class] ? (WKWebView *)view : gPage;
}
- (void)reloadPage:(id)sender { [[self activePage] reload]; }
- (void)zoomPageIn:(id)sender { [self activePage].pageZoom = MIN(5, [self activePage].pageZoom * 1.1); }
- (void)zoomPageOut:(id)sender { [self activePage].pageZoom = MAX(0.25, [self activePage].pageZoom / 1.1); }
- (void)zoomPageReset:(id)sender { [self activePage].pageZoom = 1; }
- (void)closePopup:(id)sender { [NSApp.keyWindow performClose:nil]; }

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(closePopup:)) {
        return NSApp.keyWindow && NSApp.keyWindow != gWindow; /* Cmd+W never quits the app */
    }
    if (item.action == @selector(toggleKiosk:)) {
        item.state = gStyle == AC_STYLE_NORMAL ? NSControlStateValueOff : NSControlStateValueOn;
        return !ac_is_native_fullscreen();
    }
    return YES;
}

/* --- navigation --- */

- (void)webView:(WKWebView *)view
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    static NSSet<NSString *> *own;
    if (!own) {
        own = [NSSet setWithArray:@[ @"http", @"https", @"about", @"blob", @"data", @"file", @"javascript" ]];
    }
    NSURL *url = action.request.URL;
    if (action.shouldPerformDownload) {
        decide(WKNavigationActionPolicyDownload);
    } else if (url.scheme && ![own containsObject:url.scheme.lowercaseString]) {
        [NSWorkspace.sharedWorkspace openURL:url]; /* mailto: and the like */
        decide(WKNavigationActionPolicyCancel);
    } else {
        decide(WKNavigationActionPolicyAllow);
    }
}

- (void)webView:(WKWebView *)view
    decidePolicyForNavigationResponse:(WKNavigationResponse *)response
                      decisionHandler:(void (^)(WKNavigationResponsePolicy))decide {
    BOOL attachment = NO;
    if ([response.response isKindOfClass:NSHTTPURLResponse.class]) {
        NSString *value = [(NSHTTPURLResponse *)response.response
            valueForHTTPHeaderField:@"Content-Disposition"];
        attachment = [value.lowercaseString hasPrefix:@"attachment"];
    }
    decide(attachment || !response.canShowMIMEType ? WKNavigationResponsePolicyDownload
                                                   : WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)view
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error {
    BOOL cancelled = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
    BOOL download = [error.domain isEqualToString:@"WebKitErrorDomain"] && error.code == 102;
    if (cancelled || download) {
        return;
    }
    /* WKWebView leaves a blank page; say what happened and offer another try. */
    NSString *url = [error.userInfo[NSURLErrorFailingURLErrorKey] absoluteString] ?: @"";
    NSString *(^escape)(NSString *) = ^(NSString *text) {
        text = [text stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
        text = [text stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
        return [text stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
    };
    NSString *html = [NSString
        stringWithFormat:@"<meta charset=utf-8><style>:root{color-scheme:light dark}"
                         @"body{font:15px -apple-system;text-align:center;margin-top:20vh}</style>"
                         @"<h2>%@</h2><p>%@</p><p>%@</p><p><a href=\"%@\">%@</a></p>",
                         tr(@"Страница не открылась", @"The page did not open"), escape(url),
                         escape(error.localizedDescription), escape(url), tr(@"Повторить", @"Try again")];
    [view loadHTMLString:html baseURL:nil];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)view {
    if (gTerminating) {
        ac_finish_exit(); /* nobody is left to answer */
        return;
    }
    /* Once: a page that crashes again right away must not reload forever. */
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - self.lastCrash > 10) {
        [view reload];
    }
    self.lastCrash = now;
}

/* --- downloads go to ~/Downloads, as in a browser --- */

- (void)webView:(WKWebView *)view
     navigationAction:(WKNavigationAction *)action
    didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

- (void)webView:(WKWebView *)view
    navigationResponse:(WKNavigationResponse *)response
     didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

- (void)download:(WKDownload *)download
    decideDestinationUsingResponse:(NSURLResponse *)response
                 suggestedFilename:(NSString *)name
                 completionHandler:(void (^)(NSURL *))done {
    NSFileManager *files = NSFileManager.defaultManager;
    /* Until somebody answers whether the app may use ~/Downloads, the app stands still inside
       done(): so WebKit works. `-DownloadFolder <path>` names a folder without that question. */
    NSString *other = [NSUserDefaults.standardUserDefaults stringForKey:@"DownloadFolder"];
    NSURL *folder = other.length ? [NSURL fileURLWithPath:other isDirectory:YES]
                                 : [files URLForDirectory:NSDownloadsDirectory inDomain:NSUserDomainMask
                                        appropriateForURL:nil create:YES error:nil];
    name = name.lastPathComponent.length ? name.lastPathComponent : @"download";
    NSURL *target = [folder URLByAppendingPathComponent:name];
    for (int i = 2; [files fileExistsAtPath:target.path]; i++) {
        NSString *next = [NSString stringWithFormat:@"%@ %d", name.stringByDeletingPathExtension, i];
        if (name.pathExtension.length) {
            next = [next stringByAppendingPathExtension:name.pathExtension];
        }
        target = [folder URLByAppendingPathComponent:next];
    }
    [download.progress setUserInfoObject:target forKey:NSProgressFileURLKey];
    done(target);
}

- (void)downloadDidFinish:(WKDownload *)download {
    NSURL *file = download.progress.userInfo[NSProgressFileURLKey];
    if (file) { /* the Downloads stack in the Dock bounces */
        [NSDistributedNotificationCenter.defaultCenter
            postNotificationName:@"com.apple.DownloadFileFinished"
                          object:file.path];
    }
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)data {
    if (error.code == NSURLErrorCancelled) {
        return;
    }
    NSAlert *alert = [NSAlert new];
    alert.messageText = tr(@"Файл не скачался", @"The download failed");
    alert.informativeText = error.localizedDescription;
    [alert beginSheetModalForWindow:gWindow completionHandler:nil];
}

/* --- what a browser gives a page and a bare WKWebView does not --- */

- (void)webView:(WKWebView *)view
    runJavaScriptAlertPanelWithMessage:(NSString *)message
                      initiatedByFrame:(WKFrameInfo *)frame
                     completionHandler:(void (^)(void))done {
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    [alert beginSheetModalForWindow:view.window completionHandler:^(NSModalResponse r) { done(); }];
}

- (void)webView:(WKWebView *)view
    runJavaScriptConfirmPanelWithMessage:(NSString *)message
                        initiatedByFrame:(WKFrameInfo *)frame
                       completionHandler:(void (^)(BOOL))done {
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:tr(@"Отмена", @"Cancel")];
    [alert beginSheetModalForWindow:view.window
                  completionHandler:^(NSModalResponse r) { done(r == NSAlertFirstButtonReturn); }];
}

- (void)webView:(WKWebView *)view
    runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt
                              defaultText:(NSString *)text
                         initiatedByFrame:(WKFrameInfo *)frame
                        completionHandler:(void (^)(NSString *))done {
    NSAlert *alert = [NSAlert new];
    NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 300, 24)];
    input.stringValue = text ?: @"";
    alert.messageText = prompt;
    alert.accessoryView = input;
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:tr(@"Отмена", @"Cancel")];
    alert.window.initialFirstResponder = input;
    [alert beginSheetModalForWindow:view.window
                  completionHandler:^(NSModalResponse r) {
                      done(r == NSAlertFirstButtonReturn ? input.stringValue : nil);
                  }];
}

- (void)webView:(WKWebView *)view
    runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
              initiatedByFrame:(WKFrameInfo *)frame
             completionHandler:(void (^)(NSArray<NSURL *> *))done {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = parameters.allowsDirectories;
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection;
    [panel beginSheetModalForWindow:view.window
                  completionHandler:^(NSModalResponse r) {
                      done(r == NSModalResponseOK ? panel.URLs : nil);
                  }];
}

/* The local app may use the microphone without a second question; macOS itself still asks
   once per application. Any other site gets the usual prompt. */
- (void)webView:(WKWebView *)view
    requestMediaCapturePermissionForOrigin:(WKSecurityOrigin *)origin
                          initiatedByFrame:(WKFrameInfo *)frame
                                      type:(WKMediaCaptureType)type
                           decisionHandler:(void (^)(WKPermissionDecision))decide {
    BOOL local = [@[ @"localhost", @"127.0.0.1", @"::1", @"[::1]" ] containsObject:origin.host];
    decide(local ? WKPermissionDecisionGrant : WKPermissionDecisionPrompt);
}

/* --- window.screenX, outerWidth, moveTo(), resizeTo() ---
   Not in the public WKUIDelegate: without the first method a page reads zeros and cannot place
   a popup next to itself. If WebKit drops them, that is all that is lost. */

- (void)_webView:(WKWebView *)view getWindowFrameWithCompletionHandler:(void (^)(CGRect))done {
    done(view.window.frame);
}

- (void)_webView:(WKWebView *)view setWindowFrame:(CGRect)frame {
    if (view != gPage) { /* the main window has modes and a remembered layout */
        [view.window setFrame:frame display:YES];
        [self pullOnScreen:view.window];
    }
}

/* --- window.open(): a plain native window --- */

- (WKWebView *)webView:(WKWebView *)opener
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)action
                    windowFeatures:(WKWindowFeatures *)features {
    /* The __appcore* hooks belong to the main page only. */
    configuration.userContentController = [WKUserContentController new];
    NSRect visible = (opener.window.screen ?: NSScreen.mainScreen).visibleFrame;
    CGFloat width = features.width ? features.width.doubleValue : 1024;
    CGFloat height = features.height ? features.height.doubleValue : 768;
    NSRect content = NSMakeRect(NSMidX(visible) - width / 2, NSMidY(visible) - height / 2, width, height);

    NSWindow *window = [[NSWindow alloc]
        initWithContentRect:content
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    window.releasedWhenClosed = NO;
    window.delegate = self;
    window.title = gTitle;
    WKWebView *view = [[WKWebView alloc] initWithFrame:content configuration:configuration];
    view.UIDelegate = self;
    view.navigationDelegate = self;
    if (@available(macOS 13.3, *)) {
        view.inspectable = gDevMode;
    }
    window.contentView = view;
    [view addObserver:self forKeyPath:@"title" options:0 context:NULL];
    [self.popups addObject:window];
    if (features.x && features.y) {
        [window setFrameTopLeftPoint:NSMakePoint(features.x.doubleValue,
                                                 primaryHeight() - features.y.doubleValue)];
    }

    /* A named popup comes back where the user left it. Only the page knows the name. */
    [view evaluateJavaScript:@"window.name"
           completionHandler:^(id name, NSError *error) {
               if (![self.popups containsObject:window]) {
                   return;
               }
               if ([name isKindOfClass:NSString.class] && [name length] && ![name hasPrefix:@"_"]) {
                   NSString *key = [kPopupKey stringByAppendingString:name];
                   [window setFrameUsingName:key];
                   [window setFrameAutosaveName:key];
               }
               [self pullOnScreen:window];
               [window makeKeyAndOrderFront:nil];
           }];
    return view;
}

/* A window left on a display that is gone would open where nobody can see it. */
- (void)pullOnScreen:(NSWindow *)window {
    for (NSScreen *screen in NSScreen.screens) {
        NSRect seen = NSIntersectionRect(window.frame, screen.visibleFrame);
        if (NSWidth(seen) >= 120 && NSHeight(seen) >= 60) {
            return;
        }
    }
    NSRect area = (gWindow.screen ?: NSScreen.mainScreen).visibleFrame, frame = window.frame;
    frame.size.width = MIN(NSWidth(frame), NSWidth(area));
    frame.size.height = MIN(NSHeight(frame), NSHeight(area));
    frame.origin = NSMakePoint(NSMidX(area) - NSWidth(frame) / 2, NSMidY(area) - NSHeight(frame) / 2);
    [window setFrame:frame display:NO];
}

- (void)webViewDidClose:(WKWebView *)view {
    if (view != gPage) { /* the main page leaves through __appcoreExit, as on Windows */
        [view.window close];
    }
}

- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change
                       context:(void *)context {
    WKWebView *view = object;
    if (view.title.length) {
        view.window.title = view.title;
    }
}

@end

/* ---------------------------------------------------------------- menu */

static NSMenuItem *item(NSMenu *menu, NSString *title, SEL action, NSString *key,
                        NSEventModifierFlags flags) {
    NSMenuItem *entry = [menu addItemWithTitle:title action:action keyEquivalent:key];
    entry.keyEquivalentModifierMask = flags;
    return entry;
}

static NSMenu *submenu(NSMenu *bar, NSString *title) {
    NSMenuItem *holder = [bar addItemWithTitle:title action:NULL keyEquivalent:@""];
    holder.submenu = [[NSMenu alloc] initWithTitle:title];
    return holder.submenu;
}

/* Without a menu Cmd+C, Cmd+V and Cmd+Q do nothing. */
static void buildMenu(void) {
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand, shift = NSEventModifierFlagShift,
                               opt = NSEventModifierFlagOption, ctrl = NSEventModifierFlagControl;
    NSMenu *bar = [NSMenu new];

    NSMenu *app = submenu(bar, gTitle);
    item(app, [tr(@"О программе ", @"About ") stringByAppendingString:gTitle],
         @selector(orderFrontStandardAboutPanel:), @"", 0);
    [app addItem:NSMenuItem.separatorItem];
    item(app, [tr(@"Скрыть ", @"Hide ") stringByAppendingString:gTitle], @selector(hide:), @"h", cmd);
    item(app, tr(@"Скрыть остальные", @"Hide Others"), @selector(hideOtherApplications:), @"h", cmd | opt);
    item(app, tr(@"Показать все", @"Show All"), @selector(unhideAllApplications:), @"", 0);
    [app addItem:NSMenuItem.separatorItem];
    item(app, [tr(@"Завершить ", @"Quit ") stringByAppendingString:gTitle], @selector(terminate:), @"q", cmd);

    NSMenu *edit = submenu(bar, tr(@"Правка", @"Edit"));
    item(edit, tr(@"Отменить", @"Undo"), @selector(undo:), @"z", cmd);
    item(edit, tr(@"Повторить", @"Redo"), @selector(redo:), @"z", cmd | shift);
    [edit addItem:NSMenuItem.separatorItem];
    item(edit, tr(@"Вырезать", @"Cut"), @selector(cut:), @"x", cmd);
    item(edit, tr(@"Копировать", @"Copy"), @selector(copy:), @"c", cmd);
    item(edit, tr(@"Вставить", @"Paste"), @selector(paste:), @"v", cmd);
    item(edit, tr(@"Вставить без оформления", @"Paste as Plain Text"), @selector(pasteAsPlainText:), @"v",
         cmd | shift);
    item(edit, tr(@"Выбрать все", @"Select All"), @selector(selectAll:), @"a", cmd);

    NSMenu *view = submenu(bar, tr(@"Вид", @"View"));
    item(view, tr(@"Обновить страницу", @"Reload Page"), @selector(reloadPage:), @"r", cmd);
    [view addItem:NSMenuItem.separatorItem];
    item(view, tr(@"Крупнее", @"Zoom In"), @selector(zoomPageIn:), @"+", cmd);
    item(view, tr(@"Мельче", @"Zoom Out"), @selector(zoomPageOut:), @"-", cmd);
    item(view, tr(@"Обычный размер", @"Actual Size"), @selector(zoomPageReset:), @"0", cmd);
    [view addItem:NSMenuItem.separatorItem];
    item(view, tr(@"Режим киоска", @"Kiosk Mode"), @selector(toggleKiosk:), @"k", cmd | ctrl);
    item(view, tr(@"На весь экран", @"Full Screen"), @selector(toggleFullScreen:), @"f", cmd | ctrl);
    if (gDevMode) {
        [view addItem:NSMenuItem.separatorItem];
        item(view, tr(@"Инструменты разработчика", @"Developer Tools"), @selector(showDevTools:), @"i",
             cmd | opt);
    }

    NSMenu *window = submenu(bar, tr(@"Окно", @"Window"));
    item(window, tr(@"Свернуть", @"Minimize"), @selector(performMiniaturize:), @"m", cmd);
    item(window, tr(@"Изменить масштаб", @"Zoom"), @selector(performZoom:), @"", 0);
    item(window, tr(@"Закрыть окно", @"Close Window"), @selector(closePopup:), @"w", cmd);

    for (NSMenuItem *holder in bar.itemArray) {
        for (NSMenuItem *entry in holder.submenu.itemArray) {
            if (entry.action && [gDelegate respondsToSelector:entry.action]) {
                entry.target = gDelegate;
            }
        }
    }
    NSApp.mainMenu = bar;
    NSApp.windowsMenu = window;
}

/* ---------------------------------------------------------------- application */

static dispatch_source_t quitOnSignal(int number) {
    signal(number, SIG_IGN);
    dispatch_source_t source =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)number, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{ later(^{ [NSApp terminate:nil]; }); });
    dispatch_resume(source);
    return source;
}

void ac_init(const ACCallbacks *callbacks, const char *title, int english, int devMode) {
    gCallbacks = *callbacks;
    gTitle = str(title);
    gEnglish = english != 0;
    gDevMode = devMode != 0;
    signal(SIGPIPE, SIG_IGN);
    /* Our "-config file" is not a document to open. */
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"NSTreatUnknownArgumentsAsOpen" : @"NO"}];
    [NSApplication sharedApplication];
    gDelegate = [ACDelegate new];
    NSApp.delegate = gDelegate;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    buildMenu();
    gSigTerm = quitOnSignal(SIGTERM);
    gSigInt = quitOnSignal(SIGINT);
}

static void setIcon(NSImage *image) {
    if (image.valid) {
        NSApp.applicationIconImage = image;
    }
}

void ac_set_icon_file(const char *path) {
    setIcon([[NSImage alloc] initWithContentsOfFile:str(path)]);
}

void ac_set_icon_base64(const char *base64) {
    NSData *data = [[NSData alloc] initWithBase64EncodedString:str(base64)
                                                       options:NSDataBase64DecodingIgnoreUnknownCharacters];
    setIcon(data.length ? [[NSImage alloc] initWithData:data] : nil);
}

void ac_fail(const char *message) {
    NSString *text = str(message);
    void (^show)(void) = ^{
        ac_splash_stop();
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert *alert = [NSAlert new];
        alert.alertStyle = NSAlertStyleCritical;
        alert.messageText = gTitle;
        alert.informativeText = text;
        [alert runModal];
        gCallbacks.willTerminate();
        exit(1);
    };
    if (NSThread.isMainThread) {
        show();
    } else {
        dispatch_sync(dispatch_get_main_queue(), show);
    }
}

void ac_finish_exit(void) {
    /* Never from inside a WebKit callback: let it unwind first. */
    later(^{
        if (gPageDone) {
            return;
        }
        gPageDone = YES;
        if (gTerminating) {
            [NSApp replyToApplicationShouldTerminate:YES];
        } else {
            [NSApp terminate:nil];
        }
    });
}

int ac_is_terminating(void) { return gTerminating || gPageDone; }

void ac_start_close_ticks(int intervalMs) {
    [gCloseTimer invalidate];
    gCloseTimer = [NSTimer timerWithTimeInterval:intervalMs / 1000.0 target:gDelegate
                                        selector:@selector(closeTick:) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:gCloseTimer forMode:NSRunLoopCommonModes];
}

/* ---------------------------------------------------------------- main window */

void *ac_create_window(void) {
    gWindow = [[ACWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 1024, 768)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    gWindow.releasedWhenClosed = NO;
    gWindow.restorable = NO; /* the layout is kept by AppCore itself, per display */
    gWindow.tabbingMode = NSWindowTabbingModeDisallowed;
    gWindow.delegate = gDelegate;
    gWindow.title = gTitle;
    [gWindow center];
    return (__bridge void *)gWindow;
}

void ac_adopt_webview(void *wkWebView) {
    gPage = (__bridge WKWebView *)wkWebView;
    gPage.UIDelegate = gDelegate;
    gPage.navigationDelegate = gDelegate;
    /* The library put its own view into the window; it moves into ours. */
    NSView *holder = gWindow.contentView;
    gContent = [[ACContentView alloc] initWithFrame:holder.frame];
    gContent.wantsLayer = YES;
    gContent.layer.backgroundColor = NSColor.blackColor.CGColor;
    gWindow.contentView = gContent;
    [gContent addSubview:holder];
    [gContent layoutPage];
    gPage.frame = holder.bounds;
}

void ac_show_window(void) {
    [NSApp activateIgnoringOtherApps:YES];
    [gWindow makeKeyAndOrderFront:nil];
    [gContent layoutPage]; /* the window knows its display, and the notch, only now */
    [gWindow makeFirstResponder:gPage];
    updateBar();
    if (gSplash) {
        [gSplash orderFrontRegardless];
    }
}

void ac_set_style(int style) {
    NSWindowStyleMask mask = NSWindowStyleMaskMiniaturizable;
    for (NSScreen *screen in NSScreen.screens) {
        workArea(screen); /* remember it before the Dock goes */
    }
    if (gStyle == AC_STYLE_KIOSK_FULL && style != AC_STYLE_KIOSK_FULL) {
        gWorkAreasOldUntil = NSProcessInfo.processInfo.systemUptime + 2;
    }
    gStyle = style;
    if (style == AC_STYLE_NORMAL) {
        mask |= NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable;
    } else if (style == AC_STYLE_KIOSK_RESTORED) {
        mask |= NSWindowStyleMaskResizable;
    }
    /* Applies while the app is active, so other programs keep their menu bar and Dock. */
    NSApp.presentationOptions = style == AC_STYLE_KIOSK_FULL
                                    ? NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar
                                    : NSApplicationPresentationDefault;
    gWindow.styleMask = mask;
    gWindow.collectionBehavior = style == AC_STYLE_NORMAL ? NSWindowCollectionBehaviorFullScreenPrimary
                                                          : NSWindowCollectionBehaviorFullScreenNone;
    gWindow.title = gTitle;
    [gContent layoutPage];
    [gWindow makeFirstResponder:gPage];
    updateBar();
}

void ac_get_rect(ACRect *rect) { *rect = toAC(gWindow.frame); }

void ac_set_rect(const ACRect *rect) {
    [gWindow setFrame:fromAC(*rect) display:YES];
    [gContent layoutPage];
    placeBar();
}

int ac_is_zoomed(void) { return gStyle == AC_STYLE_NORMAL && gWindow.zoomed; }

void ac_set_zoomed(int zoomed) {
    if (gWindow.zoomed != (zoomed != 0)) {
        [gWindow zoom:nil];
    }
}

int ac_is_native_fullscreen(void) { return (gWindow.styleMask & NSWindowStyleMaskFullScreen) != 0; }

int ac_has_page(void) { return gPage.URL != nil; }

/* WKWebView has no public call for this; Safari's Develop menu is the documented way. */
void ac_open_devtools(void) {
    SEL inspectorOf = NSSelectorFromString(@"_inspector"), show = NSSelectorFromString(@"show");
    WKWebView *page = [gDelegate activePage];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    if ([page respondsToSelector:inspectorOf]) {
        id inspector = [page performSelector:inspectorOf];
        if ([inspector respondsToSelector:show]) {
            [inspector performSelector:show];
        }
    }
#pragma clang diagnostic pop
}

/* ---------------------------------------------------------------- screens */

int ac_screen_count(void) { return (int)NSScreen.screens.count; }

int ac_screen_info(int index, char *key, int keySize, ACRect *frame, ACRect *work) {
    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (index < 0 || index >= (int)screens.count) {
        return 0;
    }
    NSScreen *screen = screens[(NSUInteger)index];
    CGDirectDisplayID display = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display); /* survives reconnects */
    NSString *name = uuid ? CFBridgingRelease(CFUUIDCreateString(NULL, uuid)) : @"unknown";
    if (uuid) {
        CFRelease(uuid);
    }
    snprintf(key, (size_t)keySize, "%s", name.UTF8String);
    *frame = toAC(screen.frame);
    *work = toAC(workArea(screen));
    return 1;
}

int ac_screen_of_window(void) {
    NSScreen *screen = gWindow.screen;
    NSUInteger index = screen ? [NSScreen.screens indexOfObject:screen] : NSNotFound;
    return index == NSNotFound ? -1 : (int)index;
}

/* ---------------------------------------------------------------- splash */

static NSTextField *splashLabel(CGFloat top, CGFloat size, NSFontWeight weight) {
    NSTextField *label = [NSTextField labelWithString:@""];
    label.font = [NSFont systemFontOfSize:size weight:weight];
    label.textColor = NSColor.whiteColor;
    label.frame = NSMakeRect(72, kSplashHeight - top - size * 1.5, kSplashWidth - 96, size * 1.5);
    [gSplash.contentView addSubview:label];
    return label;
}

static void drawSplashPhases(void) {
    NSUInteger count = gSplashPhases.count;
    NSUInteger first = count > kSplashRows ? count - kSplashRows : 0;
    for (NSUInteger row = 0; row < kSplashRows; row++) {
        NSTextField *label = gSplashLabels[row];
        NSUInteger at = first + row;
        BOOL active = at + 1 == count;
        label.stringValue = at < count ? [NSString stringWithFormat:@"%@ %@", active ? @"•  " : @"✓ ",
                                                                    gSplashPhases[at]]
                                       : @"";
        label.textColor = active ? NSColor.whiteColor : [NSColor colorWithWhite:0.6 alpha:1];
    }
    [gSplash displayIfNeeded];
}

void ac_splash_start(const char *title) {
    NSString *text = str(title);
    onMain(^{
        if (gSplash) {
            return;
        }
        NSRect area = screenAtMouse().frame;
        NSRect frame = NSMakeRect(NSMidX(area) - kSplashWidth / 2, NSMidY(area) - kSplashHeight / 2,
                                  kSplashWidth, kSplashHeight);
        gSplash = [[NSPanel alloc]
            initWithContentRect:frame
                      styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                        backing:NSBackingStoreBuffered
                          defer:NO];
        gSplash.releasedWhenClosed = NO;
        gSplash.hidesOnDeactivate = NO;
        gSplash.level = NSFloatingWindowLevel;
        gSplash.opaque = NO;
        gSplash.backgroundColor = NSColor.clearColor;
        gSplash.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        gSplash.contentView.wantsLayer = YES;
        gSplash.contentView.layer.backgroundColor = [NSColor colorWithWhite:30 / 255.0 alpha:1].CGColor;
        gSplash.contentView.layer.cornerRadius = 12;

        NSProgressIndicator *spinner =
            [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(24, kSplashHeight - 58, 32, 32)];
        spinner.style = NSProgressIndicatorStyleSpinning;
        [gSplash.contentView addSubview:spinner];
        [spinner startAnimation:nil];

        gSplashTitle = splashLabel(24, 22, NSFontWeightBold);
        gSplashTitle.stringValue = text;
        gSplashPhases = [NSMutableArray new];
        gSplashLabels = [NSMutableArray new];
        for (NSUInteger row = 0; row < kSplashRows; row++) {
            [gSplashLabels addObject:splashLabel(74 + 25 * row, 14, NSFontWeightRegular)];
        }
        [gSplash orderFrontRegardless];
        [gSplash display];
        [CATransaction flush]; /* on screen now: the run loop has not started yet */
    });
}

void ac_splash_title(const char *title) {
    NSString *text = str(title);
    onMain(^{ gSplashTitle.stringValue = text; });
}

void ac_splash_phase(const char *phase) {
    NSString *text = str(phase);
    onMain(^{
        [gSplashPhases addObject:text];
        drawSplashPhases();
    });
}

void ac_splash_stop(void) {
    onMain(^{
        [gSplash orderOut:nil];
        gSplash = nil;
        gSplashTitle = nil;
        gSplashLabels = nil;
        gSplashPhases = nil;
    });
}
