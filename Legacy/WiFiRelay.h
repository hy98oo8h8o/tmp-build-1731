#import <Foundation/Foundation.h>

@interface WiFiRelay : NSObject
@property(nonatomic, copy) void (^changed)(NSString *);
@property(nonatomic, copy) void (^verified)(void);
@property(nonatomic, copy) void (^disconnected)(void);
@property(nonatomic, copy) void (^received)(NSDictionary *);
@property(nonatomic, readonly) BOOL approved;
- (NSString *)start;
- (void)stop;
- (void)approve;
- (void)send:(NSDictionary *)packet;
@end
