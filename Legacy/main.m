#import <UIKit/UIKit.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <CallKit/CallKit.h>
#import <Contacts/Contacts.h>
#import <MessageUI/MessageUI.h>
#import "WiFiRelay.h"
#import "CallBannerRadio.h"
#import "SIMBridge.h"
#import "AudioRelay.h"
#import "TCPLink.h"
#import "WakeBeacon.h"
#import "SIMData.h"
#import <AVFoundation/AVFoundation.h>
#include <spawn.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <unistd.h>
extern char **environ;
#include <dlfcn.h>

// --- Stay awake without the silent-audio trick (that audio is paused during calls, and iOS then suspended us
// within 5 s, dropping the Wi-Fi link to the main iPhone right when a call rang). A BackBoard process assertion
// asks iOS directly not to suspend this app. Renewed every 30 s in case iOS invalidates it.
@interface BKSProcessAssertion : NSObject
- (instancetype)initWithPID:(int)pid flags:(unsigned)flags reason:(unsigned)reason name:(NSString *)name withHandler:(void (^)(BOOL acquired))handler;
@property(readonly, nonatomic) BOOL valid;
- (void)invalidate;
@end
static id gAwake;
static void ArcTryAwake(int attempt) {
    // BackBoard's reason codes: 10004 finish task unbounded, 10005 continuous, 1 audio, 12 VoIP.
    // (0.6.18 asked with 1003 and 1002, which do not exist: every one of 896 requests in the logs was refused.)
    static const unsigned reasons[] = { 10004, 10005, 1, 12 };
    static int first = 0;                                  // the one that worked last time
    static NSTimeInterval asked = 0; static BOOL waiting = NO;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (attempt == 0) {
        if ((gAwake && [gAwake valid]) || (waiting && now - asked < 20)) return;
    } else if (attempt >= 4) { waiting = NO; NSLog(@"[ArcRing] stay-awake: iOS refused every reason"); return; }
    Class cls = NSClassFromString(@"BKSProcessAssertion");
    if (!cls) { NSLog(@"[ArcRing] stay-awake: BKSProcessAssertion missing"); return; }
    waiting = YES; asked = now;
    int index = (first + attempt) % 4; unsigned reason = reasons[index];
    [gAwake invalidate];
    // flags: prevent suspend | prevent CPU throttle | foreground priority
    gAwake = [[cls alloc] initWithPID:getpid() flags:1 | 2 | 8 reason:reason name:@"arcring.bridge.awake" withHandler:^(BOOL ok) {
        NSLog(@"[ArcRing] stay-awake reason %u acquired=%d", reason, ok);
        dispatch_async(dispatch_get_main_queue(), ^{ if (ok) { waiting = NO; first = index; } else ArcTryAwake(attempt + 1); });
    }];
}
static void ArcStayAwake(void) {                           // main thread
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW); });
    ArcTryAwake(0);
}

