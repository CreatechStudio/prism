// Says what any app is playing. macOS only tells its own programs, so `SystemPlayer` has the Mac's own perl load
// this. Reports go out as lines of JSON, and commands come in as lines: "<app> toggle", "next", "previous" or
// "seek <seconds>". It ends when Unsung closes its input, or is gone.

#import <Foundation/Foundation.h>
#import <dlfcn.h>

// MediaRemote is private; only what's used here is declared.
@interface MRClient : NSObject
@property (readonly) NSString *bundleIdentifier, *parentApplicationBundleIdentifier;
@end
@interface MRPlayerPath : NSObject
@property (readonly) MRClient *client;
@end
@interface MRNowPlayingRequest : NSObject
+ (MRPlayerPath *)localNowPlayingPlayerPath;
+ (BOOL)localIsPlaying;
@end

static void (*getInfo)(dispatch_queue_t, void (^)(NSDictionary *));
static bool (*sendCommand)(int, NSDictionary *);
static void (*setElapsedTime)(double);
static Class request;

static id key(NSDictionary *info, NSString *name) { return info[[@"kMRMediaRemoteNowPlayingInfo" stringByAppendingString:name]]; }

static void report(void) {
    getInfo(dispatch_get_main_queue(), ^(NSDictionary *info) {
        static NSData *lastCover;
        static NSString *lastTitle;
        MRClient *client = [request localNowPlayingPlayerPath].client;
        NSMutableDictionary *line = [NSMutableDictionary dictionary];
        line[@"app"] = client.bundleIdentifier;
        line[@"parent"] = client.parentApplicationBundleIdentifier;
        line[@"title"] = key(info, @"Title");
        line[@"artist"] = key(info, @"Artist");
        line[@"album"] = key(info, @"Album");
        line[@"playing"] = @([request localIsPlaying]);
        for (NSString *name in @[@"Duration", @"ElapsedTime"]) {
            NSNumber *value = key(info, name);
            if (value && isfinite(value.doubleValue)) line[name.lowercaseString] = value;
        }
        line[@"timestamp"] = @([key(info, @"Timestamp") ?: NSDate.date timeIntervalSince1970]);
        // The cover comes a moment after the rest, and only needs saying once.
        NSData *cover = key(info, @"ArtworkData");
        NSString *title = line[@"title"];
        if (cover.length && title && !([cover isEqual:lastCover] && [title isEqual:lastTitle])) {
            line[@"artwork"] = [cover base64EncodedStringWithOptions:0];
            lastCover = cover;
            lastTitle = title;
        }
        NSMutableData *data = [[NSJSONSerialization dataWithJSONObject:line options:0 error:nil] mutableCopy];
        [data appendBytes:"\n" length:1];
        if (![NSFileHandle.fileHandleWithStandardOutput writeData:data error:nil]) exit(0);
    });
}

static void obey(NSString *line) {
    NSArray<NSString *> *words = [line componentsSeparatedByString:@" "];
    // Another app may have started playing since; it isn't the one that was meant.
    if (words.count < 2 || ![[request localNowPlayingPlayerPath].client.bundleIdentifier isEqual:words[0]]) return;
    if ([words[1] isEqual:@"seek"] && words.count == 3) setElapsedTime(words[2].doubleValue);
    NSNumber *command = @{@"toggle": @2, @"next": @4, @"previous": @5}[words[1]];
    if (command) sendCommand(command.intValue, nil);
    // Not every app can do everything, and one that can't says nothing.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ report(); });
}

__attribute__((visibility("default"))) void unsung_now_playing(void) {
    void *remote = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    if (!remote) return;
    void (*registerForChanges)(dispatch_queue_t) = dlsym(remote, "MRMediaRemoteRegisterForNowPlayingNotifications");
    getInfo = dlsym(remote, "MRMediaRemoteGetNowPlayingInfo");
    sendCommand = dlsym(remote, "MRMediaRemoteSendCommand");
    setElapsedTime = dlsym(remote, "MRMediaRemoteSetElapsedTime");
    request = NSClassFromString(@"MRNowPlayingRequest");
    if (!registerForChanges || !getInfo || !sendCommand || !setElapsedTime
        || ![request respondsToSelector:@selector(localNowPlayingPlayerPath)] || ![request respondsToSelector:@selector(localIsPlaying)]) return;

    for (NSString *change in @[@"InfoDidChange", @"ApplicationDidChange", @"ApplicationIsPlayingDidChange"]) {
        NSString *name = [NSString stringWithFormat:@"kMRMediaRemoteNowPlaying%@Notification", change];
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *note) { report(); }];
    }
    registerForChanges(dispatch_get_main_queue());
    report();

    NSMutableString *typed = [NSMutableString string];
    NSFileHandle.fileHandleWithStandardInput.readabilityHandler = ^(NSFileHandle *input) {
        NSData *data = input.availableData;
        if (!data.length) exit(0);
        [typed appendString:[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @""];
        NSArray<NSString *> *lines = [typed componentsSeparatedByString:@"\n"];
        [typed setString:lines.lastObject];
        for (NSString *line in [lines subarrayWithRange:NSMakeRange(0, lines.count - 1)]) {
            dispatch_async(dispatch_get_main_queue(), ^{ obey(line); });
        }
    };
    [NSRunLoop.mainRunLoop run];
}
