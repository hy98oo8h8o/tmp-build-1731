#import "TCPLink.h"
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <fcntl.h>
#include <unistd.h>
#include <mach/mach_time.h>

static const uint16_t kControlPort = 47497;
static const NSUInteger kMaxStrangers = 4, kMaxFrame = 65536, kMaxStrangerFrame = 4096, kMaxWaiting = 512 * 1024;

static double Uptime(void) {                                     // seconds; does not jump when the clock is set
    static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

// One connection. Only touched on the link's queue.
@interface ArcClient : NSObject
@property(nonatomic) unsigned number;
@property(nonatomic) int fd;
@property(nonatomic) BOOL approved, introduced, pings, writing, closed;
@property(nonatomic) double since, heard, stuckSince;
@property(nonatomic, strong) dispatch_source_t readSource, writeSource;
@property(nonatomic, strong) NSMutableData *in, *out;
@end
@implementation ArcClient
@end

@interface TCPLink () <NSNetServiceDelegate>
@property(nonatomic) int listenSock;
@property(nonatomic) unsigned lastNumber;
@property(nonatomic, strong) dispatch_source_t acceptSource, timer;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) NSMutableArray<ArcClient *> *clients;
@property(nonatomic, strong) NSNetService *bonjour;
@property(atomic, readwrite) BOOL connected;
@property(atomic) double mainAlive;                              // when the app's main thread last ran
@property(nonatomic) unsigned ticks;
@end

@implementation TCPLink

- (void)start {
    self.queue = dispatch_queue_create("arcring.tcp", DISPATCH_QUEUE_SERIAL);
    self.listenSock = -1;
    self.clients = [NSMutableArray new];
    self.mainAlive = Uptime();
    [self publish];
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{ [weakSelf openListener]; });
    self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_timer(self.timer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
    dispatch_source_set_event_handler(self.timer, ^{ [weakSelf tick]; });
    dispatch_resume(self.timer);
    [[NSNotificationCenter defaultCenter] addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
        typeof(self) me = weakSelf; if (me) dispatch_async(me.queue, ^{ [me healListener]; });
    }];
}

- (void)tick {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ weakSelf.mainAlive = Uptime(); });
    double now = Uptime();
    for (ArcClient *c in self.clients.copy) {
        // a stranger gets 10 s to say who it is, and 3 minutes for somebody to tap GO
        if (!c.approved && now - c.since > (c.introduced ? 180 : 10)) { [self close:c reason:@"not approved in time"]; continue; }
        // our packets do not get through although the socket looks open
        if (c.out.length && now - c.stuckSince > 10) { [self close:c reason:@"nothing gets through"]; continue; }
        // It used to send a heartbeat (every 20 s at the slowest) and stopped: frozen or out of range. Without this
        // connection the packets go over Bluetooth, which wakes the app on the main iPhone.
        if (c.approved && c.pings && now - c.heard > 50) [self close:c reason:@"heartbeat stopped"];
    }
    // iOS kills ("defuncts") listening sockets while an app is suspended: check every 10 s and reopen if it is dead
    if (++self.ticks % 5 == 0) [self healListener];
}

#pragma mark listening

- (void)publish {
    self.bonjour = [[NSNetService alloc] initWithDomain:@"" type:@"_arcring._tcp." name:@"ArcRing iPhone 5" port:kControlPort];
    self.bonjour.delegate = self;
    [self.bonjour publish];
}
- (void)netService:(NSNetService *)sender didNotPublish:(NSDictionary<NSString *, NSNumber *> *)error {
    NSLog(@"[ArcRing] Bonjour did not publish (%@), trying again", error[NSNetServicesErrorCode]);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (self.bonjour == sender) [self publish]; });
}

- (BOOL)listenerAlive {
    if (self.listenSock < 0) return NO;
    int probe = socket(AF_INET, SOCK_STREAM, 0);
    if (probe < 0) return YES;
    int yes = 1; setsockopt(probe, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    struct sockaddr_in a = {0}; a.sin_family = AF_INET; a.sin_port = htons(kControlPort); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    BOOL ok = connect(probe, (struct sockaddr *)&a, sizeof(a)) == 0;   // to ourselves: answers at once
    close(probe);
    return ok;
}

- (void)healListener {
    if ([self listenerAlive]) return;
    NSLog(@"[ArcRing] Wi-Fi control port was closed by iOS, reopening");
    if (self.acceptSource) { dispatch_source_cancel(self.acceptSource); self.acceptSource = nil; }   // closes the socket too
    self.listenSock = -1;
    for (ArcClient *c in self.clients.copy) [self close:c reason:@"port was closed"];
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{ [weakSelf openListener]; });   // after the old socket is really closed; otherwise the next check
}

