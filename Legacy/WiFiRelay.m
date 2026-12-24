#import "WiFiRelay.h"
#import <MultipeerConnectivity/MultipeerConnectivity.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonCrypto.h>

@interface WiFiRelay () <MCNearbyServiceAdvertiserDelegate, MCSessionDelegate>
@property(nonatomic, strong) MCNearbyServiceAdvertiser *advertiser;
@property(nonatomic, strong) MCSession *session;
@property(nonatomic, strong) MCPeerID *candidate;
@property(nonatomic, strong) NSData *key;
@property(nonatomic, strong) NSData *nonce;
@property(nonatomic) BOOL authenticated;
@property(nonatomic, readwrite) BOOL approved;
@property(nonatomic, strong) NSMutableSet<NSData *> *nonces;
@end

@implementation WiFiRelay
- (NSString *)start {
    [self stop];
    uint8_t random[10];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(random), random) != errSecSuccess) return nil;
    NSMutableString *code = [NSMutableString new];
    for (NSUInteger i = 0; i < sizeof(random); i++) [code appendFormat:@"%02x", (unsigned)random[i]];
    NSData *text = [code dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(text.bytes, (CC_LONG)text.length, digest);
    self.key = [NSData dataWithBytes:digest length:sizeof(digest)];
    self.nonces = [NSMutableSet new];
    MCPeerID *identity = [[MCPeerID alloc] initWithDisplayName:@"ArcRing iPhone 5"];
    self.session = [[MCSession alloc] initWithPeer:identity securityIdentity:nil encryptionPreference:MCEncryptionRequired];
    self.session.delegate = self;
    self.advertiser = [[MCNearbyServiceAdvertiser alloc] initWithPeer:identity discoveryInfo:nil serviceType:@"arcring-relay"];
    self.advertiser.delegate = self;
    [self.advertiser startAdvertisingPeer];
    return code;
}

- (void)stop {
    [self.advertiser stopAdvertisingPeer];
    self.advertiser.delegate = nil;
    self.session.delegate = nil;
    [self.session disconnect];
    self.advertiser = nil;
    self.session = nil;
    self.candidate = nil;
    self.key = nil;
    self.nonce = nil;
    self.authenticated = NO;
    self.approved = NO;
}

- (void)advertiser:(MCNearbyServiceAdvertiser *)advertiser didReceiveInvitationFromPeer:(MCPeerID *)peer
       withContext:(NSData *)context invitationHandler:(void (^)(BOOL, MCSession *))handler {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.advertiser != advertiser || self.candidate) { handler(NO, nil); return; }
        self.candidate = peer;
        MCSession *session = self.session;
        handler(YES, session);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (self.session == session && [self.candidate isEqual:peer] && !self.authenticated) {
                [session disconnect];
                self.candidate = nil;
            }
        });
    });
}

- (void)advertiser:(MCNearbyServiceAdvertiser *)advertiser didNotStartAdvertisingPeer:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.advertiser == advertiser && self.changed) self.changed(error.localizedDescription); });
}

- (void)approve {
    if (!self.authenticated || !self.candidate) return;
    self.approved = YES;
    [self send:@{@"type": @"hello", @"sender": @"iPhone 5 SIM test", @"body": @"sim_actions_v2"}];
}

- (void)send:(NSDictionary *)packet {
    if (!self.approved || !self.candidate) return;
    NSData *body = [NSJSONSerialization dataWithJSONObject:packet options:0 error:NULL];
    if (!body || body.length > 65536) return;
    uint8_t iv[16];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(iv), iv) != errSecSuccess) return;
    NSMutableData *cipher = [NSMutableData dataWithLength:body.length + 16];
    size_t written = 0;
    CCCryptorStatus result = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding, self.key.bytes, 16,
        iv, body.bytes, body.length, cipher.mutableBytes, cipher.length, &written);
    if (result != kCCSuccess) return;
    cipher.length = written;
    NSMutableData *sealed = [NSMutableData dataWithBytes:iv length:sizeof(iv)];
    [sealed appendData:cipher];
    NSMutableData *authenticated = [NSMutableData dataWithBytes:"event:" length:6];
    [authenticated appendData:self.nonce];
    [authenticated appendData:sealed];
    uint8_t mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, (const uint8_t *)self.key.bytes + 16, 16, authenticated.bytes, authenticated.length, mac);
    [sealed appendBytes:mac length:sizeof(mac)];
    NSError *error = nil;
    if (![self.session sendData:sealed toPeers:@[self.candidate] withMode:MCSessionSendDataReliable error:&error] && self.changed) self.changed(error.localizedDescription);
}

