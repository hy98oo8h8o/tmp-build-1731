#import "AudioRelay.h"
#import "ArcMini.h"
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <notify.h>
#include <unistd.h>
#include <Security/Security.h>

static const uint16_t kAudioPort = 47496;                        // held by the AudioTap

@interface AudioRelay ()
@property(nonatomic) uint32_t token;
@property(nonatomic) int callTok, tokenTok, offTok, awakeTok, ownTok;
@property(nonatomic) uint64_t published;
@property(nonatomic) BOOL call, muted;
@property(nonatomic) uint32_t beats;
@end

@implementation AudioRelay

- (void)start {
    self.published = UINT64_MAX;
    int t = -1;
    notify_register_check("com.arcring.call", &t); self.callTok = t; t = -1;
    notify_register_check("com.arcring.token", &t); self.tokenTok = t; t = -1;
    notify_register_check("com.arcring.tapoff", &t); self.offTok = t; t = -1;
    notify_register_check("com.arcring.awake", &t); self.awakeTok = t;
    t = -1; notify_register_check("com.arcring.ownmic", &t); self.ownTok = t; [self publishOwnMic];
    // kept over restarts, so the voice goes on when this app has to restart in the middle of a call
    self.token = (uint32_t)[[[NSUserDefaults standardUserDefaults] objectForKey:@"audioToken"] unsignedIntValue];
    if (self.token) [self publishToken]; else [self renewToken];
    [self beat];
    NSLog(@"[ArcRing] audio link ready, address %d, switched off %d", self.endpoint != nil, AudioRelay.switchedOff);
}

- (void)renewToken {
    uint32_t t = 0;
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(t), (uint8_t *)&t) != errSecSuccess || !t) t = arc4random() | 1;
    self.token = t;
    [[NSUserDefaults standardUserDefaults] setObject:@(t) forKey:@"audioToken"];
    [self publishToken];
}
- (void)publishToken { notify_set_state(self.tokenTok, self.token); notify_post("com.arcring.token"); }

- (BOOL)ownMic { return [[NSUserDefaults standardUserDefaults] boolForKey:@"useOwnMic"]; }
- (void)setOwnMic:(BOOL)on { [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"useOwnMic"]; [self publishOwnMic]; }
- (void)publishOwnMic { notify_set_state(self.ownTok, self.ownMic ? 1 : 0); notify_post("com.arcring.ownmic"); }

+ (BOOL)switchedOff { return access("/var/mobile/arcring-tap-off", F_OK) == 0 || access("/var/mobile/Media/arcring-tap-off", F_OK) == 0; }

- (void)beat {
    static int wasOff = -1; int off = AudioRelay.switchedOff;
    if (off != wasOff) { wasOff = off; notify_set_state(self.offTok, (uint64_t)off); notify_post("com.arcring.tapoff"); }
    notify_set_state(self.awakeTok, ((uint64_t)++self.beats << 32) | (uint32_t)getpid());
}

// Every address the main iPhone could reach us on: home Wi-Fi (en0) and our own Personal Hotspot (bridge100/ap1).
// The hotspot link between the two phones keeps working during a call even when mobile data drops.
- (NSArray<NSString *> *)localAddresses {
    struct ifaddrs *list = NULL; NSMutableArray *found = [NSMutableArray new];
    if (getifaddrs(&list) == 0) {
        for (struct ifaddrs *i = list; i; i = i->ifa_next) {
            if (!i->ifa_name || !i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
            if (!arc_streq(i->ifa_name, "en0") && !arc_prefix(i->ifa_name, "bridge") && !arc_streq(i->ifa_name, "ap1")) continue;
            char buf[INET_ADDRSTRLEN];
            if (!inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, buf, sizeof(buf))) continue;
            NSString *ip = @(buf);
            if (![ip hasPrefix:@"169.254."] && ![found containsObject:ip]) [found addObject:ip];
        }
        freeifaddrs(list);
    }
    return found;
}

- (NSString *)endpoint {
    NSArray *ips = [self localAddresses];
    return ips.count ? [NSString stringWithFormat:@"%@:%u:%08x", [ips componentsJoinedByString:@","], kAudioPort, self.token] : nil;
}

- (void)setCallActive:(BOOL)on { _call = on; if (!on) _muted = NO; [self publishCall]; }
- (void)setMuted:(BOOL)muted { _muted = muted; [self publishCall]; }
- (void)publishCall {
    uint64_t state = self.call ? (self.muted ? 3 : 1) : 0;       // bit 0: call audio wanted, bit 1: muted
    if (state == self.published) return;
    self.published = state;
    notify_set_state(self.callTok, state);
    notify_post("com.arcring.call");
    NSLog(@"[ArcRing] call audio %@", !state ? @"off" : state == 3 ? @"ON, muted" : @"ON");
}
@end