// --- What the main iPhone asked for (texts to send, numbers to dial), by id, with the last answer. Saved, so a repeated
// request is never carried out twice, not even after a restart. Only ids and answers: no numbers, no message text.
@interface JobLog : NSObject
@property(nonatomic, strong) NSMutableArray<NSMutableDictionary *> *jobs;
@end
@implementation JobLog
- (instancetype)init {
    if ((self = [super init])) {
        _jobs = [NSMutableArray new];
        for (NSDictionary *job in [[NSUserDefaults standardUserDefaults] arrayForKey:@"jobs"]) {
            if (![job isKindOfClass:NSDictionary.class] || ![job[@"id"] isKindOfClass:NSString.class]) continue;
            NSMutableDictionary *j = [job mutableCopy]; NSString *status = j[@"status"];
            // it was being sent when this app stopped: nobody knows how that ended, so say so instead of trying again
            if ([j[@"sms"] boolValue] && [status hasPrefix:@"Sending"] && ![status containsString:@"no confirmation"]) j[@"status"] = @"Sending… no confirmation (the SIM phone's app restarted)";
            [_jobs addObject:j];
        }
    }
    return self;
}
- (NSMutableDictionary *)job:(NSString *)ident {
    for (NSMutableDictionary *j in self.jobs.reverseObjectEnumerator) if ([j[@"id"] caseInsensitiveCompare:ident] == NSOrderedSame) return j;
    return nil;
}
- (void)save {
    while (self.jobs.count > 300) [self.jobs removeObjectAtIndex:0];
    [[NSUserDefaults standardUserDefaults] setObject:self.jobs forKey:@"jobs"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
- (void)add:(NSString *)ident sms:(BOOL)sms { [self.jobs addObject:[@{@"id": ident, @"sms": @(sms), @"status": sms ? @"Sending from SIM phone…" : @"Calling…"} mutableCopy]]; [self save]; }
- (void)set:(NSString *)status for:(NSString *)ident { NSMutableDictionary *j = [self job:ident]; if (!j) return; j[@"status"] = status; [j removeObjectForKey:@"seen"]; [self save]; }
- (void)seen:(NSString *)ident { NSMutableDictionary *j = [self job:ident]; if (!j || j[@"seen"]) return; j[@"seen"] = @YES; [self save]; }
- (NSArray<NSDictionary *> *)unseenTexts {               // newest 20 text results the main iPhone has not confirmed
    NSMutableArray *found = [NSMutableArray new];
    for (NSDictionary *j in self.jobs.reverseObjectEnumerator) if ([j[@"sms"] boolValue] && !j[@"seen"] && found.count < 20) [found insertObject:[j copy] atIndex:0];
    return found;
}
@end

static CBUUID *BridgeUUID(unsigned suffix) {
    return [CBUUID UUIDWithString:[NSString stringWithFormat:@"8F6D%04X-3A4B-4C5D-9E10-112233445566", suffix]];
}

@interface LegacyController : UIViewController <CBPeripheralManagerDelegate, CXCallObserverDelegate, MFMessageComposeViewControllerDelegate>
@property(nonatomic, strong) CBPeripheralManager *bluetooth;
@property(nonatomic, strong) CBMutableCharacteristic *events;
@property(nonatomic, strong) CBMutableCharacteristic *commands;
@property(nonatomic, strong) CBMutableCharacteristic *protectedEvents;
@property(nonatomic, strong) CBCentral *peer;
@property(nonatomic, strong) CXCallObserver *calls;
@property(nonatomic, strong) NSMutableArray<NSData *> *queue;
@property(nonatomic, strong) NSMutableData *incoming;
@property(nonatomic, copy) NSString *ringingID;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic, copy) NSString *pendingSMS;
@property(nonatomic, strong) JobLog *jobs;
@property(nonatomic, strong) UITextField *text;
@property(nonatomic, strong) UITextField *senderNumber;
@property(nonatomic, strong) UIButton *approve;
@property(nonatomic, strong) UIButton *send;
@property(nonatomic, strong) UIButton *share;
@property(nonatomic, strong) UILabel *wifiCode;
@property(nonatomic, strong) WiFiRelay *wifi;
@property(nonatomic) BOOL usingWiFi;
@property(nonatomic, strong) CallBannerRadio *bannerRadio;
@property(nonatomic, strong) SIMBridge *sim;
@property(nonatomic, strong) AudioRelay *audio;
@property(nonatomic, strong) AVAudioPlayer *keepAlive;
@property(nonatomic, strong) NSData *silence;
@property(nonatomic, strong) TCPLink *tcp;
@property(nonatomic, strong) WakeBeacon *beacon;
@property(nonatomic, strong) SIMData *data;
@property(nonatomic, strong) UISwitch *micSwitch;
@property(nonatomic) unsigned waitingClient;                    // a Wi-Fi connection that waits for GO, 0 = none
@property(nonatomic, copy) NSString *waitingKey;
@property(nonatomic) BOOL bleApproved;                          // the Bluetooth peer is the main iPhone
@property(nonatomic) BOOL callsUp;
@property(nonatomic) UIBackgroundTaskIdentifier callTask;
@property(nonatomic, copy) NSString *lastEndpoint;
@property(nonatomic) int tapRestarts, tapMissing;
@property(nonatomic, strong) UIButton *go;
@property(nonatomic, strong) NSDate *goUntil;
@end

@implementation LegacyController
- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    button.contentEdgeInsets = UIEdgeInsetsMake(12, 12, 12, 12);
    button.backgroundColor = [UIColor colorWithWhite:1 alpha:0.09];
    button.layer.cornerRadius = 14;
    button.tintColor = [UIColor colorWithRed:0.60 green:0.89 blue:1 alpha:1];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.03 alpha:1];
    UILabel *title = [UILabel new];
    title.text = @"ArcRing Bridge";
    title.font = [UIFont boldSystemFontOfSize:25];
    title.textColor = UIColor.whiteColor;

    self.status = [UILabel new];
    self.status.text = @"Starting Bluetooth";
    self.status.numberOfLines = 0;
    self.status.textColor = UIColor.whiteColor;

    self.approve = [self button:@"Approve nearby iPhone" action:@selector(approvePeer)];
    self.approve.enabled = NO;
    self.senderNumber = [UITextField new];
    self.senderNumber.borderStyle = UITextBorderStyleRoundedRect;
    self.senderNumber.placeholder = @"Sender number (optional)";
    self.senderNumber.keyboardType = UIKeyboardTypePhonePad;
    self.text = [UITextField new];
    self.text.borderStyle = UITextBorderStyleRoundedRect;
    self.text.placeholder = @"Type or paste a test message";
    self.send = [self button:@"Share received text" action:@selector(sendText)];
    self.send.enabled = NO;
    self.wifiCode = [UILabel new];
    self.wifiCode.textColor = UIColor.whiteColor;
    self.wifiCode.font = [UIFont monospacedDigitSystemFontOfSize:18 weight:UIFontWeightMedium];
    self.wifiCode.adjustsFontSizeToFitWidth = YES;
    self.wifiCode.hidden = YES;
    self.share = [self button:@"Share iPhone 5 contacts" action:@selector(shareContacts)];
    self.share.enabled = NO;
    UIButton *wifiButton = [self button:@"Wi-Fi / Hotspot" action:@selector(startWiFi)];
    wifiButton.hidden = YES;
    // One big GO button: approves the waiting iPhone (or any iPhone that connects in the next 2 minutes) and restarts the links.
    self.go = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.go setTitle:@"GO" forState:UIControlStateNormal];
    self.go.titleLabel.font = [UIFont systemFontOfSize:64 weight:UIFontWeightHeavy];
    [self.go setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    self.go.backgroundColor = [UIColor colorWithWhite:0.96 alpha:1];
    self.go.layer.shadowColor = UIColor.whiteColor.CGColor; self.go.layer.shadowOpacity = 0.25; self.go.layer.shadowRadius = 18; self.go.layer.shadowOffset = CGSizeZero;
    self.go.layer.cornerRadius = 110;
    self.go.translatesAutoresizingMaskIntoConstraints = NO;
    [self.go.widthAnchor constraintEqualToConstant:220].active = YES;
    [self.go.heightAnchor constraintEqualToConstant:220].active = YES;
    [self.go addTarget:self action:@selector(goPressed) forControlEvents:UIControlEventTouchUpInside];
    title.textAlignment = NSTextAlignmentCenter;
    UILabel *micLabel = [UILabel new];
    micLabel.text = @"Use this phone's microphone"; micLabel.textColor = UIColor.whiteColor; micLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    micLabel.adjustsFontSizeToFitWidth = YES;
    self.micSwitch = [UISwitch new];
    self.micSwitch.accessibilityLabel = @"Use this phone's microphone and earpiece in calls";
    [self.micSwitch addTarget:self action:@selector(micChanged) forControlEvents:UIControlEventValueChanged];
    UIStackView *micRow = [[UIStackView alloc] initWithArrangedSubviews:@[micLabel, self.micSwitch]];
    micRow.spacing = 16; micRow.alignment = UIStackViewAlignmentCenter;
    self.status.textAlignment = NSTextAlignmentCenter;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, self.go, self.status, micRow]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 36;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.topLayoutGuide.bottomAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.topAnchor constant:70],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:-16],
        [stack.centerXAnchor constraintEqualToAnchor:scroll.centerXAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scroll.widthAnchor constant:-32]
    ]];
    self.queue = [NSMutableArray new];
    self.jobs = [JobLog new];
    self.callTask = UIBackgroundTaskInvalid;
    self.incoming = [NSMutableData new];
    self.calls = [CXCallObserver new];
    [self.calls setDelegate:self queue:dispatch_get_main_queue()];
    self.bluetooth = [[CBPeripheralManager alloc] initWithDelegate:self queue:dispatch_get_main_queue()];
    self.sim = [SIMBridge new];
    self.beacon = [WakeBeacon new];
    __weak typeof(self) weakSelf = self;
    self.audio = [AudioRelay new];
    [self.audio start];
    self.micSwitch.on = self.audio.ownMic;
    self.sim.emit = ^(NSDictionary *packet) {
        NSString *type = packet[@"type"];
        [weakSelf enqueue:packet];
        // the call event first, then where its sound is: addresses may have changed since the last call
        if ([@[@"incoming_call", @"call_dialing", @"call_active"] containsObject:type]) [weakSelf sendAudioEndpoint];
    };
    self.sim.callsChange = ^(BOOL any, BOOL voice) { [weakSelf callsAny:any voice:voice]; };
    self.data = [[SIMData alloc] initWithBridge:self.sim];
    self.data.emit = ^(NSDictionary *packet) { [weakSelf enqueue:packet]; };
    self.data.linked = ^BOOL { return weakSelf.linked; };
    self.data.overWiFi = ^BOOL { return weakSelf.tcp.connected; };
    UITapGestureRecognizer *touch = [[UITapGestureRecognizer alloc] initWithTarget:self.data action:@selector(touched)];
    touch.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:touch];
    self.sim.muteChange = ^(BOOL muted) { [weakSelf.audio setMuted:muted]; };
    [self.sim start];
    self.tcp = [TCPLink new];
    self.tcp.onPacket = ^(NSDictionary *packet, unsigned client, BOOL approved) { [weakSelf receiveTCP:packet client:client approved:approved]; };
    self.tcp.onClosed = ^(unsigned client, BOOL wasApproved) {
        if (client == weakSelf.waitingClient) { weakSelf.waitingClient = 0; weakSelf.waitingKey = nil; }
        [weakSelf showLink];
    };
    [self.tcp start];
    [NSTimer scheduledTimerWithTimeInterval:5 target:self selector:@selector(everyFiveSeconds) userInfo:nil repeats:YES];
    [NSTimer scheduledTimerWithTimeInterval:30 target:self selector:@selector(everyHalfMinute) userInfo:nil repeats:YES];
    [self startKeepAlive];
    [self showLink];
}

