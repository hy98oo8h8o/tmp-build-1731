#import <Foundation/Foundation.h>

/// EXPERIMENT, off unless the file /var/mobile/Media/arcring-beacon-on exists.
/// Sends an iBeacon while a call rings, so iOS starts ArcRing on the main iPhone even after it was swiped away.
/// iOS strips beacon data from ordinary background apps. In our logs the Bluetooth server lists this app as "unsigned" and
/// never follows its foreground/background state (it does for Settings), so it may let us through: unproven until a second
/// phone has seen the beacon. Public API only, on its own manager: the normal Bluetooth link is not touched.
@interface WakeBeacon : NSObject
/// The beacon's UUID for the main iPhone (random, made once), or nil when the experiment is off or Bluetooth refused.
- (NSString *)uuid;
- (void)setRinging:(BOOL)ringing;
@end
