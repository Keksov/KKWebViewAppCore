/* windows <pid> - the visible windows of a process, front to back, one per line:
   layer left top width height. Bounds need no screen recording permission. */
#import <Cocoa/Cocoa.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        int pid = argc > 1 ? atoi(argv[1]) : 0;
        NSArray *all = CFBridgingRelease(CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
        for (NSDictionary *one in all) {
            if ([one[(id)kCGWindowOwnerPID] intValue] != pid) continue;
            CGRect r = CGRectZero;
            CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)one[(id)kCGWindowBounds], &r);
            printf("%d %.0f %.0f %.0f %.0f\n", [one[(id)kCGWindowLayer] intValue], r.origin.x,
                   r.origin.y, r.size.width, r.size.height);
        }
        CGRect screen = CGDisplayBounds(CGMainDisplayID());
        printf("screen %.0f %.0f\n", screen.size.width, screen.size.height);
    }
    return 0;
}