/// The main iPhone is connected and approved, over whichever link.
- (BOOL)linked { return self.tcp.connected || self.bleApproved || self.wifi.approved; }

- (void)showLink {
    BOOL on = self.linked, waiting = self.waitingClient != 0 || (self.peer && !self.bleApproved);
    self.send.enabled = on; self.share.enabled = on; self.approve.enabled = waiting;
    self.go.backgroundColor = on ? [UIColor colorWithRed:0.20 green:0.80 blue:0.42 alpha:1] : [UIColor colorWithWhite:0.96 alpha:1];
    [self.go setTitleColor:on ? UIColor.whiteColor : UIColor.blackColor forState:UIControlStateNormal];
    self.status.text = on ? (self.waitingClient ? @"Connected · another iPhone wants to connect, tap GO to choose" : @"Connected · bridge running")
        : waiting ? @"Your iPhone wants to connect · tap GO" : @"Waiting for your iPhone (Wi-Fi or hotspot)";
    self.status.text = [self.status.text stringByAppendingString:AudioRelay.switchedOff ? @"\nOff file found: calls run on this phone itself"
        : self.audio.ownMic ? @"\nCalls use THIS phone's microphone, not your iPhone's" : @"\nIn calls this phone is silent and does not listen"];
}

- (void)micChanged { self.audio.ownMic = self.micSwitch.on; [self showLink]; }

