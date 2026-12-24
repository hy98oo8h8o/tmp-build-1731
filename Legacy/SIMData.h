#import <Foundation/Foundation.h>
@class SIMBridge;

// Everything the main iPhone may ask the SIM phone besides calls and new texts: old texts, call history, contacts, phone status, find my
// phone, carrier codes, deleting texts. Calls come first: while one is up nothing here runs, and what was asked waits until it is over.
// Databases are only read, on their own queue. Changes go through Apple's frameworks and only touch what the packet names.
@interface SIMData : NSObject
- (instancetype)initWithBridge:(SIMBridge *)sim;
/// Main queue: a packet for the main iPhone.
@property(nonatomic, copy) void (^emit)(NSDictionary *packet);
/// Is the main iPhone there / over Wi-Fi? (Long lists are not sent over Bluetooth.)
@property(nonatomic, copy) BOOL (^linked)(void);
@property(nonatomic, copy) BOOL (^overWiFi)(void);
@property(nonatomic) BOOL callsUp;
/// Right after hello: what this phone can do, and its status.
- (void)greet;
/// YES when the packet was one of ours. Only for packets of the approved main iPhone.
- (BOOL)handle:(NSDictionary *)packet;
- (void)everyFiveSeconds;
/// Somebody touched this phone: stop the "find" sound.
- (void)touched;
@end
