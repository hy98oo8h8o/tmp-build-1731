#import "SIMBridge.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <sqlite3.h>
#import "CodeDetect.h"

#define MSG(ret, ...) ((ret (*)(id, SEL, ##__VA_ARGS__))objc_msgSend)

static id Call0(id target, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    return [target respondsToSelector:s] ? MSG(id)(target, s) : nil;
}
static id Call1(id target, NSString *sel, id a) {
    SEL s = NSSelectorFromString(sel);
    return [target respondsToSelector:s] ? MSG(id, id)(target, s, a) : nil;
}
static int IntOf(id target, NSString *sel, int fallback) {
    SEL s = NSSelectorFromString(sel);
    return [target respondsToSelector:s] ? MSG(int)(target, s) : fallback;
}
static BOOL BoolOf(id target, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    return [target respondsToSelector:s] ? MSG(BOOL)(target, s) : NO;
}
static NSString *StringOrNil(id value) {
    return [value isKindOfClass:NSString.class] && [(NSString *)value length] ? value : nil;
}

// TUCallStatus (iOS 10): 1 active, 2 held, 3 sending (outgoing, dialing), 4 ringing (incoming), 5 disconnecting, 6 disconnected
enum { kActive = 1, kHeld = 2, kSending = 3, kRinging = 4, kDisconnecting = 5, kDisconnected = 6 };
// The main iPhone knows this wording ("Sending" + "no confirmation") as a final answer of its own: neither sent nor failed.
static NSString *const kNoConfirmation = @"Sending… no confirmation from the network";
static BOOL IsUp(int status) { return status == kActive || status == kHeld || status == kSending || status == kRinging; }

@interface SIMBridge ()
@property(nonatomic, strong) id center;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *known;       // callID -> last status
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *dialAlias;   // id of the main iPhone's "dial" -> callID
@property(nonatomic, copy) NSString *dialID;                                           // dialled, its call has not shown up yet
@property(nonatomic, strong) NSDate *dialDate;
@property(nonatomic) BOOL dialCancelled;                                               // hung up before the call even showed up
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic) sqlite3 *db;
@property(nonatomic) long long lastRow;
@property(nonatomic, readwrite) NSString *lastError;
@property(nonatomic, strong) NSMutableDictionary<NSString *, id> *callObjects;         // to log why a call ended
// texts out: one at a time
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *outbox;
@property(nonatomic) BOOL sending, messagesAppDead;
@property(nonatomic) NSTimeInterval codeAt, switchAt;                                    // last carrier code / last swap
@property(nonatomic, copy) NSString *switchID;
@property(nonatomic) long long codesRow;                                               // every row up to here was looked at for codes
@property(nonatomic, copy) void (^radioResult)(int result);              // 1 sent, 0 refused, -1 no answer
// texts in: rows the main iPhone has not confirmed yet
@property(nonatomic, strong) NSMutableOrderedSet<NSNumber *> *unconfirmed;
@end

@implementation SIMBridge

- (void)start {
    dlopen("/System/Library/PrivateFrameworks/TelephonyUtilities.framework/TelephonyUtilities", RTLD_NOW);
    dlopen("/System/Library/PrivateFrameworks/IMCore.framework/IMCore", RTLD_NOW);
    dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_NOW);
    self.center = Call0(NSClassFromString(@"TUCallCenter"), @"sharedInstance");
    self.known = [NSMutableDictionary new];
    self.callObjects = [NSMutableDictionary new];
    self.dialAlias = [NSMutableDictionary new];
    self.outbox = [NSMutableArray new];
    NSUserDefaults *store = [NSUserDefaults standardUserDefaults];
    self.unconfirmed = [NSMutableOrderedSet new];
    for (id row in [store arrayForKey:@"unconfirmedSMSRows"]) if ([row isKindOfClass:NSNumber.class]) [self.unconfirmed addObject:row];
    self.lastRow = [store objectForKey:@"lastSMSRow"] ? [store integerForKey:@"lastSMSRow"] : -1;
    [self openInbox];
    [self watchRadioResults];
    for (NSString *name in @[@"TUCallCenterCallStatusChangedNotification", @"TUCallCenterVideoCallStatusChangedNotification", @"TUCallCenterCallConnectedNotification"]) {
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(callsChanged) name:name object:nil];
    }
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    NSLog(@"[ArcRing] SIM bridge started: TUCallCenter=%@ inbox=%@ unconfirmed texts=%lu", self.center ? @"yes" : @"NO",
          self.db ? @"yes" : @"NO", (unsigned long)self.unconfirmed.count);
}

- (void)tick {
    [self pollCalls];
    static int n = 0;
    if (++n % 2 == 0) [self pollInbox];
}

#pragma mark calls

- (void)callsChanged {
    if (NSThread.isMainThread) [self pollCalls];
    else dispatch_async(dispatch_get_main_queue(), ^{ [self pollCalls]; });
}

- (NSString *)idFor:(id)call {
    NSString *uuid = StringOrNil(Call0(call, @"callUUID")) ?: StringOrNil(Call0(call, @"uniqueProxyIdentifier"));
    if (uuid.length == 36) return uuid.uppercaseString;
    // older builds: derive a stable 36-char id from the object address
    return [NSString stringWithFormat:@"00000000-0000-4000-8000-%012lX", (unsigned long)(uintptr_t)(__bridge void *)call];
}

- (NSString *)numberFor:(id)call {
    id handle = Call0(call, @"handle");
    NSString *n = StringOrNil(Call0(handle, @"value")) ?: StringOrNil(Call0(call, @"destinationID"));
    return n ?: @"";
}