- (void)everyFiveSeconds {
    [self.audio beat];
    [self.data everyFiveSeconds];
    static int was = -1; int off = AudioRelay.switchedOff; if (off != was) { was = off; [self showLink]; }
    // joined another Wi-Fi, hotspot switched on or off: tell the main iPhone now, not in half a minute
    NSString *endpoint = [self.audio endpoint];
    if (endpoint && ![endpoint isEqual:self.lastEndpoint]) [self sendAudioEndpoint];
    [self ensureAudioTap:NO];
}
- (void)everyHalfMinute {
    if (!self.linked) return;
    [self sendAudioEndpoint];
    [self.sim resendTexts];                                      // only those not confirmed yet
}

// any: at least one call, ringing included. voice: one with sound (dialing, active or held).
- (void)callsAny:(BOOL)any voice:(BOOL)voice {
    [self.audio setCallActive:voice];
    self.data.callsUp = any;
    [self.beacon setRinging:any && !voice];
    if (any == self.callsUp) return;
    self.callsUp = any;
    UIApplication *app = UIApplication.sharedApplication;
    if (any) {
        [self.keepAlive pause];                                  // stay out of the phone call's audio
        ArcStayAwake();
        // Second safety net: without the silent audio iOS wants to suspend us (it did, 5 s into every logged call).
        // This alone gives about 3 minutes; the process assertion and the audio tap hold us for the rest.
        if (self.callTask == UIBackgroundTaskInvalid) self.callTask = [app beginBackgroundTaskWithName:@"call" expirationHandler:^{ [self endCallTask]; }];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.callsUp) return;
        [self playKeepAlive];
        [self endCallTask];                                      // after the silent audio runs again
    });
}
- (void)endCallTask {
    UIBackgroundTaskIdentifier task = self.callTask; self.callTask = UIBackgroundTaskInvalid;
    if (task != UIBackgroundTaskInvalid) [UIApplication.sharedApplication endBackgroundTask:task];
}

// Tell the main iPhone where to send/receive call audio (addresses change when the hotspot turns on/off).
- (void)sendAudioEndpoint {
    NSString *endpoint = [self.audio endpoint];
    if (!endpoint || !self.linked) return;
    self.lastEndpoint = endpoint;
    [self enqueue:@{@"type": @"audio_endpoint", @"id": NSUUID.UUID.UUIDString, @"body": endpoint}];
}

// Silent looping audio keeps this bridge running in the background forever (jailbroken SIM phone, always on charge).
- (void)startKeepAlive {
    const int rate = 8000, seconds = 2, samples = rate * seconds;
    NSMutableData *wav = [NSMutableData new];
    uint32_t u32; uint16_t u16;
    [wav appendBytes:"RIFF" length:4]; u32 = 36 + samples * 2; [wav appendBytes:&u32 length:4];
    [wav appendBytes:"WAVEfmt " length:8]; u32 = 16; [wav appendBytes:&u32 length:4];
    u16 = 1; [wav appendBytes:&u16 length:2]; u16 = 1; [wav appendBytes:&u16 length:2];
    u32 = rate; [wav appendBytes:&u32 length:4]; u32 = rate * 2; [wav appendBytes:&u32 length:4];
    u16 = 2; [wav appendBytes:&u16 length:2]; u16 = 16; [wav appendBytes:&u16 length:2];
    [wav appendBytes:"data" length:4]; u32 = samples * 2; [wav appendBytes:&u32 length:4];
    [wav increaseLengthBy:samples * 2];
    self.silence = wav;
    [self playKeepAlive];
    ArcStayAwake();
    [NSTimer scheduledTimerWithTimeInterval:30 repeats:YES block:^(NSTimer *t) { ArcStayAwake(); }];
    [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        if ([n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] == AVAudioSessionInterruptionTypeEnded) {
            [self playKeepAlive];
        }
    }];
    // mediaserverd restarted: every player is dead, and nothing would keep this app awake any more
    [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        NSLog(@"[ArcRing] audio server restarted, silent audio renewed");
        self.keepAlive = nil;
        [self playKeepAlive];
    }];
}
- (void)playKeepAlive {
    if (self.callsUp || self.calls.calls.count) return;          // never during a call
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:NULL];
    [session setActive:YES error:NULL];
    if (!self.keepAlive) {
        self.keepAlive = [[AVAudioPlayer alloc] initWithData:self.silence error:NULL];
        self.keepAlive.numberOfLoops = -1; self.keepAlive.volume = 0;
    }
    if (![self.keepAlive play]) { NSLog(@"[ArcRing] silent audio did not start"); self.keepAlive = nil; }
}

- (void)startWiFi {
    if (self.usingWiFi) {
        [self.bannerRadio stop];
        self.bannerRadio = nil;
        [self.wifi stop];
        self.usingWiFi = NO;
        self.wifiCode.hidden = YES;
        [self peripheralManagerDidUpdateState:self.bluetooth];
        return;
    }
    self.usingWiFi = YES;
    [self clearPeer];
    if (self.bluetooth.state == CBManagerStatePoweredOn) {
        [self.bluetooth stopAdvertising];
        [self.bluetooth removeAllServices];
    }
    self.wifi = [WiFiRelay new];
    __weak typeof(self) weakSelf = self;
    self.wifi.received = ^(NSDictionary *packet) { [weakSelf receiveCommand:packet]; };
    self.wifi.changed = ^(NSString *status) { weakSelf.status.text = status; };
    self.wifi.verified = ^{
        weakSelf.approve.enabled = YES;
        weakSelf.status.text = @"Wi-Fi connection awaiting approval";
    };
    self.wifi.disconnected = ^{
        [weakSelf clearPeer];
        weakSelf.status.text = @"Wi-Fi disconnected";
    };
    NSString *code = [self.wifi start];
    self.wifiCode.text = code;
    self.wifiCode.hidden = code == nil;
    self.status.text = code ? @"Wi-Fi pairing code" : @"Failed to create pairing code";
}

