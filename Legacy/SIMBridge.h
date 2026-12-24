#import <Foundation/Foundation.h>

// Jailbreak-only SIM bridge for the iPhone 5 (iOS 10, h3lix). Uses private Apple frameworks at runtime:
//   calls  -> TelephonyUtilities (TUCallCenter): see ringing calls with the caller's number, answer, decline, hang up, dial
//   texts  -> CoreTelephony CTMessageCenter (fallback IMCore) to send SMS with no confirmation screen
//   inbox  -> reads new incoming texts from /var/mobile/Library/SMS/sms.db
// Needs the entitlements in ent.plist (signed by ldid at build time).
@interface SIMBridge : NSObject
/// Called on the main queue with packets for the main iPhone (incoming_call, call_dialing, call_active, call_held, call_ended, sms).
@property(nonatomic, copy) void (^emit)(NSDictionary *packet);
/// After every look at the calls: is there any call, and is there one with sound (dialing, active or held)?
@property(nonatomic, copy) void (^callsChange)(BOOL any, BOOL voice);
/// The main iPhone pressed mute / unmute.
@property(nonatomic, copy) void (^muteChange)(BOOL muted);
@property(nonatomic, readonly) NSString *lastError;
- (void)start;
- (BOOL)callAction:(NSString *)action callID:(NSString *)callID;
- (BOOL)dial:(NSString *)number requestID:(NSString *)requestID;
- (void)sendSMS:(NSString *)text to:(NSString *)number done:(void (^)(NSString *status))done;
/// Report every call that is up right now (after the main iPhone reconnects).
- (void)resendCurrentCalls;
/// The call that this "dial" started is still there (or about to show up).
- (BOOL)isDialUp:(NSString *)requestID;
/// Send the texts again that the main iPhone has not confirmed.
- (void)resendTexts;
/// The main iPhone has stored this text. NO if the id is not one of ours.
- (BOOL)confirmText:(NSString *)messageID;
@end
