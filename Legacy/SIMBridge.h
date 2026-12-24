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
- (void)sendSMS:(NSString *)text to:(NSString *)number requestID:(NSString *)requestID done:(void (^)(NSString *status))done;
/// Report every call that is up right now (after the main iPhone reconnects).
- (void)resendCurrentCalls;
/// Codes: a text (SMS) with a verification code is passed on unchanged as an iMessage to this email address, so
/// that Messages on the main iPhone offers it. nil or "" = off (the default). Only
/// when iMessage is already active with this SIM's own number; it is never switched on from here. Never as an SMS. Returns a plain sentence,
/// or nil when the address is not an email address (the old one then stays).
- (NSString *)setCodesAddress:(NSString *)address requestID:(NSString *)requestID;
/// The call that this "dial" started is still there (or about to show up).
- (BOOL)isDialUp:(NSString *)requestID;
/// Send the texts again that the main iPhone has not confirmed.
- (void)resendTexts;
/// Carrier codes (*141#): handed to iOS once. NO when that is not possible. Whether it worked comes from the network.
- (BOOL)dialCode:(NSString *)code;
@property(nonatomic, readonly) BOOL canDialCodes, canSwap;
/// The id of a text on this phone. Texts that the main iPhone sent keep the id it gave them: see sentRows (row -> that id).
+ (NSString *)idForRow:(long long)row;
@property(nonatomic, readonly) NSDictionary<NSString *, NSString *> *sentRows;
/// 0 = not one of ours.
- (long long)rowForID:(NSString *)messageID;
@property(nonatomic, readonly) NSString *codesAddress;
/// iOS's own message service, connected. May take a moment: never during a call.
- (id)messageService;
/// The main iPhone has stored this text. NO if the id is not one of ours.
- (BOOL)confirmText:(NSString *)messageID;
@end