- (NSArray *)currentCalls {
    NSArray *calls = Call0(self.center, @"currentCalls");
    if (![calls isKindOfClass:NSArray.class]) return @[];
    if (!self.codeAt || NSProcessInfo.processInfo.systemUptime - self.codeAt > 90) return calls;
    NSMutableArray *real = [NSMutableArray new];                 // a carrier code that iOS lists as a call for a moment is not a call
    for (id call in calls) { NSString *n = [self numberFor:call]; if (!([n hasSuffix:@"#"] && ([n hasPrefix:@"*"] || [n hasPrefix:@"#"]))) [real addObject:call]; }
    return real;
}

// Exactly the call with this id (or the one that belongs to this "dial" id). Never a different one.
- (id)callWithID:(NSString *)callID {
    NSString *wanted = self.dialAlias[callID.uppercaseString] ?: callID;
    for (id call in [self currentCalls]) if ([[self idFor:call] caseInsensitiveCompare:wanted] == NSOrderedSame && IsUp(IntOf(call, @"status", 0))) return call;
    return nil;
}

- (BOOL)isDialUp:(NSString *)requestID {
    return (self.dialID && [self.dialID caseInsensitiveCompare:requestID] == NSOrderedSame) || [self callWithID:requestID] != nil;
}

- (NSUInteger)callsUp {
    NSUInteger n = 0;
    for (id call in [self currentCalls]) if (IsUp(IntOf(call, @"status", 0))) n++;
    return n;
}

- (BOOL)isIncoming:(id)call status:(int)status before:(int)before {
    return BoolOf(call, @"isIncoming") || (!BoolOf(call, @"isOutgoing") && (status == kRinging || before == kRinging));
}

- (void)announce:(id)call id:(NSString *)cid status:(int)status before:(int)before {
    BOOL incoming = [self isIncoming:call status:status before:before];
    if (status == kRinging && incoming) {
        NSString *name = StringOrNil(Call0(call, @"callerNameFromNetwork")) ?: StringOrNil(Call0(call, @"displayName")) ?: @"";
        NSString *number = [self numberFor:call];
        if ([name isEqualToString:number]) name = @"";
        [self send:@{@"type": @"incoming_call", @"id": cid, @"callerNumber": number, @"callerName": name}];
    } else if (status == kSending && !incoming) {
        NSMutableDictionary *p = [@{@"type": @"call_dialing", @"id": cid, @"callerNumber": [self numberFor:call]} mutableCopy];
        NSString *request = [self.dialAlias allKeysForObject:cid].firstObject;
        if (request) p[@"body"] = request;                       // which "dial" this call belongs to
        [self send:p];
    } else if (status == kActive) {
        // on an outgoing call "active" comes from the network at the moment the other person answers (checked in the logs)
        [self send:@{@"type": @"call_active", @"id": cid, @"callerNumber": [self numberFor:call]}];
    } else if (status == kHeld) {
        [self send:@{@"type": @"call_held", @"id": cid, @"callerNumber": [self numberFor:call]}];
    }
}

- (void)pollCalls {
    if (!self.center) return;
    NSMutableSet *seen = [NSMutableSet new];
    if (self.dialID && [self.dialDate timeIntervalSinceNow] < -20) { self.dialID = nil; self.dialCancelled = NO; }
    for (id call in [self currentCalls]) {
        NSString *cid = [self idFor:call];
        [seen addObject:cid];
        self.callObjects[cid] = call;
        int status = IntOf(call, @"status", 0);
        int before = self.known[cid].intValue;
        if (status == before) continue;
        self.known[cid] = @(status);
        NSLog(@"[ArcRing] call %@ status %d -> %d", cid, before, status);
        if (before == 0 && self.dialID && ![self isIncoming:call status:status before:before]) {   // the call we just dialled
            self.dialAlias[self.dialID] = cid; self.dialID = nil;
            if (self.dialCancelled) { self.dialCancelled = NO; [self endCall:call id:cid]; continue; }
        }
        if (IsUp(status)) [self announce:call id:cid status:status before:before];
        else if ((status == kDisconnecting || status == kDisconnected) && before != kDisconnecting && before != kDisconnected)
            [self send:@{@"type": @"call_ended", @"id": cid}];
    }
    for (NSString *cid in self.known.allKeys) {
        if ([seen containsObject:cid]) continue;
        int last = self.known[cid].intValue;
        [self.known removeObjectForKey:cid];
        id gone = self.callObjects[cid]; [self.callObjects removeObjectForKey:cid];
        for (NSString *request in [self.dialAlias allKeysForObject:cid]) [self.dialAlias removeObjectForKey:request];
        NSLog(@"[ArcRing] call %@ gone: disconnectedReason=%d status=%d", cid, IntOf(gone, @"disconnectedReason", -1), IntOf(gone, @"status", -1));
        if (last != kDisconnecting && last != kDisconnected) [self send:@{@"type": @"call_ended", @"id": cid}];
    }
    if (self.callsChange) {
        BOOL voice = NO, any = NO;
        for (NSNumber *s in self.known.allValues) { int v = s.intValue; if (IsUp(v)) any = YES; if (v == kActive || v == kHeld || v == kSending) voice = YES; }
        self.callsChange(any, voice);
    }
}

- (void)resendCurrentCalls {
    [self pollCalls];                                            // anything new goes out as usual first
    for (id call in [self currentCalls]) {
        int status = IntOf(call, @"status", 0);
        if (IsUp(status)) [self announce:call id:[self idFor:call] status:status before:0];
    }
}