- (void)openListener {
    if (self.listenSock >= 0) return;
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) return;
    int yes = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in a = {0}; a.sin_family = AF_INET; a.sin_port = htons(kControlPort); a.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0 || listen(s, 8) != 0) { NSLog(@"[ArcRing] control port %u failed %d", kControlPort, errno); close(s); return; }
    fcntl(s, F_SETFL, O_NONBLOCK);
    self.listenSock = s;
    __weak typeof(self) weakSelf = self;
    self.acceptSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, s, 0, self.queue);
    dispatch_source_set_event_handler(self.acceptSource, ^{ [weakSelf acceptFrom:s]; });
    dispatch_source_set_cancel_handler(self.acceptSource, ^{ close(s); });
    dispatch_resume(self.acceptSource);
    NSLog(@"[ArcRing] Wi-Fi control link listening on %u", kControlPort);
}

#pragma mark connections

- (ArcClient *)client:(unsigned)number {
    for (ArcClient *c in self.clients) if (c.number == number) return c;
    return nil;
}
- (ArcClient *)mainClient {
    for (ArcClient *c in self.clients) if (c.approved) return c;
    return nil;
}

- (void)acceptFrom:(int)listener {
    struct sockaddr_in peer = {0}; socklen_t plen = sizeof(peer);
    int fd = accept(listener, (struct sockaddr *)&peer, &plen);
    if (fd < 0) return;
    if (peer.sin_addr.s_addr == htonl(INADDR_LOOPBACK)) { close(fd); return; }   // our own liveness probe
    // too many strangers: the oldest one goes (a silent one first), never the main iPhone
    ArcClient *oldest = nil; NSUInteger strangers = 0;
    for (ArcClient *c in self.clients) if (!c.approved) { strangers++; if (!oldest || (oldest.introduced && !c.introduced)) oldest = c; }
    if (strangers >= kMaxStrangers) [self close:oldest reason:@"too many connections"];

    int yes = 1, idle = 10, every = 5, count = 3, giveUp = 15;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    // a phone that walks out of range never says goodbye: notice within about 25 s instead of 2 hours
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &yes, sizeof(yes));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, sizeof(idle));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &every, sizeof(every));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &count, sizeof(count));
    setsockopt(fd, IPPROTO_TCP, TCP_RXT_CONNDROPTIME, &giveUp, sizeof(giveUp));
    fcntl(fd, F_SETFL, O_NONBLOCK);

    ArcClient *c = [ArcClient new];
    c.number = ++self.lastNumber; c.fd = fd; c.since = c.heard = Uptime();
    c.in = [NSMutableData new]; c.out = [NSMutableData new];
    [self.clients addObject:c];
    __weak typeof(self) weakSelf = self; __weak ArcClient *weakClient = c;
    c.readSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, self.queue);
    c.writeSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, fd, 0, self.queue);
    dispatch_source_set_event_handler(c.readSource, ^{ ArcClient *me = weakClient; if (me) [weakSelf readFrom:me]; });
    dispatch_source_set_event_handler(c.writeSource, ^{ ArcClient *me = weakClient; if (me) [weakSelf flush:me]; });
    // the socket may only be closed when both sources have let go of it, or a new connection could get the same number
    __block int users = 2;
    dispatch_block_t letGo = ^{ if (--users == 0) close(fd); };
    dispatch_source_set_cancel_handler(c.readSource, letGo);
    dispatch_source_set_cancel_handler(c.writeSource, letGo);
    dispatch_resume(c.readSource);                               // writeSource stays paused until there is something to write
    NSLog(@"[ArcRing] connection %u over Wi-Fi", c.number);
}

- (void)close:(ArcClient *)c reason:(NSString *)reason {
    if (!c || c.closed) return;
    c.closed = YES;
    if (!c.writing) dispatch_resume(c.writeSource);              // a paused source must not be released
    dispatch_source_cancel(c.readSource); dispatch_source_cancel(c.writeSource);
    [self.clients removeObject:c];
    BOOL was = c.approved; unsigned number = c.number;
    if (was) self.connected = NO;
    NSLog(@"[ArcRing] connection %u closed: %@%@", number, reason, was ? @" (main iPhone)" : @"");
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.onClosed) self.onClosed(number, was); });
}

