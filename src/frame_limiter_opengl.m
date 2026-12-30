#define GL_SILENCE_DEPRECATION
#import <AppKit/NSOpenGL.h>
#import <OpenGL/OpenGL.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>

#include <pthread.h>
#include <pthread/qos.h>
#include <stdbool.h>
#include <stdatomic.h>

#include "frame_limiter_opengl.h"

#define FL_MAX_GL_CONTEXTS 32

struct SwapInterval {
    bool overridden;
    GLint original;
    GLint applied;
};

struct GLContext {
    CGLContextObj context;
    unsigned swaps;
    bool double_buffered;
    struct SwapInterval interval;
};

static struct GLContext g_contexts[FL_MAX_GL_CONTEXTS];
static CGLContextObj g_primary;
static uint64_t g_last_census;
static pthread_mutex_t g_context_mutex = PTHREAD_MUTEX_INITIALIZER;

static atomic_bool g_enabled;
static int g_log;
static int g_qos;
static int g_vsync;
static void (*g_orig_flush_buffer)(id, SEL);
static _Thread_local bool g_in_flush;
static _Thread_local bool g_thread_qos_set;
static _Thread_local unsigned g_debug_swaps;

// A NULL context asks for a free slot. The caller holds g_context_mutex.
static struct GLContext *find_context(CGLContextObj context) {
    for (int i = 0; i < FL_MAX_GL_CONTEXTS; i++) {
        if (g_contexts[i].context == context) return &g_contexts[i];
    }
    return NULL;
}

static bool is_double_buffered(CGLContextObj context) {
    CGLPixelFormatObj format = CGLGetPixelFormat(context);
    GLint screen = 0;
    GLint double_buffered = 0;
    if (!format) return false;
    CGLGetVirtualScreen(context, &screen);
    return CGLDescribePixelFormat(format, screen, kCGLPFADoubleBuffer, &double_buffered)
           == kCGLNoError && double_buffered != 0;
}

static void forget_context(CGLContextObj context) {
    pthread_mutex_lock(&g_context_mutex);
    struct GLContext *entry = find_context(context);
    if (entry) *entry = (struct GLContext){0};
    if (g_primary == context) g_primary = NULL;
    pthread_mutex_unlock(&g_context_mutex);
}

static void update_swap_interval(CGLContextObj context, struct SwapInterval interval, int target) {
    int refresh = fl_refresh();
    bool force_off = target > 0 && (g_vsync == 0 || (g_vsync != 1 && target > refresh));
    bool force_on = target > 0 && g_vsync == 1;
    if (!interval.overridden && !force_off && !force_on) return;

    GLint current;
    if (CGLGetParameter(context, kCGLCPSwapInterval, &current) != kCGLNoError) return;

    // If the game changed its interval while we were overriding it, restore that
    // newer value when our override ends. Preserve intervals greater than one too.
    bool owns_current = interval.overridden && current == interval.applied;
    GLint original = owns_current ? interval.original : current;
    GLint desired = force_off ? 0 : force_on ? 1 : original;
    if (desired != current) {
        if (CGLSetParameter(context, kCGLCPSwapInterval, &desired) != kCGLNoError) return;
        if (g_log) {
            log_line("OpenGL swap interval=%d (target=%d refresh=%d original=%d context=%p)",
                     desired, target, refresh, original, context);
        }
    }

    struct SwapInterval updated = {desired != original, original, desired};
    pthread_mutex_lock(&g_context_mutex);
    struct GLContext *entry = find_context(context);
    if (entry) entry->interval = updated;
    pthread_mutex_unlock(&g_context_mutex);
}