// Ends this one call. Retries, and uses "end all calls" only when it is the only call there is.
- (void)endCall:(id)call id:(NSString *)cid {
    Call1(self.center, @"disconnectCall:", call);
    __weak typeof(self) weakSelf = self;
    for (int attempt = 1; attempt <= 2; attempt++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(attempt * 1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SIMBridge *me = weakSelf; id still = [me callWithID:cid];
            if (!still) return;
            NSLog(@"[ArcRing] hang-up: call still up, trying again (%d)", attempt);
            SEL all = NSSelectorFromString(@"disconnectAllCalls");
            if (attempt == 2 && [me callsUp] == 1 && [me.center respondsToSelector:all]) ((void (*)(id, SEL))objc_msgSend)(me.center, all);
            else Call1(me.center, @"disconnectCall:", still);
        });
    }
}

- (BOOL)answer:(id)call id:(NSString *)cid {
    if (![self.center respondsToSelector:NSSelectorFromString(@"answerCall:")]) return NO;
    if (IntOf(call, @"status", 0) != kRinging) return YES;      // already answered: a repeated tap changes nothing
    Call1(self.center, @"answerCall:", call);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        SIMBridge *me = weakSelf; id still = [me callWithID:cid];
        if (!still || IntOf(still, @"status", 0) != kRinging) return;
        NSLog(@"[ArcRing] answer: still ringing, trying again");
        Call1(me.center, @"answerCall:", still);
    });
    return YES;
}

- (BOOL)callAction:(NSString *)action callID:(NSString *)callID {
    BOOL hangup = [action isEqualToString:@"decline"] || [action isEqualToString:@"hangup"];
    id call = [self callWithID:callID];
    if (!call && hangup) {
        if (self.dialID && [self.dialID caseInsensitiveCompare:callID] == NSOrderedSame) self.dialCancelled = YES;   // end it as soon as it shows up
        [self send:@{@"type": @"call_ended", @"id": callID}];    // nothing (left) to end: let the main iPhone close its call screen
        return YES;
    }
    // A second call. The id is the call that shall be heard now, so a repeated packet changes nothing, and never another call.
    if ([action isEqualToString:@"swap"] || [action isEqualToString:@"hold_answer"]) {
        if (!call) { self.lastError = @"That call is no longer on the SIM phone"; return NO; }
        int status = IntOf(call, @"status", 0); id active = nil;
        for (id c in [self currentCalls]) if (IntOf(c, @"status", 0) == kActive) active = c;
        if (status == kActive) return YES;                       // done already
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        if ([self.switchID isEqual:callID] && now - self.switchAt < 4) return YES;    // the same packet again while iOS is still at it
        self.switchID = callID; self.switchAt = now;
        self.lastError = @"The SIM phone cannot do this with these calls";
        if ([action isEqualToString:@"swap"]) {
            if (status != kHeld) return NO;
            if (active && [self callsUp] != 2) return NO;        // a third one (ringing) is there: which two is not clear
            SEL s = NSSelectorFromString(active ? @"swapCalls" : @"unholdCall:");
            if (![self.center respondsToSelector:s]) return NO;
            if (active) ((void (*)(id, SEL))objc_msgSend)(self.center, s); else MSG(void, id)(self.center, s, call);
            return YES;
        }
        if (status != kRinging) return NO;
        if (!active) return [self answer:call id:[self idFor:call]];
        if ([self callsUp] != 2) return NO;                      // one is on hold already: iOS would have to end one
        SEL s = NSSelectorFromString(@"holdActiveAndAnswerCall:");
        if (![self.center respondsToSelector:s]) return NO;
        MSG(void, id)(self.center, s, call);
        return YES;
    }
    // mute and keypad belong to "the call": fine as long as there is exactly one
    if (!call && ![action isEqualToString:@"answer"] && [self callsUp] == 1)
        for (id c in [self currentCalls]) if (IsUp(IntOf(c, @"status", 0))) call = c;
    if (!call) { self.lastError = @"That call is no longer on the SIM phone"; return NO; }
    NSString *cid = [self idFor:call];
    self.lastError = @"Call control is not available on this iOS";
    if ([action isEqualToString:@"answer"]) return [self answer:call id:cid];
    if (hangup) {
        if (![self.center respondsToSelector:NSSelectorFromString(@"disconnectCall:")]) return NO;
        [self endCall:call id:cid];
        return YES;
    }
    if ([action isEqualToString:@"mute"] || [action isEqualToString:@"unmute"]) {
        BOOL on = [action isEqualToString:@"mute"];
        if (self.muteChange) self.muteChange(on);                // the audio tap puts silence into the call: works on its own
        SEL s1 = NSSelectorFromString(@"setUplinkMuted:"), s2 = NSSelectorFromString(@"setIsUplinkMuted:");
        id target = [call respondsToSelector:s1] || [call respondsToSelector:s2] ? call : self.center;
        if ([target respondsToSelector:s1]) MSG(void, BOOL)(target, s1, on);
        else if ([target respondsToSelector:s2]) MSG(void, BOOL)(target, s2, on);
        NSLog(@"[ArcRing] mute %d", on);
        return YES;
    }
    if ([action hasPrefix:@"dtmf:"] && action.length > 5 && action.length <= 37) {
        SEL tone = NSSelectorFromString(@"playDTMFToneForKey:");
        if (![call respondsToSelector:tone]) return NO;
        for (NSUInteger i = 5; i < action.length; i++) {
            unichar key = [action characterAtIndex:i];
            if (!((key >= '0' && key <= '9') || key == '*' || key == '#')) { self.lastError = @"Unknown key"; return NO; }
        }
        for (NSUInteger i = 5; i < action.length; i++) {         // one key, or a whole code with a pause between the keys
            unsigned char key = (unsigned char)[action characterAtIndex:i];
            if (i == 5) { MSG(void, unsigned char)(call, tone, key); continue; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((i - 5) * 0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ MSG(void, unsigned char)(call, tone, key); });
        }
        return YES;
    }
    NSString *sel = [action isEqualToString:@"hold"] ? @"holdCall:" : [action isEqualToString:@"unhold"] ? @"unholdCall:" : nil;
    if (sel && [self.center respondsToSelector:NSSelectorFromString(sel)]) { MSG(void, id)(self.center, NSSelectorFromString(sel), call); return YES; }
    return NO;
}