- (void)receiveCommand:(NSData *)data {
    if (!self.received || data.length < 64 || data.length > 65600) return;
    NSData *sealed = [data subdataWithRange:NSMakeRange(0, data.length - 32)];
    NSMutableData *authenticated = [NSMutableData dataWithBytes:"command:" length:8];
    [authenticated appendData:self.nonce];
    [authenticated appendData:sealed];
    uint8_t mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, (const uint8_t *)self.key.bytes + 16, 16, authenticated.bytes, authenticated.length, mac);
    const uint8_t *provided = (const uint8_t *)data.bytes + sealed.length;
    volatile uint8_t difference = 0;
    for (NSUInteger i = 0; i < sizeof(mac); i++) difference |= mac[i] ^ provided[i];
    if (difference) return;
    NSUInteger encryptedLength = sealed.length - 16;
    NSMutableData *body = [NSMutableData dataWithLength:encryptedLength];
    size_t written = 0;
    CCCryptorStatus result = CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
        self.key.bytes, 16, sealed.bytes, (const uint8_t *)sealed.bytes + 16,
        encryptedLength, body.mutableBytes, body.length, &written);
    if (result != kCCSuccess) return;
    body.length = written;
    id packet = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    if ([packet isKindOfClass:NSDictionary.class]) self.received(packet);
}

- (void)session:(MCSession *)session didReceiveData:(NSData *)data fromPeer:(MCPeerID *)peer {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.session != session || ![self.candidate isEqual:peer]) return;
        if (self.approved) {
            [self receiveCommand:data];
            return;
        }
        if (self.authenticated || data.length != 68) return;
        NSData *nonce = [data subdataWithRange:NSMakeRange(0, 36)];
        NSMutableData *message = [NSMutableData dataWithBytes:"join:" length:5];
        [message appendData:nonce];
        uint8_t mac[CC_SHA256_DIGEST_LENGTH];
        CCHmac(kCCHmacAlgSHA256, (const uint8_t *)self.key.bytes + 16, 16, message.bytes, message.length, mac);
        const uint8_t *provided = (const uint8_t *)data.bytes + 36;
        volatile uint8_t difference = 0;
        for (NSUInteger i = 0; i < sizeof(mac); i++) difference |= mac[i] ^ provided[i];
        if (difference || [self.nonces containsObject:nonce]) {
            if (self.changed) self.changed(@"Wi-Fi code did not match");
            [session disconnect];
            self.candidate = nil;
            return;
        }
        [self.nonces addObject:nonce];
        self.nonce = nonce;
        self.authenticated = YES;
        if (self.verified) self.verified();
    });
}

- (void)session:(MCSession *)session peer:(MCPeerID *)peer didChangeState:(MCSessionState)state {
    if (state != MCSessionStateNotConnected) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.session != session || ![self.candidate isEqual:peer]) return;
        self.candidate = nil;
        self.authenticated = NO;
        self.nonce = nil;
        self.approved = NO;
        if (self.disconnected) self.disconnected();
    });
}

- (void)session:(MCSession *)session didReceiveStream:(NSInputStream *)stream withName:(NSString *)name fromPeer:(MCPeerID *)peer {}
- (void)session:(MCSession *)session didStartReceivingResourceWithName:(NSString *)name fromPeer:(MCPeerID *)peer withProgress:(NSProgress *)progress {}
- (void)session:(MCSession *)session didFinishReceivingResourceWithName:(NSString *)name fromPeer:(MCPeerID *)peer atURL:(NSURL *)url withError:(NSError *)error {}
@end
