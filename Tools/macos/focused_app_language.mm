// Language memory for a launcher panel that takes the keys without becoming the frontmost app (Raycast, Alfred).
// macOS sends no app activation for it: Vikey has to notice the focused app change from the keys themselves.
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#include "Engine.h"

extern "C" {
    CGEventRef VikeyEventCallback(CGEventTapProxy, CGEventType, CGEventRef, void*);
}

@interface VikeyCore : NSObject
+ (BOOL)start;
+ (void)frontmostAppChanged;
+ (int)language;
@end

extern int vPerformLayoutCompat;

static NSTextView* editor;
static pid_t focusedPID;   // the app Accessibility says has keyboard focus; 0: Accessibility can't tell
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
    *value = CFBridgingRetain(@(focusedPID));
    return kAXErrorSuccess;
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

/// The browser's tab address is read off the main thread and reported back on it.
static void waitForSiteLookup() {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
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
        NSDictionary<NSNumber*, AppFixture*>* apps = @{@101: finder, @102: raycast, @103: chrome};

        // Finder stays the frontmost app while Raycast's panel is open: only an app activation changes it.
        frontApp = finder;
        method_setImplementation(class_getInstanceMethod(NSWorkspace.class, @selector(frontmostApplication)),
                                 imp_implementationWithBlock(^id(NSWorkspace* w) { return frontApp; }));
        method_setImplementation(class_getClassMethod(NSRunningApplication.class, @selector(runningApplicationWithProcessIdentifier:)),
                                 imp_implementationWithBlock(^id(id cls, pid_t pid) { return apps[@(pid)]; }));
        method_setImplementation(class_getClassMethod(NSRunningApplication.class, @selector(runningApplicationsWithBundleIdentifier:)),
                                 imp_implementationWithBlock(^NSArray*(id cls, NSString* b) { return @[]; }));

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

        bool passed = checkTyping("Finder in Vietnamese", @"á");

        // ⌘Space: Raycast's panel takes the keys, Finder stays frontmost, no activation notification.
        focusedPID = raycast.processIdentifier;
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);   // ⌥Z in Raycast: English
        passed &= checkTyping("Raycast after switching it to English", @"as");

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

        // Per-site memory: Chrome comes to the front for real, on a site remembered in Vietnamese while Chrome
        // itself is English. Then Raycast opens over it and closes again.
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"SmartSwitchPerSite": @YES}];
        method_setImplementation(class_getInstanceMethod(NSAppleScript.class, @selector(executeAndReturnError:)),
                                 imp_implementationWithBlock(^id(NSAppleScript* s, NSDictionary** e) {
            return [NSAppleEventDescriptor descriptorWithString:@"https://github.com/tonyminibot/Vikey"];
        }));
        frontApp = chrome;
        focusedPID = chrome.processIdentifier;
        [VikeyCore frontmostAppChanged];                   // Chrome, new: keeps Raycast's English; its tab is looked up
        waitForSiteLookup();                               // github.com, new: keeps English
        typeKey(KEY_Z, nil, kCGEventFlagMaskAlternate);    // Vietnamese for github.com
        passed &= checkTyping("Chrome on a Vietnamese site", @"á");
        focusedPID = raycast.processIdentifier;
        passed &= checkTyping("Raycast over Chrome keeps its English", @"as");
        // Esc: the first key back in Chrome comes before the tab lookup can answer.
        focusedPID = chrome.processIdentifier;
        passed &= checkTyping("Chrome's site language on the first key back", @"á");
        return passed ? 0 : 1;
    }
}