- (BOOL)canSwap {
    return [self.center respondsToSelector:NSSelectorFromString(@"swapCalls")] && [self.center respondsToSelector:NSSelectorFromString(@"holdActiveAndAnswerCall:")];
}
- (BOOL)canDialCodes {
    return NSClassFromString(@"TUDialRequest") && [NSClassFromString(@"TUHandle") respondsToSelector:NSSelectorFromString(@"handleWithDestinationID:")]
        && [self.center respondsToSelector:NSSelectorFromString(@"dialWithRequest:")];
}
- (BOOL)dialCode:(NSString *)code {
    id telephony = Call0(Call0(self.center, @"providerManager"), @"telephonyProvider");
    if (!self.canDialCodes || !telephony) return NO;
    id request = Call1([NSClassFromString(@"TUDialRequest") alloc], @"initWithProvider:", telephony), handle = Call1(NSClassFromString(@"TUHandle"), @"handleWithDestinationID:", code);
    if (!request || !handle || ![request respondsToSelector:NSSelectorFromString(@"setHandle:")]) return NO;
    MSG(void, id)(request, NSSelectorFromString(@"setHandle:"), handle);
    SEL prompt = NSSelectorFromString(@"setShowUIPrompt:");
    if ([request respondsToSelector:prompt]) MSG(void, BOOL)(request, prompt, NO);
    self.codeAt = NSProcessInfo.processInfo.systemUptime;
    Call1(self.center, @"dialWithRequest:", request);            // a code is not a call, so "no call" is a normal result: never a second way
    return YES;
}

- (BOOL)dial:(NSString *)number requestID:(NSString *)requestID {
    self.dialID = requestID.uppercaseString; self.dialDate = [NSDate date]; self.dialCancelled = NO;
    // 1) TelephonyUtilities: same path the Phone app uses, no confirmation prompt
    Class Req = NSClassFromString(@"TUDialRequest"), Handle = NSClassFromString(@"TUHandle");
    id telephony = Call0(Call0(self.center, @"providerManager"), @"telephonyProvider");
    if (Req && Handle && telephony && [self.center respondsToSelector:NSSelectorFromString(@"dialWithRequest:")]) {
        id request = Call1([Req alloc], @"initWithProvider:", telephony);
        id handle = nil;
        SEL make = NSSelectorFromString(@"handleWithDestinationID:");
        if ([Handle respondsToSelector:make]) handle = MSG(id, id)(Handle, make, number);
        if (request && handle) {
            MSG(void, id)(request, NSSelectorFromString(@"setHandle:"), handle);
            SEL prompt = NSSelectorFromString(@"setShowUIPrompt:");
            if ([request respondsToSelector:prompt]) MSG(void, BOOL)(request, prompt, NO);
            id call = Call1(self.center, @"dialWithRequest:", request);
            NSLog(@"[ArcRing] dial via TUCallCenter -> %d", call != nil);
            if (call) { [self callsChanged]; return YES; }
        }
    }
    // 2) CoreTelephony's private CTCallDial (classic jailbreak path)
    void *ct = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_NOW);
    void (*dialFn)(CFStringRef) = ct ? (void (*)(CFStringRef))dlsym(ct, "CTCallDial") : NULL;
    if (dialFn) { dialFn((__bridge CFStringRef)number); NSLog(@"[ArcRing] dial via CTCallDial"); return YES; }
    self.dialID = nil;
    self.lastError = @"The SIM phone could not start the call";
    NSLog(@"[ArcRing] dial failed: center=%d telephony=%d", self.center != nil, telephony != nil);
    return NO;
}

#pragma mark texts

// Messages-app engine (IMCore). Needs a live connection to imagent first, otherwise sendMessage: silently does nothing.
- (void)connectMessages {
    id daemon = Call0(NSClassFromString(@"IMDaemonController"), @"sharedController") ?: Call0(NSClassFromString(@"IMDaemonController"), @"sharedInstance");
    if (daemon && !BoolOf(daemon, @"isConnected")) {
        // In the 0.6.x logs imagent was connected but no text ever went out. We never registered as a listener, which its
        // other clients all do: the likely reason, not proven. The radio below stays the fallback.
        SEL listen = NSSelectorFromString(@"addListenerID:capabilities:");
        if ([daemon respondsToSelector:listen]) MSG(BOOL, id, unsigned)(daemon, listen, @"com.example.arcring.legacy", 17159);
        SEL launch = NSSelectorFromString(@"connectToDaemonWithLaunch:");
        if ([daemon respondsToSelector:launch]) MSG(BOOL, BOOL)(daemon, launch, YES); else Call0(daemon, @"connectToDaemon");
        Call0(daemon, @"blockUntilConnected");
    }
}
- (id)messageService {
    [self connectMessages];
    return Call0(NSClassFromString(@"IMDaemonController"), @"sharedController") ?: Call0(NSClassFromString(@"IMDaemonController"), @"sharedInstance");
}
// name: smsService or iMessageService
- (id)service:(NSString *)name { return Call0(NSClassFromString(@"IMServiceImpl"), name) ?: Call0(NSClassFromString(@"IMService"), name); }
- (id)accountFor:(id)service { return service ? Call1(Call0(NSClassFromString(@"IMAccountController"), @"sharedInstance"), @"bestAccountForService:", service) : nil; }

