#import <CoreBluetooth/CoreBluetooth.h>

@interface CallBannerRadio : NSObject <CBPeripheralManagerDelegate>
@property(nonatomic, readonly) NSDictionary *configuration;
- (void)setRingingCall:(NSUUID *)identifier;
- (void)stop;
@end