- (void)readFrom:(ArcClient *)c {
    if (c.closed) return;
    uint8_t chunk[4096];
    ssize_t n = recv(c.fd, chunk, sizeof(chunk), 0);
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) return;
    if (n <= 0) { [self close:c reason:n == 0 ? @"other side closed" : @"error"]; return; }
    c.heard = Uptime();
    [c.in appendBytes:chunk length:(NSUInteger)n];
    while (!c.closed && c.in.length >= 4) {
        uint32_t length = 0; [c.in getBytes:&length length:4]; length = CFSwapInt32BigToHost(length);
        if (!length || length > (c.approved ? kMaxFrame : kMaxStrangerFrame)) { [self close:c reason:@"not our language"]; return; }
        if (c.in.length < length + 4) break;
        NSData *payload = [c.in subdataWithRange:NSMakeRange(4, length)];
        [c.in replaceBytesInRange:NSMakeRange(0, length + 4) withBytes:NULL length:0];
        id packet = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
        if ([packet isKindOfClass:NSDictionary.class]) [self handle:packet from:c];
    }
}

- (void)handle:(NSDictionary *)packet from:(ArcClient *)c {
    id type = packet[@"type"], ident = packet[@"id"];
    if (c.approved && [type isEqual:@"relay_check"]) {
        // Heartbeat: answered right here, so a busy main thread (Messages engine starting, a call coming in) never makes
        // the main iPhone think we are dead. But if the main thread is really stuck, say nothing: then we ARE dead.
        c.pings = YES;
        if ([ident isKindOfClass:NSString.class] && [ident length] == 36 && Uptime() - self.mainAlive < 20)
            [self write:@{@"type": @"relay_checked", @"id": ident} to:c];
        return;
    }
    if (!c.approved) {
        if (![type isEqual:@"wifi_hello"]) return;               // strangers can introduce themselves, nothing else
        c.introduced = YES;
    }
    BOOL approved = c.approved; unsigned number = c.number;
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.onPacket) self.onPacket(packet, number, approved); });
}

- (BOOL)approve:(unsigned)number {
    __block BOOL ok = NO;
    dispatch_sync(self.queue, ^{                                 // the queue never waits for the main thread, so this cannot lock up
        ArcClient *c = [self client:number]; if (!c) return;
        ArcClient *before = [self mainClient];
        if (before && before != c) { before.approved = NO; [self close:before reason:@"replaced by a newer connection"]; }
        c.approved = YES; self.connected = YES; ok = YES;
    });
    return ok;
}

- (void)drop:(unsigned)number { dispatch_async(self.queue, ^{ [self close:[self client:number] reason:@"refused"]; }); }

#pragma mark sending

- (void)send:(NSDictionary *)packet { dispatch_async(self.queue, ^{ [self write:packet to:[self mainClient]]; }); }
- (void)send:(NSDictionary *)packet toClient:(unsigned)number { dispatch_async(self.queue, ^{ [self write:packet to:[self client:number]]; }); }

- (void)write:(NSDictionary *)packet to:(ArcClient *)c {
    if (!c || c.closed) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:packet options:0 error:NULL];
    if (!data || data.length > kMaxFrame) { NSLog(@"[ArcRing] packet too large, not sent (%lu)", (unsigned long)data.length); return; }
    if (c.out.length + data.length > kMaxWaiting) { [self close:c reason:@"too much waiting"]; return; }
    if (!c.out.length) c.stuckSince = Uptime();
    uint32_t length = CFSwapInt32HostToBig((uint32_t)data.length);
    [c.out appendBytes:&length length:4];
    [c.out appendData:data];
    if (!c.writing) [self flush:c];
}

// Writes what fits and lets iOS tell us when there is room for more. Never waits.
- (void)flush:(ArcClient *)c {
    if (c.closed) return;
    while (c.out.length) {
        ssize_t n = send(c.fd, c.out.bytes, c.out.length, 0);
        if (n > 0) { [c.out replaceBytesInRange:NSMakeRange(0, (NSUInteger)n) withBytes:NULL length:0]; c.stuckSince = Uptime(); continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS)) break;
        [self close:c reason:@"cannot send"]; return;
    }
    BOOL more = c.out.length > 0;
    if (more && !c.writing) { c.writing = YES; dispatch_resume(c.writeSource); }
    else if (!more && c.writing) { c.writing = NO; dispatch_suspend(c.writeSource); }
}
@end
