#import <Foundation/Foundation.h>

/// Tells the AudioTap (inside mediaserverd, see AudioTap/Tweak.x) what it needs to know: the password of the audio link,
/// whether a call is on, whether you are muted. The audio itself goes straight between the tap and the main iPhone.
@interface AudioRelay : NSObject
- (void)start;
/// "ip,ip:port:token" for the main iPhone, or nil when this phone has no Wi-Fi address.
- (NSString *)endpoint;
/// A different iPhone was approved: the one before must not get or send any more audio.
- (void)renewToken;
- (void)setCallActive:(BOOL)on;
- (void)setMuted:(BOOL)muted;
/// "Use this phone's microphone": off by default, saved. Off = in a call this phone neither listens nor plays.
@property(nonatomic) BOOL ownMic;
/// Every few seconds: sign of life for the tap, and the off switch file.
- (void)beat;
/// The off switch file exists (see AudioTap/Tweak.x).
+ (BOOL)switchedOff;
@end