- (BOOL)sendViaIMCore:(NSString *)text to:(NSString *)number service:(NSString *)name {
    [self connectMessages];
    id daemon = Call0(NSClassFromString(@"IMDaemonController"), @"sharedController") ?: Call0(NSClassFromString(@"IMDaemonController"), @"sharedInstance");
    id service = [self service:name], account = [self accountFor:service];
    BOOL only = [name isEqualToString:@"iMessageService"];       // this one may leave as an iMessage or not at all
    if (only && (!service || Call0(account, @"service") != service)) return NO;
    id handle = Call1(account, @"imHandleWithID:", number);
    id chat = Call1(Call0(NSClassFromString(@"IMChatRegistry"), @"sharedInstance"), @"chatForIMHandle:", handle);
    Class Msg = NSClassFromString(@"IMMessage");
    SEL make = NSSelectorFromString(@"instantMessageWithText:flags:");
    NSLog(@"[ArcRing] IMCore daemon=%d service=%d account=%d chat=%d", BoolOf(daemon, @"isConnected"), service != nil, account != nil, chat != nil);
    if (!chat || !Msg || ![Msg respondsToSelector:make]) return NO;
    if (only && Call0(Call0(chat, @"account"), @"service") != service) return NO;
    id message = MSG(id, id, unsigned long long)(Msg, make, [[NSAttributedString alloc] initWithString:text], 0x100005ULL);
    if (!message) return NO;
    Call1(chat, @"sendMessage:", message);
    return YES;
}

- (BOOL)sendViaCoreTelephony:(NSString *)text to:(NSString *)number {
    id mc = Call0(NSClassFromString(@"CTMessageCenter"), @"sharedMessageCenter");
    SEL s = NSSelectorFromString(@"sendSMSWithText:serviceCenter:toAddress:");
    if (!mc || ![mc respondsToSelector:s]) return NO;
    BOOL ok = MSG(BOOL, id, id, id)(mc, s, text, nil, number);
    NSLog(@"[ArcRing] CTMessageCenter send -> %d", ok);
    return ok;
}

// The radio's own answer for texts sent through CoreTelephony: really sent, or refused by the network.
static void RadioEvent(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *event = [(__bridge NSString *)name copy];
    BOOL sent = [event isEqualToString:@"kCTMessageSentNotification"], failed = [event isEqualToString:@"kCTMessageSendErrorNotification"];
    if (!sent && !failed) return;
    SIMBridge *me = (__bridge SIMBridge *)observer;              // lives as long as the app
    dispatch_async(dispatch_get_main_queue(), ^{ if (me.radioResult) me.radioResult(sent ? 1 : 0); });
}
- (void)watchRadioResults {
    CFNotificationCenterRef (*center)(void) = (CFNotificationCenterRef (*)(void))dlsym(RTLD_DEFAULT, "CTTelephonyCenterGetDefault");
    void (*add)(CFNotificationCenterRef, const void *, CFNotificationCallback, CFStringRef, const void *, CFNotificationSuspensionBehavior) =
        (void (*)(CFNotificationCenterRef, const void *, CFNotificationCallback, CFStringRef, const void *, CFNotificationSuspensionBehavior))dlsym(RTLD_DEFAULT, "CTTelephonyCenterAddObserver");
    if (!center || !add) return;
    add(center(), (__bridge const void *)self, RadioEvent, CFSTR("kCTMessageSentNotification"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    add(center(), (__bridge const void *)self, RadioEvent, CFSTR("kCTMessageSendErrorNotification"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

- (long long)firstOutgoingAfter:(long long)row {                // our text's row in the SIM phone's Messages, 0 = not there yet
    if (!self.db) return 0;
    sqlite3_stmt *st = NULL; long long found = 0;
    if (sqlite3_prepare_v2(self.db, "SELECT ROWID FROM message WHERE ROWID > ? AND is_from_me = 1 ORDER BY ROWID LIMIT 1", -1, &st, NULL) == SQLITE_OK) {
        sqlite3_bind_int64(st, 1, row);
        if (sqlite3_step(st) == SQLITE_ROW) found = sqlite3_column_int64(st, 0);
    }
    sqlite3_finalize(st);
    return found;
}
- (int)stateOfRow:(long long)row {                               // 1 sending, 2 sent, -1 failed
    if (!self.db) return 1;
    sqlite3_stmt *st = NULL; int state = 1;
    if (sqlite3_prepare_v2(self.db, "SELECT error, is_sent, is_delivered FROM message WHERE ROWID = ?", -1, &st, NULL) == SQLITE_OK) {
        sqlite3_bind_int64(st, 1, row);
        if (sqlite3_step(st) == SQLITE_ROW) {
            int err = sqlite3_column_int(st, 0);
            state = err ? -1 : (sqlite3_column_int(st, 1) || sqlite3_column_int(st, 2)) ? 2 : 1;
            if (err) NSLog(@"[ArcRing] outgoing SMS error %d", err);
        }
    }
    sqlite3_finalize(st);
    return state;
}

/// Texts leave strictly one after the other, so a result can never be given to the wrong text.
- (void)sendSMS:(NSString *)text to:(NSString *)number requestID:(NSString *)requestID done:(void (^)(NSString *status))done {
    [self.outbox addObject:@{@"id": requestID, @"text": [text copy], @"to": [number copy], @"done": [done copy]}];
    [self sendNextText];
}
- (void)finishText:(NSString *)status done:(void (^)(NSString *))done {
    done(status);
    self.sending = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ [self sendNextText]; });
}
- (void)sendNextText {
    if (self.sending || !self.outbox.count) return;
    self.sending = YES;
    NSDictionary *job = self.outbox.firstObject; [self.outbox removeObjectAtIndex:0];
    if (!self.db) [self openInbox];
    if (job[@"code"]) { [self sendCode:job]; return; }
    long long before = [self maxRow];
    if (self.messagesAppDead || !self.db || ![self sendViaIMCore:job[@"text"] to:job[@"to"] service:@"smsService"]) { [self sendByRadio:job]; return; }
    [self watchText:job after:before row:0 tries:0];
}
- (void)watchText:(NSDictionary *)job after:(long long)before row:(long long)row tries:(int)tries {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        void (^done)(NSString *) = job[@"done"];
        long long mine = row ?: [self firstOutgoingAfter:before];
        if (!mine) {
            if (tries < 8) { [self watchText:job after:before row:0 tries:tries + 1]; return; }
            // Messages took the text but did nothing with it. Go straight to the radio, now and for the next texts.
            NSLog(@"[ArcRing] Messages did not send, using the radio directly from now on");
            self.messagesAppDead = YES;
            [self sendByRadio:job]; return;
        }
        if (!row) [self remember:job[@"id"] row:mine];
        int state = [self stateOfRow:mine];
        if (state == 2) { [self finishText:@"Sent" done:done]; return; }
        if (state == -1) {
            // refused at once = it never left the phone, so the radio may try. Later = parts may be out already: never send twice.
            if (tries <= 3) [self sendByRadio:job]; else [self finishText:@"SMS failed on the SIM phone (check credit / signal)" done:done];
            return;
        }
        if (tries >= 90) { [self finishText:kNoConfirmation done:done]; return; }
        if (tries == 30) done(@"Sending… (waiting for the network)");
        [self watchText:job after:before row:mine tries:tries + 1];
    });
}
- (void)sendByRadio:(NSDictionary *)job {
    void (^done)(NSString *) = job[@"done"];
    __block BOOL finished = NO;
    __weak typeof(self) weakSelf = self;
    self.radioResult = ^(int answer) {
        if (finished) return; finished = YES;
        weakSelf.radioResult = nil;
        NSLog(@"[ArcRing] radio: text %@", answer > 0 ? @"sent" : answer == 0 ? @"refused" : @"handed over, no answer");
        [weakSelf finishText:answer > 0 ? @"Sent" : answer < 0 ? kNoConfirmation : @"SMS failed on the SIM phone (check credit / signal)" done:done];
    };
    void (^result)(int) = self.radioResult;
    if (![self sendViaCoreTelephony:job[@"text"] to:job[@"to"]]) {
        finished = YES; self.radioResult = nil;
        [self finishText:@"SMS sending is blocked on the SIM phone" done:done]; return;
    }
    // the radio accepted it; if it never reports back, say exactly that
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (!finished) result(-1); });
}

