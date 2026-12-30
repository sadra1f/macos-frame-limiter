#define GL_SILENCE_DEPRECATION
#import <Cocoa/Cocoa.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl.h>

#include <stdio.h>
#include <string.h>
#include <time.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        BOOL direct = argc > 1 && strcmp(argv[1], "cgl") == 0;
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];

        NSOpenGLPixelFormatAttribute attributes[] = {NSOpenGLPFADoubleBuffer, 0};
        NSOpenGLPixelFormat *format = [[NSOpenGLPixelFormat alloc] initWithAttributes:attributes];
        NSRect rect = NSMakeRect(100, 100, 160, 120);
        NSWindow *window = [[NSWindow alloc] initWithContentRect:rect
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:NO];
        window.title = @"FrameLimiter OpenGL test";
        NSOpenGLView *view = [[NSOpenGLView alloc] initWithFrame:window.contentView.bounds pixelFormat:format];
        if (!format || !view.openGLContext) {
            fprintf(stderr, "could not create a double-buffered OpenGL context\n");
            return 1;
        }
        window.contentView = view;
        [window orderFront:nil];
        NSOpenGLContext *context = view.openGLContext;
        [context makeCurrentContext];
        CGLContextObj cgl = [context CGLContextObj];
        GLint interval = 1;
        if (CGLSetParameter(cgl, kCGLCPSwapInterval, &interval) != kCGLNoError) return 1;

        unsigned frames = 0;
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        uint64_t sample = start;
        while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start < 20000000000ull) {
            @autoreleasepool {
                glClear(GL_COLOR_BUFFER_BIT);
                if (direct) {
                    CGLError error = CGLFlushDrawable(cgl);
                    if (error != kCGLNoError) {
                        fprintf(stderr, "CGLFlushDrawable: %s\n", CGLErrorString(error));
                        return 1;
                    }
                } else {
                    [context flushBuffer];
                }
                frames++;
                uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                if (now - sample >= 1000000000ull) {
                    if (CGLGetParameter(cgl, kCGLCPSwapInterval, &interval) != kCGLNoError) return 1;
                    printf("fps=%.1f interval=%d\n", frames * 1e9 / (now - sample), interval);
                    fflush(stdout);
                    sample = now;
                    frames = 0;
                }
                NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                    untilDate:[NSDate distantPast]
                                                       inMode:NSDefaultRunLoopMode dequeue:YES];
                if (event) [NSApp sendEvent:event];
            }
        }
        [NSOpenGLContext clearCurrentContext];
        [context clearDrawable];
        [window orderOut:nil];
    }
    return 0;
}