static void before_swap(CGLContextObj context, const char *hook) {
    pthread_mutex_lock(&g_context_mutex);
    struct GLContext *entry = find_context(context);
    if (!entry) {
        // Never take an OpenGL lock while holding the census mutex. Applications
        // can call a swap while already holding their context lock.
        pthread_mutex_unlock(&g_context_mutex);
        bool double_buffered = is_double_buffered(context);
        pthread_mutex_lock(&g_context_mutex);
        entry = find_context(context);
        if (!entry && (entry = find_context(NULL))) {
            *entry = (struct GLContext){.context = context, .double_buffered = double_buffered};
            if (double_buffered && g_log) log_line("OpenGL context %p observed via %s", context, hook);
        }
    }
    if (entry && entry->double_buffered) {
        entry->swaps++;
        if (!g_primary) g_primary = context;
    }
    struct SwapInterval interval = entry ? entry->interval : (struct SwapInterval){0};

    uint64_t now = mach_absolute_time();
    if (!g_last_census) g_last_census = now;
    uint64_t elapsed_ns = mach_to_ns(now - g_last_census);
    unsigned primary_swaps = 0;
    CGLContextObj reported_primary = NULL;
    if (elapsed_ns >= 1000000000ull) {
        struct GLContext *best = find_context(g_primary);
        for (int i = 0; i < FL_MAX_GL_CONTEXTS; i++) {
            struct GLContext *candidate = &g_contexts[i];
            if (candidate->swaps > (best ? best->swaps : 0)) best = candidate;
        }
        if (best && best->swaps) {
            reported_primary = g_primary = best->context;
            primary_swaps = best->swaps;
        }
        for (int i = 0; i < FL_MAX_GL_CONTEXTS; i++) {
            struct GLContext *candidate = &g_contexts[i];
            if (!candidate->swaps && !candidate->interval.overridden) {
                *candidate = (struct GLContext){0};
            }
            candidate->swaps = 0;
        }
        g_last_census = now;
    }
    bool primary = g_primary == context;
    pthread_mutex_unlock(&g_context_mutex);

    if (primary_swaps) {
        double fps = (double)primary_swaps * 1e9 / (double)elapsed_ns;
        write_status_file(fps);
        if (g_log) log_line("OpenGL census: primary=%p fps=%.1f", reported_primary, fps);
    }

    int target = primary ? fl_effective_target() : 0;
    // A previous primary gets its interval back the next time it presents.
    update_swap_interval(context, interval, target);
    if (target <= 0) return;

    if (g_qos && !g_thread_qos_set) {
        g_thread_qos_set = true;
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    }
    bool debug = g_log >= 2 && g_debug_swaps < 12;
    uint64_t start = debug ? mach_absolute_time() : 0;
    pace(target);
    if (debug) {
        g_debug_swaps++;
        log_line("OpenGL swap %u: pace=%.1fms (%s)", g_debug_swaps,
                 mach_to_ns(mach_absolute_time() - start) / 1e6, hook);
    }
}

static CGLError hooked_flush_drawable(CGLContextObj context) {
    if (g_in_flush || !context || !atomic_load(&g_enabled)) return CGLFlushDrawable(context);

    g_in_flush = true;
    before_swap(context, "CGLFlushDrawable");
    CGLError result = CGLFlushDrawable(context);
    g_in_flush = false;
    return result;
}

static void hooked_flush_buffer(id self, SEL selector) {
    if (g_in_flush || !atomic_load(&g_enabled)) {
        g_orig_flush_buffer(self, selector);
        return;
    }

    g_in_flush = true;
    @try {
        CGLContextObj context = [(NSOpenGLContext *)self CGLContextObj];
        if (context) before_swap(context, "NSOpenGLContext.flushBuffer");
        g_orig_flush_buffer(self, selector);
    } @finally {
        g_in_flush = false;
    }
}

static void hooked_release_context(CGLContextObj context) {
    if (context && atomic_load(&g_enabled) && CGLGetContextRetainCount(context) == 1) {
        forget_context(context);
    }
    CGLReleaseContext(context);
}

static CGLError hooked_destroy_context(CGLContextObj context) {
    if (context && atomic_load(&g_enabled) && CGLGetContextRetainCount(context) == 1) {
        forget_context(context);
    }
    return CGLDestroyContext(context);
}

// dyld applies these bindings at launch. Calls from this dylib reach the original
// functions. Keep the interposers in the OpenGL dylib so Metal never loads them.
#define FL_INTERPOSE(replacement, original) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { __typeof__(&original) new_func; __typeof__(&original) old_func; } \
        interpose_##original = {replacement, original}

FL_INTERPOSE(hooked_flush_drawable, CGLFlushDrawable);
FL_INTERPOSE(hooked_release_context, CGLReleaseContext);
FL_INTERPOSE(hooked_destroy_context, CGLDestroyContext);

void fl_install_opengl(int log_level, int qos, int vsync) {
    g_log = log_level;
    g_qos = qos;
    g_vsync = vsync;
    Class cls = objc_getClass("NSOpenGLContext");
    Method method = cls ? class_getInstanceMethod(cls, @selector(flushBuffer)) : NULL;
    if (method) {
        g_orig_flush_buffer = (void (*)(id, SEL))method_getImplementation(method);
        method_setImplementation(method, (IMP)hooked_flush_buffer);
    }
    atomic_store(&g_enabled, true);
    log_line("OpenGL backend enabled (CGLFlushDrawable%s)", method ? ", NSOpenGLContext.flushBuffer" : "");
}