- (void)shareContacts {
    if (!self.wifi.approved) return;
    WiFiRelay *recipient = self.wifi;
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Share contacts?"
        message:@"Send contact names and numbers to the paired iPhone." preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"Share" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        CNContactStore *store = [CNContactStore new];
        [store requestAccessForEntityType:CNEntityTypeContacts completionHandler:^(BOOL granted, NSError *error) {
            if (!granted) { dispatch_async(dispatch_get_main_queue(), ^{ self.status.text = @"Contacts access denied"; }); return; }
            NSArray *keys = @[[CNContactFormatter descriptorForRequiredKeysForStyle:CNContactFormatterStyleFullName], CNContactPhoneNumbersKey];
            CNContactFetchRequest *request = [[CNContactFetchRequest alloc] initWithKeysToFetch:keys];
            NSMutableArray *entries = [NSMutableArray new];
            NSError *fetchError = nil;
            [store enumerateContactsWithFetchRequest:request error:&fetchError usingBlock:^(CNContact *contact, BOOL *stop) {
                NSString *name = [CNContactFormatter stringFromContact:contact style:CNContactFormatterStyleFullName];
                for (CNLabeledValue<CNPhoneNumber *> *phone in contact.phoneNumbers) {
                    NSString *number = phone.value.stringValue;
                    if (number.length) [entries addObject:@{@"name": name ?: number, @"number": number}];
                }
            }];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (fetchError) { self.status.text = fetchError.localizedDescription; return; }
                if (self.wifi != recipient || !recipient.approved) return;
                for (NSUInteger offset = 0; offset < entries.count; offset += 32) {
                    NSArray *batch = [entries subarrayWithRange:NSMakeRange(offset, MIN(32, entries.count - offset))];
                    [recipient send:@{@"type": @"contact_batch", @"entries": batch}];
                }
                self.status.text = @"Contacts shared";
            });
        }];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)peripheralManagerDidUpdateState:(CBPeripheralManager *)manager {
    if (self.usingWiFi) return;
    [self clearPeer];
    if (manager.state != CBManagerStatePoweredOn) {
        if (!self.linked) self.status.text = @"Bluetooth unavailable · waiting over Wi-Fi";
        return;
    }
    [manager removeAllServices];
    self.events = [[CBMutableCharacteristic alloc] initWithType:BridgeUUID(2)
        properties:CBCharacteristicPropertyNotify
        value:nil permissions:CBAttributePermissionsReadable];
    self.commands = [[CBMutableCharacteristic alloc] initWithType:BridgeUUID(3)
        properties:CBCharacteristicPropertyWrite value:nil
        permissions:CBAttributePermissionsWriteEncryptionRequired];
    self.protectedEvents = [[CBMutableCharacteristic alloc] initWithType:BridgeUUID(4)
        properties:CBCharacteristicPropertyRead value:nil permissions:CBAttributePermissionsReadEncryptionRequired];
    CBMutableService *service = [[CBMutableService alloc] initWithType:BridgeUUID(1) primary:YES];
    service.characteristics = @[self.events, self.commands, self.protectedEvents];
    [manager addService:service];
}

- (void)peripheralManager:(CBPeripheralManager *)manager didAddService:(CBService *)service error:(NSError *)error {
    if (self.usingWiFi) return;
    if (error) { self.status.text = error.localizedDescription; return; }
    [manager startAdvertising:@{CBAdvertisementDataServiceUUIDsKey: @[service.UUID]}];
    [self showLink];
}

- (void)peripheralManagerDidStartAdvertising:(CBPeripheralManager *)manager error:(NSError *)error {
    if (error) self.status.text = error.localizedDescription;
}

- (void)peripheralManager:(CBPeripheralManager *)manager central:(CBCentral *)central didSubscribeToCharacteristic:(CBCharacteristic *)characteristic {
    if (self.usingWiFi || self.peer) return;
    self.peer = central;
    if ([[[NSUserDefaults standardUserDefaults] stringForKey:@"approvedCentral"] isEqual:central.identifier.UUIDString]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if ([self.peer.identifier isEqual:central.identifier] && !self.bleApproved) [self approveBluetooth];
        });
    } else {
        [self sendBluetooth:@{@"type": @"approval_required"}];
        [self showLink];
    }
}

- (void)peripheralManager:(CBPeripheralManager *)manager central:(CBCentral *)central didUnsubscribeFromCharacteristic:(CBCharacteristic *)characteristic {
    if (![central.identifier isEqual:self.peer.identifier]) return;
    [self clearPeer];
}

// Bluetooth is gone. Says nothing about the Wi-Fi link.
- (void)clearPeer {
    self.peer = nil;
    self.bleApproved = NO;
    if (!self.bannerRadio) self.ringingID = nil;
    [self.queue removeAllObjects];
    self.incoming.length = 0;
    [self showLink];
}

- (BOOL)audioTapLoaded {
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return YES;
    struct sockaddr_in a = {0}; a.sin_family = AF_INET; a.sin_port = htons(47495); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    BOOL free = bind(s, (struct sockaddr *)&a, sizeof(a)) == 0;      // the tap holds this port when it is loaded
    close(s);
    return !free;
}

