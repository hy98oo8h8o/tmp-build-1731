#import <Foundation/Foundation.h>

// Control link to the main iPhone over Wi-Fi or this phone's Personal Hotspot (TCP :47497, Bonjour _arcring._tcp).
// Same framing as Bluetooth: 4-byte big-endian length + JSON.
// Anybody on the network can open a connection, so every connection starts as a stranger: it may only introduce itself.
// Exactly one connection is "the main iPhone", and only approve: makes it that. A stranger never disturbs that one.
@interface TCPLink : NSObject
/// Main queue. client = number of the connection the packet came from; approved = that is the main iPhone.
@property(nonatomic, copy) void (^onPacket)(NSDictionary *packet, unsigned client, BOOL approved);
/// Main queue. A connection is gone; wasApproved = it was the main iPhone.
@property(nonatomic, copy) void (^onClosed)(unsigned client, BOOL wasApproved);
/// The main iPhone is connected.
@property(atomic, readonly) BOOL connected;
- (void)start;
/// This connection is the main iPhone from now on. Replaces the one before. NO when it is already gone.
- (BOOL)approve:(unsigned)client;
/// To the main iPhone.
- (void)send:(NSDictionary *)packet;
/// To a connection that is not approved (yet).
- (void)send:(NSDictionary *)packet toClient:(unsigned)client;
- (void)drop:(unsigned)client;
@end
