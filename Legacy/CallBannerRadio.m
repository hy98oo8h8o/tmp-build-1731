#import "CallBannerRadio.h"
#import <CommonCrypto/CommonHMAC.h>
#import <Security/Security.h>

@interface CallBannerRadio ()
@property(nonatomic, strong) NSUUID *serviceID;
@property(nonatomic, strong) NSData *secret;
@property(nonatomic, strong) CBPeripheralManager *manager;
@property(nonatomic, strong) CBMutableCharacteristic *event;
@property(nonatomic, strong) NSData *current;
@end

@implementation CallBannerRadio
- (instancetype)init {
    if ((self = [super init])) {
        uint8_t key[32];
        if (SecRandomCopyBytes(kSecRandomDefault, sizeof(key), key) != errSecSuccess) return nil;
        _secret = [NSData dataWithBytes:key length:sizeof(key)];
        _serviceID = [NSUUID UUID];
        _manager = [[CBPeripheralManager alloc] initWithDelegate:self queue:dispatch_get_main_queue()];
    }
    return self;
}

- (NSDictionary *)configuration {
    return @{@"type": @"call_banner_radio", @"id": self.serviceID.UUIDString,
             @"body": [self.secret base64EncodedStringWithOptions:0]};
}

- (void)peripheralManagerDidUpdateState:(CBPeripheralManager *)manager {
    self.event = nil;
    if (manager.state != CBManagerStatePoweredOn) return;
    self.event = [[CBMutableCharacteristic alloc] initWithType:[CBUUID UUIDWithString:@"8F6D0006-3A4B-4C5D-9E10-112233445566"]
        properties:(CBCharacteristicPropertyRead | CBCharacteristicPropertyNotify) value:nil permissions:CBAttributePermissionsReadable];
    CBMutableService *service = [[CBMutableService alloc] initWithType:[CBUUID UUIDWithNSUUID:self.serviceID] primary:YES];
    service.characteristics = @[self.event];
    [manager addService:service];
}

- (void)peripheralManager:(CBPeripheralManager *)manager didAddService:(CBService *)service error:(NSError *)error {
    if (!error) [manager startAdvertising:@{CBAdvertisementDataServiceUUIDsKey: @[service.UUID]}];
}

- (void)setRingingCall:(NSUUID *)identifier {
    self.current = nil;
    if (identifier) {
        uuid_t bytes;
        [identifier getUUIDBytes:bytes];
        NSMutableData *packet = [NSMutableData dataWithBytes:bytes length:sizeof(bytes)];
        uint32_t issued = CFSwapInt32HostToBig((uint32_t)[NSDate date].timeIntervalSince1970);
        [packet appendBytes:&issued length:sizeof(issued)];
        uint8_t tag[32];
        CCHmac(kCCHmacAlgSHA256, self.secret.bytes, self.secret.length, packet.bytes, packet.length, tag);
        [packet appendBytes:tag length:sizeof(tag)];
        self.current = packet;
    }
    [self signalSubscribers];
}

- (void)signalSubscribers {
    if (self.manager.state != CBManagerStatePoweredOn || !self.event.subscribedCentrals.count) return;
    uint8_t marker = 1;
    [self.manager updateValue:[NSData dataWithBytes:&marker length:1] forCharacteristic:self.event onSubscribedCentrals:nil];
}

- (void)peripheralManagerIsReadyToUpdateSubscribers:(CBPeripheralManager *)manager { [self signalSubscribers]; }

- (void)peripheralManager:(CBPeripheralManager *)manager didReceiveReadRequest:(CBATTRequest *)request {
    NSData *data = self.current ?: [NSData data];
    if (![request.characteristic.UUID isEqual:self.event.UUID] || request.offset > data.length) {
        [manager respondToRequest:request withResult:CBATTErrorInvalidOffset];
        return;
    }
    request.value = [data subdataWithRange:NSMakeRange(request.offset, data.length - request.offset)];
    [manager respondToRequest:request withResult:CBATTErrorSuccess];
}

- (void)stop {
    self.manager.delegate = nil;
    if (self.manager.state == CBManagerStatePoweredOn) {
        [self.manager stopAdvertising];
        [self.manager removeAllServices];
    }
}
@end