// Loads the tap by restarting mediaserverd (needed once after a re-jailbreak). At most twice, 3 minutes apart, then only
// when GO is pressed: a tap that will not load must never keep the phone's audio restarting.
- (void)ensureAudioTap:(BOOL)asked {
    static NSTimeInterval last = -1000; NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (AudioRelay.switchedOff || self.callsUp || self.calls.calls.count) { self.tapMissing = 0; return; }   // never restart audio in a call
    if ([self audioTapLoaded]) { self.tapMissing = 0; return; }
    if (!asked && (++self.tapMissing < 3 || self.tapRestarts >= 2 || now - last < 180)) return;   // missing 3 times in a row, not just restarting
    if (asked && now - last < 20) return;
    last = now; self.tapRestarts++; self.tapMissing = 0;
    pid_t pid = 0; char *argv[] = { "arcring-audiorestart", NULL };
    int rc = posix_spawn(&pid, "/usr/libexec/arcring-audiorestart", NULL, NULL, argv, environ);
    NSLog(@"[ArcRing] call-audio tap was not loaded, restarting mediaserverd (try %d, spawn %d)", self.tapRestarts, rc);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        int result; if (rc == 0) waitpid(pid, &result, WNOHANG);  // no zombie left behind
        NSLog(@"[ArcRing] call-audio tap loaded: %d", [self audioTapLoaded]);
        [self playKeepAlive];
    });
}

- (void)goPressed {
    [self.data touched];
    [self ensureAudioTap:YES];
    [UIView animateWithDuration:0.1 animations:^{ self.go.transform = CGAffineTransformMakeScale(0.92, 0.92); }
                     completion:^(BOOL f) { [UIView animateWithDuration:0.15 animations:^{ self.go.transform = CGAffineTransformIdentity; }]; }];
    if (self.linked) {
        if (self.waitingClient) [self askToReplace]; else { [self showLink]; [self sendAudioEndpoint]; }
        return;
    }
    if (self.waitingClient || self.peer) { [self approvePeer]; return; }
    self.goUntil = [NSDate dateWithTimeIntervalSinceNow:120];
    self.status.text = @"Ready · open ArcRing on your iPhone";
}

// Somebody else knocks while the main iPhone is connected: a tap on GO alone must not hand the phone over.
- (void)askToReplace {
    unsigned client = self.waitingClient; NSString *key = self.waitingKey;
    UIAlertController *ask = [UIAlertController alertControllerWithTitle:@"Another iPhone wants to connect"
        message:@"Use it instead of the one that is connected now? It will get your calls and texts." preferredStyle:UIAlertControllerStyleAlert];
    [ask addAction:[UIAlertAction actionWithTitle:@"No" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { [self.tcp drop:client]; }]];
    [ask addAction:[UIAlertAction actionWithTitle:@"Use the new one" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) { [self approveClient:client key:key]; }]];
    [self presentViewController:ask animated:YES completion:nil];
}

- (void)receiveTCP:(NSDictionary *)packet client:(unsigned)client approved:(BOOL)approved {
    if (![packet[@"type"] isEqual:@"wifi_hello"]) { if (approved) [self receiveCommand:packet]; return; }
    NSString *key = packet[@"body"];
    if (![key isKindOfClass:NSString.class] || key.length < 16 || key.length > 256) { [self.tcp drop:client]; return; }
    BOOL known = [[[NSUserDefaults standardUserDefaults] stringForKey:@"approvedWiFiKey"] isEqual:key];
    if (known || (!approved && [self.goUntil timeIntervalSinceNow] > 0)) {
        self.goUntil = nil;                                      // GO lets one iPhone in, not everybody for two minutes
        [self approveClient:client key:key]; return;
    }
    if (approved) { [self.tcp drop:client]; return; }            // the main iPhone does not change its key half-way
    self.waitingClient = client; self.waitingKey = key;
    [self.tcp send:@{@"type": @"approval_required"} toClient:client];
    [self showLink];
}

- (void)approveClient:(unsigned)client key:(NSString *)key {
    if (!key || ![self.tcp approve:client]) return;              // gone in the meantime
    NSUserDefaults *store = [NSUserDefaults standardUserDefaults];
    if (![[store stringForKey:@"approvedWiFiKey"] isEqual:key]) {
        [store setObject:key forKey:@"approvedWiFiKey"]; [self.audio renewToken];
        [self.sim setCodesAddress:nil requestID:nil];            // another iPhone, maybe another owner: it has to ask for codes itself
    }
    if (self.waitingClient == client) { self.waitingClient = 0; self.waitingKey = nil; }
    [self showLink];
    [self.tcp send:self.hello];
    [self bringUpToDate];
}

- (NSDictionary *)hello { return @{@"type": @"hello", @"sender": @"iPhone 5", @"body": @"sim_bridge_v3"}; }

// Right after every hello: all calls that are up, where the audio is, and what got lost while the link was down.
- (void)bringUpToDate {
    [self.sim resendCurrentCalls];
    [self sendAudioEndpoint];
    [self.sim resendTexts];
    NSString *beacon = [self.beacon uuid];
    if (beacon) [self enqueue:@{@"type": @"wake_beacon", @"id": NSUUID.UUID.UUIDString, @"body": beacon}];
    for (NSDictionary *job in [self.jobs unseenTexts]) [self enqueue:@{@"type": @"sms_status", @"id": job[@"id"], @"body": job[@"status"]}];
    [self.data greet];                                           // last: calls and texts first
}

- (void)approveBluetooth {
    if (!self.peer) return;
    self.bleApproved = YES;
    [[NSUserDefaults standardUserDefaults] setObject:self.peer.identifier.UUIDString forKey:@"approvedCentral"];
    [self showLink];
    [self sendBluetooth:self.hello];
    [self bringUpToDate];
}

