#import "WakeBeacon.h"
#import <CoreBluetooth/CoreBluetooth.h>
#import <CoreLocation/CoreLocation.h>
#include <unistd.h>

@interface WakeBeacon () <CBPeripheralManagerDelegate>
@property(nonatomic, strong) CBPeripheralManager *manager;
@property(nonatomic) BOOL ringing, refused;
@end

@implementation WakeBeacon

- (BOOL)enabled { return access("/var/mobile/Media/arcring-beacon-on", F_OK) == 0; }

- (NSString *)saved {
    NSUserDefaults *store = [NSUserDefaults standardUserDefaults];
    NSString *uuid = [store stringForKey:@"wakeBeacon"];
    if (uuid.length != 36) { uuid = NSUUID.UUID.UUIDString; [store setObject:uuid forKey:@"wakeBeacon"]; }
    return uuid;
}
- (NSString *)uuid { return self.enabled && !self.refused ? self.saved : nil; }

- (void)setRinging:(BOOL)ringing {
    if (ringing && !self.enabled) ringing = NO;
    if (ringing == _ringing) return;
    _ringing = ringing;
    if (ringing && !self.manager) {                              // starts as soon as it reports "powered on"
        self.manager = [[CBPeripheralManager alloc] initWithDelegate:self queue:dispatch_get_main_queue() options:@{CBPeripheralManagerOptionShowPowerAlertKey: @NO}];
        return;
    }
    [self update];
}

- (void)update {
    if (self.manager.state != CBManagerStatePoweredOn) return;
    if (!self.ringing) { [self.manager stopAdvertising]; NSLog(@"[ArcRing] wake beacon off"); return; }
    CLBeaconRegion *region = [[CLBeaconRegion alloc] initWithProximityUUID:[[NSUUID alloc] initWithUUIDString:self.saved] identifier:@"arcring.wake"];
    NSDictionary *data = [region peripheralDataWithMeasuredPower:nil];
    if (data) [self.manager startAdvertising:data];
}
- (void)peripheralManagerDidUpdateState:(CBPeripheralManager *)manager { if (self.ringing) [self update]; }
- (void)peripheralManagerDidStartAdvertising:(CBPeripheralManager *)manager error:(NSError *)error {
    self.refused = error != nil;
    NSLog(@"[ArcRing] wake beacon %@", error ? [NSString stringWithFormat:@"refused (%ld)", (long)error.code] : @"accepted by Bluetooth");
}
@end
