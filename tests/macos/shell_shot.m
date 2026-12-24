/* shell_shot <folder> - draws the splash, the kiosk bar and the window frames into PNG files
   with the real shell code, for a look at them without a screen recording permission. */
#import "AppShell.h"
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>

static NSString *gFolder;
static void nothing(void) {}

static void shot(NSWindow *window, NSString *name) {
    NSView *view = window.contentView.superview ?: window.contentView;
    NSBitmapImageRep *image = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:image];
    [[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
        writeToFile:[gFolder stringByAppendingPathComponent:name] atomically:YES];
    printf("%s %s style=%lu alpha=%.2f visible=%d level=%ld\n", name.UTF8String,
           NSStringFromRect(window.frame).UTF8String, (unsigned long)window.styleMask,
           window.alphaValue, window.visible, (long)window.level);
}

static NSWindow *panel(CGFloat height) {
    for (NSWindow *w in NSApp.windows)
        if (w.visible && fabs(w.frame.size.height - height) < 1) return w;
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        gFolder = @(argv[argc - 1]);
        ACCallbacks calls = {nothing, nothing, nothing, nothing, nothing, nothing, nothing};
        ac_init(&calls, "Проверка", 0, 1);
        ac_splash_start("Запуск…");
        ac_splash_phase("Сборка интерфейса");
        ac_splash_phase("Запуск сервера");
        ac_splash_phase("Ожидание готовности");
        NSWindow *window = (__bridge NSWindow *)ac_create_window();
        WKWebView *page = [[WKWebView alloc] initWithFrame:window.contentView.bounds];
        window.contentView = [[NSView alloc] initWithFrame:window.contentView.bounds];
        [window.contentView addSubview:page];
        ac_adopt_webview((__bridge void *)page);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            shot(panel(214), @"splash.png");
            ac_splash_stop();
            ac_show_window();
            shot(window, @"normal.png");
            ac_set_style(AC_STYLE_KIOSK_RESTORED);
            shot(window, @"kiosk-restored.png");
            shot(panel(30), @"bar.png");
            for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
                printf("menu %s:", top.title.UTF8String);
                for (NSMenuItem *one in top.submenu.itemArray)
                    printf(" [%s %s]", one.title.UTF8String, one.keyEquivalent.UTF8String);
                printf("\n");
            }
            exit(0);
        });
        [NSApp run];
    }
    return 0;
}