- (void)approvePeer {
    if (self.waitingClient) { [self approveClient:self.waitingClient key:self.waitingKey]; return; }
    if (self.usingWiFi) {
        [self.wifi approve];
        if (!self.wifi.approved) return;
        if (!self.bannerRadio) self.bannerRadio = [CallBannerRadio new];
        if (self.bannerRadio) [self.wifi send:self.bannerRadio.configuration];
        [self showLink];
        [self bringUpToDate];
        return;
    }
    [self approveBluetooth];
}

- (void)sendText {
    NSString *body = self.text.text;
    if (!self.linked || body.length == 0 || body.length > 4000) return;
    NSString *sender = [self.senderNumber.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!sender.length) sender = @"iPhone 5";
    [self enqueue:@{@"type": @"sms", @"id": NSUUID.UUID.UUIDString, @"sender": sender, @"body": body}];
    self.text.text = @"";
    [self.view endEditing:YES];
    self.status.text = @"Test text queued";
}

- (void)callObserver:(CXCallObserver *)observer callChanged:(CXCall *)call {
    if (self.sim) return;   // SIMBridge reports calls with numbers
    if ((!self.linked && !self.bannerRadio) || call.outgoing) return;
    NSString *identifier = call.UUID.UUIDString;
    if (call.hasEnded || call.hasConnected) {
        if (![self.ringingID isEqualToString:identifier]) return;
        [self.bannerRadio setRingingCall:nil];
        [self enqueue:@{@"type": @"call_ended", @"id": identifier}];
        self.ringingID = nil;
    } else if (!self.ringingID) {
        self.ringingID = identifier;
        [self.bannerRadio setRingingCall:call.UUID];
        [self enqueue:@{@"type": @"incoming_call", @"id": identifier, @"callerNumber": @"", @"callerName": @"Incoming on iPhone 5"}];
    }
}

// To the main iPhone, over the best link there is. Wi-Fi first; when that socket is gone (its app went to the background)
// the Bluetooth link: iOS wakes the main app for Bluetooth data. Only links that were approved ever get anything.
- (void)enqueue:(NSDictionary *)packet {
    if (self.tcp.connected) [self.tcp send:packet];
    else if (self.usingWiFi && self.wifi.approved) [self.wifi send:packet];
    else if (self.bleApproved) [self sendBluetooth:packet];
}

- (void)sendBluetooth:(NSDictionary *)packet {
    if (!self.peer || self.queue.count > 3000) return;           // whole packets only: half a packet would garble all that follow
    NSData *data = [NSJSONSerialization dataWithJSONObject:packet options:0 error:NULL];
    if (!data || data.length > 65536) return;
    uint32_t length = CFSwapInt32HostToBig((uint32_t)data.length);
    NSMutableData *frame = [NSMutableData dataWithBytes:&length length:sizeof(length)];
    [frame appendData:data];
    NSUInteger chunk = MIN(180, self.peer.maximumUpdateValueLength);
    if (chunk == 0) return;
    for (NSUInteger offset = 0; offset < frame.length; offset += chunk) {
        [self.queue addObject:[frame subdataWithRange:NSMakeRange(offset, MIN(chunk, frame.length - offset))]];
    }
    [self flush];
}

- (void)flush {
    while (self.peer && self.queue.count) {
        if (![self.bluetooth updateValue:self.queue.firstObject forCharacteristic:self.events onSubscribedCentrals:@[self.peer]]) return;  // resumes in IsReadyToUpdateSubscribers
        [self.queue removeObjectAtIndex:0];
    }
}
- (void)peripheralManagerIsReadyToUpdateSubscribers:(CBPeripheralManager *)manager { [self flush]; }

- (void)peripheralManager:(CBPeripheralManager *)manager didReceiveReadRequest:(CBATTRequest *)request {
    if (request.offset != 0 || ![request.characteristic.UUID isEqual:self.protectedEvents.UUID]) {
        [manager respondToRequest:request withResult:CBATTErrorInvalidOffset];
        return;
    }
    if (![request.central.identifier isEqual:self.peer.identifier]) {
        [manager respondToRequest:request withResult:CBATTErrorInsufficientAuthorization];
        return;
    }
    NSData *chunk = self.queue.firstObject;
    request.value = chunk ?: [NSData data];
    [manager respondToRequest:request withResult:CBATTErrorSuccess];
    if (chunk) [self.queue removeObjectAtIndex:0];
}

- (void)peripheralManager:(CBPeripheralManager *)manager didReceiveWriteRequests:(NSArray<CBATTRequest *> *)requests {
    CBATTRequest *first = requests.firstObject;
    if (!first) return;
    if (!self.bleApproved || ![first.central.identifier isEqual:self.peer.identifier]) {
        [manager respondToRequest:first withResult:CBATTErrorInsufficientAuthorization]; return;
    }
    for (CBATTRequest *request in requests) {
        if (request.offset || ![request.characteristic.UUID isEqual:self.commands.UUID] || self.incoming.length + request.value.length > 65540) {
            self.incoming.length = 0;
            [manager respondToRequest:first withResult:CBATTErrorInvalidAttributeValueLength]; return;
        }
        [self.incoming appendData:request.value];
    }
    [manager respondToRequest:first withResult:CBATTErrorSuccess];
    if (self.incoming.length < 4) return;
    uint32_t length = 0;
    [self.incoming getBytes:&length length:sizeof(length)];
    length = CFSwapInt32BigToHost(length);
    if (!length || length > 65536 || self.incoming.length > length + 4) { self.incoming.length = 0; return; }
    if (self.incoming.length < length + 4) return;
    id packet = [NSJSONSerialization JSONObjectWithData:[self.incoming subdataWithRange:NSMakeRange(4, length)] options:0 error:NULL];
    self.incoming.length = 0;
    if (![packet isKindOfClass:NSDictionary.class]) return;
    [self receiveCommand:packet];
}

