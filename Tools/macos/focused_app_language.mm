// Language memory for a launcher panel that takes the keys without becoming the frontmost app (Raycast, Alfred).
// macOS sends no app activation for it: Vikey has to notice the focused app change from the keys themselves.
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#include "Engine.h"

extern "C" {
    CGEventRef VikeyEventCallback(CGEventTapProxy, CGEventType, CGEventRef, void*);
    extern NSString* _siteHost;   // the active tab's host, set when the core's tab lookup answers
}

@interface VikeyCore : NSObject
+ (BOOL)start;
+ (void)frontmostAppChanged;
+ (int)language;
@end

extern int vPerformLayoutCompat;

static NSTextView* editor;
static pid_t focusedPID;   // the app Accessibility says has keyboard focus; 0: Accessibility can't tell
static int axReads = 0, axNilOnRead = 0;   // make one read fail: Accessibility answering, then not
static id frontApp;        // NSWorkspace's frontmost app: changes only with an app activation

@interface AppFixture : NSObject
@property(nonatomic, copy) NSString* bundleIdentifier;
@property(nonatomic, copy) NSString* localizedName;
@property(nonatomic) pid_t processIdentifier;
@end

@implementation AppFixture
@end

// Accessibility, as the core asks it: the system-wide element's focused application, then its PID.
AXUIElementRef AXUIElementCreateSystemWide(void) {
    return (AXUIElementRef)CFRetain((__bridge CFTypeRef)@"system-wide");
}

AXError AXUIElementSetMessagingTimeout(AXUIElementRef, float) { return kAXErrorSuccess; }

AXError AXUIElementCopyAttributeValue(AXUIElementRef, CFStringRef attribute, CFTypeRef* value) {
    if (!CFEqual(attribute, kAXFocusedApplicationAttribute) || focusedPID == 0) return kAXErrorNoValue;
    if (++axReads == axNilOnRead) return kAXErrorNoValue;
    *value = CFBridgingRetain(@(focusedPID));
    return kAXErrorSuccess;
}

// The notification Vikey asks a launcher for: the test calls it to say the panel closed.
static AXObserverCallback launcherCallback = NULL;
static pid_t launcherWatched = 0;   // the app the last observer was made for

AXError AXObserverCreate(pid_t pid, AXObserverCallback callback, AXObserverRef* observer) {
    launcherCallback = callback;
    launcherWatched = pid;
    *observer = (AXObserverRef)CFBridgingRetain([NSObject new]);
    return kAXErrorSuccess;
}

AXUIElementRef AXUIElementCreateApplication(pid_t pid) { return (AXUIElementRef)CFBridgingRetain(@(pid)); }
AXError AXObserverAddNotification(AXObserverRef, AXUIElementRef, CFStringRef, void*) { return kAXErrorSuccess; }

CFRunLoopSourceRef AXObserverGetRunLoopSource(AXObserverRef) {
    static CFRunLoopSourceRef source = NULL;
    if (source == NULL) {
        CFRunLoopSourceContext context = {};
        source = CFRunLoopSourceCreate(NULL, 0, &context);
    }
    return source;
}

AXError AXUIElementGetPid(AXUIElementRef element, pid_t* pid) {
    *pid = [(__bridge NSNumber*)element intValue];
    return kAXErrorSuccess;
}

// No real event tap: the test calls the callback itself.
CFMachPortRef CGEventTapCreate(CGEventTapLocation, CGEventTapPlacement, CGEventTapOptions, CGEventMask,
                               CGEventTapCallBack, void*) {
    return NULL;
}

