// F-7 / issue #1422 guard: fail a test run if a new `symaira*test*.plist`
// appears in the real user's Preferences directory. Read-only listing; this
// file never deletes, moves or modifies any user file, and never touches
// cfprefsd. Registered from +load so it also covers process-exit writes,
// which an in-test teardown cannot observe.
#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>
#import <XCTest/XCTestObservationCenter.h>
#import <pwd.h>
#import <unistd.h>

static NSSet<NSString *> *SymairaTestPlistSnapshot(void) {
    NSString *home = NSHomeDirectory();
    struct passwd *pw = getpwuid(getuid());
    if (pw != NULL && pw->pw_dir != NULL) {
        NSString *realHome = [NSString stringWithUTF8String:pw->pw_dir];
        if (realHome.length > 0) { home = realHome; }
    }
    NSString *prefs = [home stringByAppendingPathComponent:@"Library/Preferences"];
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:prefs error:NULL];
    NSMutableSet<NSString *> *found = [NSMutableSet set];
    for (NSString *name in names ?: @[]) {
        if (![name hasSuffix:@".plist"]) { continue; }
        if ([name rangeOfString:@"symaira" options:NSCaseInsensitiveSearch].location == NSNotFound) { continue; }
        if ([name rangeOfString:@"test" options:NSCaseInsensitiveSearch].location == NSNotFound) { continue; }
        [found addObject:name];
    }
    return [found copy];
}

static NSSet<NSString *> *SymairaGuardBaseline = nil;

static NSSet<NSString *> *SymairaGuardNewPlists(void) {
    NSMutableSet<NSString *> *fresh = [SymairaTestPlistSnapshot() mutableCopy];
    [fresh minusSet:SymairaGuardBaseline ?: [NSSet set]];
    return [fresh copy];
}

static void SymairaGuardAtExit(void) {
    NSSet<NSString *> *fresh = SymairaGuardNewPlists();
    if (fresh.count == 0) { return; }
    NSArray<NSString *> *names = [[fresh allObjects] sortedArrayUsingSelector:@selector(compare:)];
    fprintf(stderr, "SYMAIRA PREFERENCE GUARD: new test plists in ~/Library/Preferences: %s\n",
            [[names componentsJoinedByString:@", "] UTF8String]);
    // cfprefsd flushes suite shells after testBundleDidFinish; an atexit
    // check is the only way to fail that process-exit write.
    _exit(71);
}

@interface SymairaPreferenceGuard : NSObject <XCTestObservation>
@end

@implementation SymairaPreferenceGuard

+ (void)load {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SymairaGuardBaseline = SymairaTestPlistSnapshot();
        id<XCTestObservation> guard = [[SymairaPreferenceGuard alloc] init];
        [[XCTestObservationCenter sharedTestObservationCenter] addTestObserver:guard];
        atexit(SymairaGuardAtExit);
        fprintf(stderr, "SYMAIRA PREFERENCE GUARD active\n");
    });
}

- (void)testBundleWillStart:(NSBundle *)testBundle {
    SymairaGuardBaseline = SymairaTestPlistSnapshot();
}

- (void)testBundleDidFinish:(NSBundle *)testBundle {
    NSSet<NSString *> *fresh = SymairaGuardNewPlists();
    if (fresh.count == 0) { return; }
    NSArray<NSString *> *names = [[fresh allObjects] sortedArrayUsingSelector:@selector(compare:)];
    [NSException raise:@"SymairaPreferenceGuardFailure"
                format:@"New symaira test plists in ~/Library/Preferences: %@",
                       [names componentsJoinedByString:@", "]];
}

@end