// Persian and Arabic digits count as digits; everything else but a leading + is dropped.
- (NSString *)cleanNumber:(id)value {
    if (![value isKindOfClass:NSString.class] || [value length] > 64) return nil;
    NSMutableString *clean = [NSMutableString new];
    for (NSUInteger i = 0; i < [value length]; i++) {
        unichar ch = [value characterAtIndex:i];
        if (ch >= 0x06F0 && ch <= 0x06F9) ch = (unichar)(ch - 0x06F0 + '0'); else if (ch >= 0x0660 && ch <= 0x0669) ch = (unichar)(ch - 0x0660 + '0');
        if ((ch >= '0' && ch <= '9') || (ch == '+' && clean.length == 0)) [clean appendFormat:@"%C", ch];
    }
    NSUInteger digits = clean.length - ([clean hasPrefix:@"+"] ? 1 : 0);
    return digits >= 2 && digits <= 32 ? clean : nil;
}

// Only ever called for the approved main iPhone.
- (void)receiveCommand:(NSDictionary *)packet {
    NSString *idValue = packet[@"id"], *type = packet[@"type"];
    if (![idValue isKindOfClass:NSString.class] || idValue.length != 36 || ![type isKindOfClass:NSString.class]) return;
    if ([type isEqual:@"relay_check"]) { [self enqueue:@{@"type": @"relay_checked", @"id": idValue}]; return; }
    if ([type isEqual:@"call_action"]) {
        // before the "already handled" check: the id may be that of the dial request, and that one IS handled
        NSString *action = packet[@"body"];
        if (![action isKindOfClass:NSString.class] || !action.length || action.length > 40 || [action isEqual:@"audio_next"]) return;
        NSLog(@"[ArcRing] command from main iPhone: %@", [action hasPrefix:@"dtmf:"] ? @"dtmf" : action);
        if (![self.sim callAction:action callID:idValue]) [self enqueue:@{@"type": @"call_status", @"id": idValue, @"body": self.sim.lastError ?: @"Call action failed"}];
        return;
    }
    if ([self.data handle:packet]) return;
    // "I have it": a text that came in, or the result of one that went out
    if ([type isEqual:@"sms_received"]) { if (![self.sim confirmText:idValue]) [self.jobs seen:idValue]; return; }
    if ([type isEqual:@"codes_to"]) {                            // where codes go as iMessage; "" = nowhere
        NSString *address = packet[@"body"];
        NSString *answer = [address isKindOfClass:NSString.class] ? [self.sim setCodesAddress:address requestID:idValue] : nil;
        [self enqueue:@{@"type": @"codes_status", @"id": idValue, @"body": answer ?: @"Use the email address where your iPhone receives iMessages, not a phone number."}];
        return;
    }
    NSDictionary *before = [self.jobs job:idValue];
    if ([type isEqual:@"sms_query"]) {
        if ([before[@"sms"] boolValue]) [self enqueue:@{@"type": @"sms_status", @"id": idValue, @"body": before[@"status"]}];
        return;
    }
    BOOL sms = [type isEqual:@"sms_reply"];
    if (!sms && ![type isEqual:@"dial"]) return;
    NSString *kind = sms ? @"sms_status" : @"call_status";
    if (before) {                                                // asked again: say how it went, never do it twice
        if (!sms && [before[@"status"] hasPrefix:@"Calling"] && ![self.sim isDialUp:idValue]) [self enqueue:@{@"type": @"call_ended", @"id": idValue}];
        else [self enqueue:@{@"type": kind, @"id": idValue, @"body": before[@"status"]}];
        return;
    }
    [self.jobs add:idValue sms:sms];
    void (^report)(NSString *) = ^(NSString *value) {
        [self.jobs set:value for:idValue];
        [self enqueue:@{@"type": kind, @"id": idValue, @"body": value}];
    };
    NSString *recipient = [self cleanNumber:packet[sms ? @"sender" : @"callerNumber"]];
    if (!recipient) { report(@"Invalid phone number"); return; }
    if (sms) {
        NSString *body = packet[@"body"];
        if (![body isKindOfClass:NSString.class] || !body.length || body.length > 4000) { report(@"Invalid message"); return; }
        report(@"Sending from SIM phone…");
        [self.sim sendSMS:body to:recipient requestID:idValue done:report];
    } else {
        report([self.sim dial:recipient requestID:idValue] ? @"Calling…" : (self.sim.lastError ?: @"Call failed on the SIM phone"));
    }
}

- (void)messageComposeViewController:(MFMessageComposeViewController *)controller didFinishWithResult:(MessageComposeResult)result {
    NSString *idValue = self.pendingSMS;
    self.pendingSMS = nil;
    [controller dismissViewControllerAnimated:YES completion:nil];
    if (!idValue) return;
    NSString *status = result == MessageComposeResultSent ? @"Sent" : result == MessageComposeResultCancelled ? @"Canceled on iPhone 5" : @"SMS failed on iPhone 5";
    [self enqueue:@{@"type": @"sms_status", @"id": idValue, @"body": status}];
}

@end

@interface LegacyApp : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation LegacyApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [LegacyController new];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(LegacyApp.class)); }
}