static void insertText(NSString* text) {
    [editor insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
}

void CGEventTapPostEvent(CGEventTapProxy, CGEventRef event) {
    if (CGEventGetType(event) != kCGEventKeyDown) return;
    CGKeyCode key = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (key == KEY_DELETE) {
        [editor deleteBackward:nil];
        return;
    }
    UniChar text[20];
    UniCharCount count = 0;
    CGEventKeyboardGetUnicodeString(event, 20, &count, text);
    if (count > 0) insertText([NSString stringWithCharacters:text length:count]);
}

static void typeKey(CGKeyCode key, NSString* text, CGEventFlags flags = 0) {
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef event = CGEventCreateKeyboardEvent(source, key, true);
    CGEventSetFlags(event, flags);
    if (VikeyEventCallback(nullptr, kCGEventKeyDown, event, nullptr) && text) insertText(text);
    CFRelease(event);
    CFRelease(source);
}

/// Types "as" where the keys now go and checks the language Vikey typed it in.
static bool checkTyping(const char* name, NSString* expected) {
    editor.string = @"";
    typeKey(KEY_A, @"a");
    typeKey(KEY_S, @"s");
    bool passed = [editor.string isEqualToString:expected];
    printf("%s %s: expected '%s', got '%s'\n", passed ? "PASS" : "FAIL", name, expected.UTF8String, editor.string.UTF8String);
    return passed;
}

/// The browser's tab address is read off the main thread and reported back on it: wait (at most 2 s) for that host.
static bool waitForSite(const char* name, NSString* host) {
    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:2];
    while (![_siteHost isEqualToString:host] && [deadline timeIntervalSinceNow] > 0)
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];   // the lookup's own follow-up
    bool passed = [_siteHost isEqualToString:host];
    printf("%s %s: expected site '%s', got '%s'\n", passed ? "PASS" : "FAIL", name, host.UTF8String, _siteHost.UTF8String ?: "(none)");
    return passed;
}

/// Waits (at most 2 s) for a language to be saved for a memory key: the tab lookup answers on the main thread.
static bool checkSaved(const char* name, const char* key, int expected);
static bool waitForSaved(const char* name, const char* key, int expected) {
    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:2];
    while ((getAppInputMethodStatus(key, -1) & 1) != expected && [deadline timeIntervalSinceNow] > 0)
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    return checkSaved(name, key, expected);
}