- (void)openInbox {
    sqlite3 *db = NULL;
    if (sqlite3_open_v2("/var/mobile/Library/SMS/sms.db", &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) {
        NSLog(@"[ArcRing] cannot open sms.db: %s", db ? sqlite3_errmsg(db) : "?");
        if (db) sqlite3_close(db);
        return;
    }
    sqlite3_busy_timeout(db, 500);
    self.db = db;
    long long newest = [self maxRow];
    if (self.lastRow < 0 || self.lastRow > newest) {             // first run, or the inbox was restored: start from now, no replay
        self.lastRow = newest;
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"sentRows"];    // row numbers mean other texts now
        [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)self.lastRow forKey:@"lastSMSRow"];
    }
}

- (long long)maxRow {
    if (!self.db) return 0;
    sqlite3_stmt *st = NULL; long long row = 0;
    if (sqlite3_prepare_v2(self.db, "SELECT IFNULL(MAX(ROWID),0) FROM message", -1, &st, NULL) == SQLITE_OK && sqlite3_step(st) == SQLITE_ROW)
        row = sqlite3_column_int64(st, 0);
    sqlite3_finalize(st);
    return row;
}

// New rows become "unconfirmed" (saved: only row numbers, never the text) and stay that way until the main iPhone says it
// has stored them. So a text that comes in while it is away, or while this app restarts, is not lost.
- (void)pollInbox {
    if (!self.db) { [self openInbox]; if (!self.db) return; }
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(self.db, "SELECT m.ROWID, IFNULL(m.service,''), IFNULL(h.id,'') FROM message m LEFT JOIN handle h ON m.handle_id = h.ROWID WHERE m.ROWID > ? AND m.is_from_me = 0 AND m.text IS NOT NULL ORDER BY m.ROWID LIMIT 50", -1, &st, NULL) != SQLITE_OK) return;
    sqlite3_bind_int64(st, 1, self.lastRow);
    NSMutableArray<NSNumber *> *fresh = [NSMutableArray new];
    long long newest = 0; NSString *codes = self.codesAddress;
    while (sqlite3_step(st) == SQLITE_ROW) {
        newest = sqlite3_column_int64(st, 0);
        const char *service = (const char *)sqlite3_column_text(st, 1), *from = (const char *)sqlite3_column_text(st, 2);
        // an iMessage from the address we pass codes on to is never a new text for the main iPhone
        if (codes && service && [@(service) isEqualToString:@"iMessage"] && from && [@(from) caseInsensitiveCompare:codes] == NSOrderedSame) continue;
        [fresh addObject:@(newest)];
    }
    sqlite3_finalize(st);
    if (!newest) return;
    self.lastRow = newest;
    [self.unconfirmed addObjectsFromArray:fresh];
    while (self.unconfirmed.count > 500) [self.unconfirmed removeObjectAtIndex:0];
    [self saveInbox];
    for (NSNumber *row in fresh) [self sendTextRow:row];
    for (NSNumber *row in fresh) [self passOnCode:row.longLongValue];
}

