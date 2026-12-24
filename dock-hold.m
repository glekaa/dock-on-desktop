// Loaded into the Dock. While the agent asks for it, the Dock stays revealed in the
// same state as under the pointer. Auto-hide remains on, so the Dock never claims
// screen space and windows are never resized. Also tells the agent how much room a shown
// Dock takes.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <notify.h>
#import <signal.h>
#import <stdatomic.h>

@protocol DockVisibility
- (void)temporarilyRevealDock;
- (void)handOffTemporaryRevealToMouse;
- (void)hidePartiallyRevealedDock;
@end

@protocol DockBar
- (id<DockVisibility>)visibilityController;
- (BOOL)autoHideOn;
- (BOOL)myInBar;
- (float)autoHideOffset; // 0 while fully revealed
@end

static id<DockBar> bar;
static atomic_bool held, revealRequested;
static int holdToken, readyToken, insetToken;
static dispatch_source_t agentExit;

static void (*startAutoHide)(id, SEL);
static void heldStartAutoHide(id self, SEL cmd) {
    if (!held) startAutoHide(self, cmd);
}

// With auto-hide on, the Dock starts its reveal every time the pointer enters it and cuts the
// magnification animation down to the reveal's length. A held Dock has nothing left to reveal,
// so the icons grow at their usual pace.
static void (*startAutoShowAll)(id, SEL);
static void heldStartAutoShowAll(id<DockBar> self, SEL cmd) {
    if (!revealRequested || self.autoHideOffset != 0) startAutoShowAll(self, cmd);
}

static void setHeld(BOOL hold) {
    if (held == hold) return;
    held = hold;
    if (!hold) revealRequested = NO;
    if (!bar.autoHideOn) return;
    id<DockVisibility> visibility = bar.visibilityController;
    if (hold) {
        [visibility temporarilyRevealDock];
        // Drops the Dock's own dismissal timer and click observers.
        [visibility handOffTemporaryRevealToMouse];
        revealRequested = YES;
    } else if (!bar.myInBar) {
        [visibility hidePartiallyRevealedDock];
    }
}

static const char *channel(NSString *name) {
    return [NSString stringWithFormat:@"user.uid.%d.dock-on-desktop.%@", getuid(), name].UTF8String;
}

// The Dock calls this whenever its size, edge or display changes. The maximum inset is how far
// it reaches into the screen when shown, whether or not auto-hide is on.
static void (*setDockInfo)(id, SEL, uint32_t, double, double, uint32_t);
static void publishingSetDockInfo(id self, SEL cmd, uint32_t display, double inset, double maximumInset, uint32_t orientation) {
    setDockInfo(self, cmd, display, inset, maximumInset, orientation);
    @autoreleasepool {
        notify_set_state(insetToken, (uint64_t)ceil(maximumInset));
        notify_post(channel(@"inset"));
    }
}

/// The state is the agent's pid while the Dock should be held, otherwise 0.
static void holdChanged(void) {
    uint64_t agent = 0;
    notify_get_state(holdToken, &agent);
    if (agentExit) {
        dispatch_source_cancel(agentExit);
        agentExit = nil;
    }
    if (agent) {
        agentExit = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, agent, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
        dispatch_source_set_event_handler(agentExit, ^{ setHeld(NO); });
        dispatch_resume(agentExit);
    }
    setHeld(agent && kill((pid_t)agent, 0) == 0);
}

static void dockIsReady(void) {
    notify_register_dispatch(channel(@"hold"), &holdToken,
                             dispatch_get_main_queue(), ^(__unused int token) { holdChanged(); });
    notify_register_check(channel(@"ready"), &readyToken);
    notify_set_state(readyToken, getpid());
    notify_post(channel(@"ready"));
    holdChanged();
}

static id (*initBar)(id, SEL, id, id, id, id);
static id capturingInitBar(id self, SEL cmd, id a, id b, id c, id d) __attribute__((ns_returns_retained)) {
    self = initBar(self, cmd, a, b, c, d);
    bar = self;
    dispatch_async(dispatch_get_main_queue(), ^{ dockIsReady(); });
    return self;
}

static Method method(Class class, const char *name, const char *types) {
    Method method = class_getInstanceMethod(class, sel_registerName(name));
    return method && !strcmp(method_getTypeEncoding(method), types) ? method : NULL;
}

__attribute__((constructor)) static void load(void) {
    unsetenv("DYLD_INSERT_LIBRARIES");
    Class barClass = objc_getClass("DockBar"), visibilityClass = objc_getClass("DockVisibility");
    Class exposeClass = objc_getClass("_TtC8DockCore8WVExpose");
    Method init = method(barClass, "initWithEnvironment:spaces:processUIModeManager:minimizedWindowList:", "@48@0:8@16@24@32@40");
    Method hide = method(barClass, "startAutoHide", "v16@0:8");
    Method show = method(barClass, "startAutoShowAndShowAllWindows", "v16@0:8");
    Method info = method(exposeClass, "setDockInfoWithDisplayID:currentInset:maximumInset:orientation:", "v40@0:8I16d20d28I36");
    // After a macOS update that changed any of this, leave the Dock untouched.
    if (!init || !hide || !show || !info
        || !method(barClass, "visibilityController", "@16@0:8")
        || !method(barClass, "autoHideOn", "B16@0:8")
        || !method(barClass, "myInBar", "B16@0:8")
        || !method(barClass, "autoHideOffset", "f16@0:8")
        || !method(visibilityClass, "temporarilyRevealDock", "v16@0:8")
        || !method(visibilityClass, "handOffTemporaryRevealToMouse", "v16@0:8")
        || !method(visibilityClass, "hidePartiallyRevealedDock", "v16@0:8")) {
        NSLog(@"dock-on-desktop: this version of the Dock is not supported");
        return;
    }
    @autoreleasepool { notify_register_check(channel(@"inset"), &insetToken); }
    initBar = (void *)method_setImplementation(init, (IMP)capturingInitBar);
    startAutoHide = (void *)method_setImplementation(hide, (IMP)heldStartAutoHide);
    startAutoShowAll = (void *)method_setImplementation(show, (IMP)heldStartAutoShowAll);
    setDockInfo = (void *)method_setImplementation(info, (IMP)publishingSetDockInfo);
}