/// The language saved for a memory key (bundle id, or "bundle|host"): 1 Vietnamese, 0 English, -1 none.
static bool checkSaved(const char* name, const char* key, int expected) {
    int saved = getAppInputMethodStatus(key, -1);
    saved = saved < 0 ? -1 : (saved & 1);
    bool passed = saved == expected;
    printf("%s %s: expected %d saved for %s, got %d\n", passed ? "PASS" : "FAIL", name, expected, key, saved);
    return passed;
}

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        // Language changes are saved to UserDefaults: keep them in memory, not in this test's preferences file.
        method_setImplementation(class_getInstanceMethod(NSUserDefaults.class, @selector(setObject:forKey:)),
                                 imp_implementationWithBlock(^(id d, id v, NSString* k) {}));
        method_setImplementation(class_getInstanceMethod(NSUserDefaults.class, @selector(setInteger:forKey:)),
                                 imp_implementationWithBlock(^(id d, NSInteger v, NSString* k) {}));

        editor = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 400, 36)];
        AppFixture* finder = [AppFixture new];
        finder.bundleIdentifier = @"com.apple.finder";
        finder.processIdentifier = 101;
        AppFixture* raycast = [AppFixture new];
        raycast.bundleIdentifier = @"com.raycast.macos";
        raycast.processIdentifier = 102;
        AppFixture* chrome = [AppFixture new];
        chrome.bundleIdentifier = @"com.google.Chrome";
        chrome.processIdentifier = 103;
        AppFixture* remote = [AppFixture new];   // an excluded app (remote desktop): Vikey stays out of it
        remote.bundleIdentifier = @"com.example.remote";
        remote.processIdentifier = 104;
        AppFixture* safari = [AppFixture new];   // a browser on the excluded list
        safari.bundleIdentifier = @"com.apple.Safari";
        safari.processIdentifier = 105;
        NSDictionary<NSNumber*, AppFixture*>* apps = @{@101: finder, @102: raycast, @103: chrome, @104: remote, @105: safari};
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"ExcludedApps": @[remote.bundleIdentifier, safari.bundleIdentifier]}];

        // Finder stays the frontmost app while Raycast's panel is open: only an app activation changes it.
        frontApp = finder;
        method_setImplementation(class_getInstanceMethod(NSWorkspace.class, @selector(frontmostApplication)),
                                 imp_implementationWithBlock(^id(NSWorkspace* w) { return frontApp; }));
        method_setImplementation(class_getClassMethod(NSRunningApplication.class, @selector(runningApplicationWithProcessIdentifier:)),
                                 imp_implementationWithBlock(^id(id cls, pid_t pid) { return apps[@(pid)]; }));
        method_setImplementation(class_getClassMethod(NSRunningApplication.class, @selector(runningApplicationsWithBundleIdentifier:)),
                                 imp_implementationWithBlock(^NSArray*(id cls, NSString* b) {
            for (AppFixture* a in apps.allValues) if ([a.bundleIdentifier isEqualToString:b]) return @[a];
            return @[];
        }));

        focusedPID = finder.processIdentifier;
        [VikeyCore start];   // loads settings and the (empty) language memory; no tap in this test
        vLanguage = 1;
        vTelexStyle = 0;
        vPerformLayoutCompat = 0;
        vOtherLanguage = 0;
        vAutoSwitchByTyping = 0;
        vUseSmartSwitchKey = 1;
        vSwitchKeyStatus = 0x7A000206;   // ⌥Z
        vFixRecommendBrowser = 0;
        [VikeyCore frontmostAppChanged];   // Finder came to the front, in Vietnamese

        __block int focusNotices = 0;   // the menu bar's per-app row is re-read on this notification
        [[NSNotificationCenter defaultCenter] addObserverForName:@"VikeyFocusedAppDidChange" object:nil queue:nil
                                                      usingBlock:^(NSNotification* n) { focusNotices++; }];
        bool passed = checkTyping("Finder in Vietnamese", @"á");

        // ⌘Space: Raycast's panel takes the keys, Finder stays frontmost, no activation notification.
        focusedPID = raycast.processIdentifier;
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);   // ⌥Z in Raycast: English
        passed &= checkTyping("Raycast after switching it to English", @"as");
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        printf("%s The menu bar hears about Raycast: expected 1 notification, got %d\n", focusNotices == 1 ? "PASS" : "FAIL", focusNotices);
        passed &= focusNotices == 1;

        // Esc closes the panel: no key reaches Finder yet, but Raycast's window is destroyed and its notification
        // arrives. Finder's Vietnamese is back before anything is typed.
        bool watched = launcherWatched == raycast.processIdentifier && launcherCallback != NULL;
        printf("%s Raycast is watched while its panel has the keys: watched pid %d\n", watched ? "PASS" : "FAIL", launcherWatched);
        passed &= watched;
        focusedPID = finder.processIdentifier;
        if (launcherCallback) launcherCallback(NULL, NULL, kAXUIElementDestroyedNotification, NULL);
        bool back = [VikeyCore language] == 1;
        printf("%s Finder's language is back when the panel closes, before a key: language %d\n", back ? "PASS" : "FAIL", [VikeyCore language]);
        passed &= back;

        // Esc: back in Finder, again without a notification. Finder's Vietnamese comes back.
        focusedPID = finder.processIdentifier;
        passed &= checkTyping("Finder keeps Vietnamese", @"á");

        // Raycast again: its English is remembered.
        focusedPID = raycast.processIdentifier;
        passed &= checkTyping("Raycast remembers English", @"as");

        // Accessibility can't tell which app has the keys: the last known app stays.
        focusedPID = 0;
        passed &= checkTyping("Unknown focus keeps the last app", @"as");

        // ⌥Z while Accessibility can't tell: the switch is Raycast's, not the frontmost Finder's.
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);
        focusedPID = finder.processIdentifier;
        passed &= checkTyping("Finder after a switch with unknown focus", @"á");
        focusedPID = raycast.processIdentifier;
        passed &= checkTyping("Raycast keeps a switch made with unknown focus", @"á");
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);   // Raycast back to English

        // ⌥Z in Raycast, where the tap's Accessibility read names Raycast but a later one would fail: still Raycast's.
        axReads = 0;
        axNilOnRead = 3;
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);   // Vietnamese
        axNilOnRead = 0;
        passed &= checkSaved("A switch is for the app the tap saw, even if Accessibility then fails", "com.raycast.macos", 1);
        passed &= checkSaved("Finder keeps Vietnamese after it", "com.apple.finder", 1);
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);   // Raycast back to English

        // Per-site memory: Chrome comes to the front for real, on a site remembered in Vietnamese while Chrome
        // itself is English. Then Raycast opens over it and closes again.
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"SmartSwitchPerSite": @YES}];
        __block NSString* tabURL = @"https://github.com/tonyminibot/Vikey";
        __block double lookupDelay = 0;   // a busy browser answers late: the tab is read when the lookup starts
        method_setImplementation(class_getInstanceMethod(NSAppleScript.class, @selector(executeAndReturnError:)),
                                 imp_implementationWithBlock(^id(NSAppleScript* s, NSDictionary** e) {
            NSString* url = tabURL;
            if (lookupDelay > 0) [NSThread sleepForTimeInterval:lookupDelay];
            return [NSAppleEventDescriptor descriptorWithString:url];
        }));
        frontApp = chrome;
        focusedPID = chrome.processIdentifier;
        [VikeyCore frontmostAppChanged];                   // Chrome, new: keeps Raycast's English; its tab is looked up
        passed &= waitForSite("Chrome's tab is looked up", @"github.com");   // new site: keeps English
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);    // Vietnamese for github.com
        passed &= checkTyping("Chrome on a Vietnamese site", @"á");
        passed &= checkSaved("Chrome itself stays English", "com.google.Chrome", 0);
        focusedPID = raycast.processIdentifier;
        passed &= checkTyping("Raycast over Chrome keeps its English", @"as");
        // Esc: the first key back in Chrome comes before the tab lookup can answer.
        focusedPID = chrome.processIdentifier;
        passed &= checkTyping("Chrome's site language on the first key back", @"á");
        passed &= waitForSite("The lookup confirms github.com", @"github.com");

        // While Raycast had the keys, Chrome's tab changed to a new site (a link opened from another app). Back in
        // Chrome, ⌥Z comes before the lookup answers: it is for the new site, not for github.com.
        focusedPID = raycast.processIdentifier;
        passed &= checkTyping("Raycast again", @"as");
        tabURL = @"https://example.com/";
        focusedPID = chrome.processIdentifier;
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);    // back in Chrome (github.com's Vietnamese), then English
        passed &= waitForSite("The lookup finds the new tab", @"example.com");
        passed &= checkSaved("A switch before the lookup is for the new site", "com.google.Chrome|example.com", 0);
        passed &= checkSaved("github.com keeps Vietnamese", "com.google.Chrome|github.com", 1);
        passed &= checkSaved("Chrome itself still English", "com.google.Chrome", 0);
        passed &= checkTyping("The new site in English", @"as");

        // A slow lookup outlives a trip to Raycast: it read example.com, but the tab is vikey.app by the time the
        // keys are back and ⌥Z picks Vietnamese. The old answer must not take that switch.
        lookupDelay = 0.4;
        focusedPID = raycast.processIdentifier;
        passed &= checkTyping("Raycast, a slow lookup", @"as");
        focusedPID = chrome.processIdentifier;
        typeKey(KEY_A, @"a");                              // back in Chrome: the slow lookup reads example.com
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        tabURL = @"https://vikey.app/";
        lookupDelay = 0;
        focusedPID = raycast.processIdentifier;
        typeKey(KEY_A, @"a");
        focusedPID = chrome.processIdentifier;
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);    // back in Chrome (guess: example.com), then Vietnamese
        passed &= waitForSite("This visit's lookup finds vikey.app", @"vikey.app");
        passed &= checkSaved("The switch is for vikey.app", "com.google.Chrome|vikey.app", 1);
        passed &= checkSaved("An old lookup doesn't take it: example.com keeps English", "com.google.Chrome|example.com", 0);

        // ⌥Z right after coming back, then straight to Raycast before the lookup answers: the choice is kept for
        // the tab, and Chrome has it on the way back.
        focusedPID = raycast.processIdentifier;
        passed &= checkTyping("Raycast, before a switch", @"as");
        focusedPID = chrome.processIdentifier;
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);    // back in Chrome (guess: vikey.app), then English
        focusedPID = raycast.processIdentifier;
        typeKey(KEY_A, @"a");                              // Raycast again, before the lookup answers
        passed &= waitForSaved("A switch before leaving is kept for vikey.app", "com.google.Chrome|vikey.app", 0);
        focusedPID = chrome.processIdentifier;
        passed &= checkTyping("Chrome has it on the way back", @"as");

        // A slow lookup from an earlier visit holds up this visit's own lookup. ⌥Z on a guessed host, then away
        // before any lookup of this visit starts: the switch stays held for Chrome, the first key back uses it,
        // and the next lookup saves it.
        lookupDelay = 0.4;
        focusedPID = raycast.processIdentifier;
        typeKey(KEY_A, @"a");
        focusedPID = chrome.processIdentifier;
        typeKey(KEY_A, @"a");                              // back in Chrome: a slow lookup starts
        focusedPID = raycast.processIdentifier;
        typeKey(KEY_A, @"a");
        focusedPID = chrome.processIdentifier;
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);    // back in Chrome (no lookup: the slow one is out), Vietnamese
        focusedPID = raycast.processIdentifier;
        typeKey(KEY_A, @"a");
        lookupDelay = 0;
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];   // the slow lookup answers
        focusedPID = chrome.processIdentifier;
        passed &= checkTyping("A held switch is used on the first key back", @"á");
        passed &= waitForSaved("The next lookup saves the held switch", "com.google.Chrome|vikey.app", 1);

        // A slow lookup answers after the keys moved to an excluded app: it must not set that app's site.
        setAppInputMethodStatus("com.example.remote|other.example", 0);
        lookupDelay = 0.4;
        tabURL = @"https://other.example/";
        focusedPID = raycast.processIdentifier;
        typeKey(KEY_A, @"a");
        focusedPID = chrome.processIdentifier;
        typeKey(KEY_A, @"a");                              // back in Chrome (Vietnamese): a slow lookup starts
        frontApp = remote;
        focusedPID = remote.processIdentifier;
        [VikeyCore frontmostAppChanged];                   // the excluded app comes to the front
        lookupDelay = 0;
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
        bool kept = [VikeyCore language] == 1 && ![_siteHost isEqualToString:@"other.example"];
        printf("%s A lookup for Chrome doesn't change the excluded app: language %d, site '%s'\n", kept ? "PASS" : "FAIL",
               [VikeyCore language], _siteHost.UTF8String ?: "(none)");
        passed &= kept;

        // The same, with an excluded browser in front: the retry after the old answer must not look up its tab.
        setAppInputMethodStatus("com.apple.Safari|other.example", 0);
        lookupDelay = 0.4;
        frontApp = chrome;
        focusedPID = chrome.processIdentifier;
        [VikeyCore frontmostAppChanged];                   // Chrome (Vietnamese): a slow lookup starts
        frontApp = safari;
        focusedPID = safari.processIdentifier;
        [VikeyCore frontmostAppChanged];                   // the excluded browser comes to the front
        lookupDelay = 0;
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
        kept = [VikeyCore language] == 1 && ![_siteHost isEqualToString:@"other.example"];
        printf("%s An excluded browser gets no site language: language %d, site '%s'\n", kept ? "PASS" : "FAIL",
               [VikeyCore language], _siteHost.UTF8String ?: "(none)");
        passed &= kept;
        return passed ? 0 : 1;
    }
}