#pragma mark codes

- (NSString *)codesAddress { return StringOrNil([[NSUserDefaults standardUserDefaults] stringForKey:@"codesAddress"]); }

- (NSString *)setCodesAddress:(NSString *)address requestID:(NSString *)requestID {
    NSUserDefaults *store = [NSUserDefaults standardUserDefaults];
    if (requestID) [store setObject:requestID forKey:@"codesRequest"];
    address = [address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!address.length) { [store removeObjectForKey:@"codesAddress"]; return @"Codes stay in ArcRing. Nothing is passed on to Messages."; }
    // An email address on purpose: a phone number could be this SIM's own number, and could be reached by SMS (costs, loop).
    NSPredicate *email = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,180}[.][A-Za-z]{2,24}"];
    if (address.length > 254 || ![email evaluateWithObject:address]) return nil;
    [store setObject:address forKey:@"codesAddress"];
    self.codesRow = MAX([self maxRow], self.lastRow);            // only texts from now on
    if ([self callsUp]) return @"Saved. Checked again after the call.";   // connecting to Messages can take a moment: not during a call
    return [self codesProblem] ?: @"Ready. Codes will also arrive in Messages on your iPhone.";
}

// Why a code cannot be passed on right now, as a sentence for H; nil = everything is fine.
- (NSString *)codesProblem {
    [self connectMessages];
    id account = [self accountFor:[self service:@"iMessageService"]];
    // Only looked at, never switched on: activating iMessage can send a paid SMS. "P:" = signed in with a phone number.
    if (!account || !BoolOf(account, @"isActive") || ![StringOrNil(Call0(account, @"login")) hasPrefix:@"P:"])
        return @"iMessage is not active with this SIM. Codes come as ArcRing notifications only.";
    // Messages may send a failed iMessage as a paid SMS. Only iOS can rule that out, so it has to be switched off there.
    BOOL (*fallback)(void) = (BOOL (*)(void))dlsym(RTLD_DEFAULT, "IMSMSFallbackEnabled");
    if (!fallback || fallback()) return @"Turn off \"Send as SMS\" on the SIM phone first: Settings, Messages. Until then no codes are passed on.";
    return nil;
}
- (void)codesStatus:(NSString *)sentence {
    NSString *request = [[NSUserDefaults standardUserDefaults] stringForKey:@"codesRequest"] ?: NSUUID.UUID.UUIDString;
    [self send:@{@"type": @"codes_status", @"id": request, @"body": sentence}];
}

- (void)passOnCode:(long long)row {
    NSString *address = self.codesAddress;
    if (!address || !self.db || row <= self.codesRow) return;
    self.codesRow = row;
    if ([self callsUp]) return;                                  // calls come first; the main app shows the code anyway
    // every row is looked at once: pollInbox never returns one twice, not even after a restart
    sqlite3_stmt *st = NULL; NSString *text = nil;
    if (sqlite3_prepare_v2(self.db, "SELECT text, date FROM message WHERE ROWID = ? AND is_from_me = 0 AND service = 'SMS'", -1, &st, NULL) != SQLITE_OK) return;
    sqlite3_bind_int64(st, 1, row);
    if (sqlite3_step(st) == SQLITE_ROW) {
        const char *t = (const char *)sqlite3_column_text(st, 0); double d = sqlite3_column_double(st, 1); if (d > 1e12) d /= 1e9;
        // an old code (this app was not running) is of no use any more
        if (t && fabs([NSDate timeIntervalSinceReferenceDate] - d) < 600) text = [NSString stringWithUTF8String:t];
    }
    sqlite3_finalize(st);
    if (!text.length || text.length > 1200) return;
    NSMutableData *units = [NSMutableData dataWithLength:text.length * sizeof(unichar)];
    [text getCharacters:units.mutableBytes range:NSMakeRange(0, text.length)];
    if (!cd_has_code(units.bytes, (int)text.length)) return;
    NSLog(@"[ArcRing] a text with a code: passing it on as iMessage");
    [self.outbox addObject:@{@"code": @YES, @"text": text, @"to": address}];   // after H's own texts
    [self sendNextText];
}

- (void)sendCode:(NSDictionary *)job {
    void (^finish)(NSString *) = ^(NSString *sentence) {
        if (sentence) { NSLog(@"[ArcRing] code not passed on"); [self codesStatus:sentence]; }
        self.sending = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ [self sendNextText]; });
    };
    if ([self callsUp]) { finish(nil); return; }
    NSString *problem = self.db ? [self codesProblem] : @"The SIM phone cannot read its texts.";
    if (problem) { finish(problem); return; }
    long long before = [self maxRow];
    if (![self sendViaIMCore:job[@"text"] to:job[@"to"] service:@"iMessageService"]) { finish(@"A code could not be passed on: Messages on the SIM phone refused it."); return; }
    [self watchCode:before tries:0 finish:finish];
}
// Never a second try, and never another way: one text, at most one iMessage.
- (void)watchCode:(long long)before tries:(int)tries finish:(void (^)(NSString *))finish {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        long long mine = [self firstOutgoingAfter:before];
        if (mine) {
            sqlite3_stmt *st = NULL; BOOL sms = NO;
            if (sqlite3_prepare_v2(self.db, "SELECT service FROM message WHERE ROWID = ?", -1, &st, NULL) == SQLITE_OK) {
                sqlite3_bind_int64(st, 1, mine);
                if (sqlite3_step(st) == SQLITE_ROW) { const char *s = (const char *)sqlite3_column_text(st, 0); sms = s && ![@(s) isEqualToString:@"iMessage"]; }
            }
            sqlite3_finalize(st);
            if (sms) {                                           // must not happen; if it does, it happens once
                [self setCodesAddress:nil requestID:nil];
                finish(@"Passing on codes was switched off: the SIM phone used an SMS instead of iMessage."); return;
            }
            int state = [self stateOfRow:mine];
            if (state == 2) { NSLog(@"[ArcRing] code passed on"); finish(nil); return; }
            if (self.outbox.count) { finish(nil); return; }      // it is on its way; H's own texts do not wait for the result
            if (state == -1) { finish(@"A code did not reach your Messages. Check that this address can receive iMessages."); return; }
        }
        if (tries < 12) { [self watchCode:before tries:tries + 1 finish:finish]; return; }
        finish(mine ? nil : @"A code could not be passed on: Messages on the SIM phone did nothing with it.");
    });
}

- (void)saveInbox {
    NSUserDefaults *store = [NSUserDefaults standardUserDefaults];
    [store setObject:self.unconfirmed.array forKey:@"unconfirmedSMSRows"];
    [store setInteger:(NSInteger)self.lastRow forKey:@"lastSMSRow"];
    [store synchronize];                                         // on disk before anything is sent: a crash must not repeat it
}
// Which row belongs to a text the main iPhone sent (newest 600; only numbers and ids): in its history it is then not a second text.
- (NSDictionary *)sentRows { return [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"sentRows"] ?: @{}; }
- (void)remember:(NSString *)requestID row:(long long)row {
    NSMutableDictionary *rows = [self.sentRows mutableCopy];
    rows[@(row).stringValue] = requestID;
    while (rows.count > 600) {
        NSString *oldest = nil; for (NSString *r in rows) if (!oldest || r.longLongValue < oldest.longLongValue) oldest = r;
        [rows removeObjectForKey:oldest];
    }
    [[NSUserDefaults standardUserDefaults] setObject:rows forKey:@"sentRows"];
}
- (long long)rowForID:(NSString *)messageID {
    if (messageID.length != 36) return 0;
    if ([messageID.uppercaseString hasPrefix:@"5A5A5A5A-0000-4000-8000-"]) {
        unsigned long long row = 0; NSScanner *scan = [NSScanner scannerWithString:[messageID substringFromIndex:24]];
        return [scan scanHexLongLong:&row] && scan.atEnd ? (long long)row : 0;
    }
    NSDictionary<NSString *, NSString *> *rows = self.sentRows;
    for (NSString *r in rows) if ([rows[r] caseInsensitiveCompare:messageID] == NSOrderedSame) return r.longLongValue;
    return 0;
}
+ (NSString *)idForRow:(long long)row { return [NSString stringWithFormat:@"5A5A5A5A-0000-4000-8000-%012llX", row]; }

- (void)sendTextRow:(NSNumber *)number {
    if (!self.db) return;
    sqlite3_stmt *st = NULL; BOOL found = NO; NSDictionary *packet = nil;
    if (sqlite3_prepare_v2(self.db, "SELECT m.text, IFNULL(h.id,''), m.date FROM message m LEFT JOIN handle h ON m.handle_id = h.ROWID WHERE m.ROWID = ?", -1, &st, NULL) != SQLITE_OK) return;
    sqlite3_bind_int64(st, 1, number.longLongValue);
    int rc = sqlite3_step(st);
    if (rc == SQLITE_ROW) {
        found = YES;
        const unsigned char *t = sqlite3_column_text(st, 0), *h = sqlite3_column_text(st, 1);
        double d = sqlite3_column_double(st, 2);
        if (d > 1e12) d /= 1e9;                                   // newer iOS stores nanoseconds
        NSString *body = t ? [NSString stringWithUTF8String:(const char *)t] : nil;
        NSString *from = h ? [NSString stringWithUTF8String:(const char *)h] : nil;
        if (body.length > 12000) body = [[body substringToIndex:[body rangeOfComposedCharacterSequenceAtIndex:12000].location] stringByAppendingString:@"…"];
        static NSISO8601DateFormatter *iso; if (!iso) iso = [NSISO8601DateFormatter new];
        // stable id per message so the main iPhone can de-duplicate
        if (body.length) packet = @{@"type": @"sms", @"id": [SIMBridge idForRow:number.longLongValue], @"sender": from.length ? from : @"Unknown", @"body": body,
                                    @"timestamp": [iso stringFromDate:d > 0 ? [NSDate dateWithTimeIntervalSinceReferenceDate:d] : [NSDate date]]};
    }
    sqlite3_finalize(st);
    if (packet) [self send:packet];
    else if (found || rc == SQLITE_DONE) { [self.unconfirmed removeObject:number]; [self saveInbox]; }   // empty, or deleted on the SIM phone
}

- (void)resendTexts {
    NSArray *rows = self.unconfirmed.array;                      // oldest first, in portions: the rest follows with the next round
    if (rows.count > 50) rows = [rows subarrayWithRange:NSMakeRange(0, 50)];
    for (NSNumber *row in rows) [self sendTextRow:row];
}
- (BOOL)confirmText:(NSString *)messageID {
    for (NSNumber *row in self.unconfirmed.array) {
        if ([[SIMBridge idForRow:row.longLongValue] caseInsensitiveCompare:messageID] != NSOrderedSame) continue;
        [self.unconfirmed removeObject:row]; [self saveInbox];
        return YES;
    }
    return NO;
}

- (void)send:(NSDictionary *)packet {
    if (self.emit) self.emit(packet);
}
@end
