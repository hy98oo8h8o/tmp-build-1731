#import "SIMData.h"
#import "SIMBridge.h"
#import "BridgeRules.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Contacts/Contacts.h>
#import <CoreTelephony/CTTelephonyNetworkInfo.h>
#import <CoreTelephony/CTCarrier.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <sqlite3.h>
#import <notify.h>
#include <unistd.h>

static NSString *const kSMS = @"/var/mobile/Library/SMS/sms.db";
static NSString *const kCalls = @"/var/mobile/Library/CallHistoryDB/CallHistory.storedata";
static NSString *const kInCall = @"The SIM phone is in a call. Try again after it.";

static NSMutableData *Units(NSString *s) {                       // UTF-16 for BridgeRules.h
    NSMutableData *d = [NSMutableData dataWithLength:MAX(s.length, 1) * sizeof(unichar)];
    [s getCharacters:d.mutableBytes range:NSMakeRange(0, s.length)];
    return d;
}
static BOOL SameNumber(NSString *a, NSString *b) {
    if (!a.length || !b.length || a.length > 200 || b.length > 200) return NO;
    return br_same_number(Units(a).bytes, (int)a.length, Units(b).bytes, (int)b.length);
}
static NSString *Column(sqlite3_stmt *st, int i) {
    const char *t = (const char *)sqlite3_column_text(st, i);
    return (t ? [NSString stringWithUTF8String:t] : nil) ?: @"";
}
static NSString *Trim(id s) { return [s isKindOfClass:NSString.class] ? [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @""; }
static NSUInteger JSONBytes(NSDictionary *d) { return [NSJSONSerialization dataWithJSONObject:d options:0 error:NULL].length; }

@interface SIMData ()
@property(nonatomic, weak) SIMBridge *sim;
@property(nonatomic, strong) dispatch_queue_t work;              // everything slow
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *waiting;
@property(nonatomic) BOOL busy;
@property(atomic) BOOL pause;                                    // the same as callsUp, for the work queue
@property(nonatomic) unsigned pauses;                            // how many calls there were
// contacts, work queue only
@property(nonatomic, strong) NSArray<NSDictionary *> *people;
@property(nonatomic, copy) NSString *peopleHash;
@property(atomic) BOOL peopleOld;
// answers to changes, so that a repeated packet never does it twice
@property(nonatomic, strong) NSMutableDictionary<NSString *, id> *answers;
@property(nonatomic, strong) NSMutableArray<NSString *> *answerOrder;
// status
@property(nonatomic, strong) CTTelephonyNetworkInfo *network;
@property(nonatomic, copy) NSString *lastStatus;
@property(nonatomic) NSTimeInterval statusAt;
@property(nonatomic) BOOL statusWanted, statusBusy;
// find
@property(nonatomic, strong) AVAudioPlayer *tone;
@property(nonatomic, copy) NSString *findID;
@property(nonatomic) int displayToken;
@property(nonatomic) BOOL displayWasOff;
// carrier code
@property(nonatomic, copy) NSString *ussdID;
@property(nonatomic) int ussdRound;
@end

@implementation SIMData

- (instancetype)initWithBridge:(SIMBridge *)sim {
    if ((self = [super init])) {
        _sim = sim;
        _work = dispatch_queue_create("arcring.data", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        _waiting = [NSMutableArray new]; _answers = [NSMutableDictionary new]; _answerOrder = [NSMutableArray new];
        _peopleOld = YES; _displayToken = -1;
        _network = [CTTelephonyNetworkInfo new];
        UIDevice.currentDevice.batteryMonitoringEnabled = YES;
        __weak typeof(self) weakSelf = self;
        [[NSNotificationCenter defaultCenter] addObserverForName:CNContactStoreDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) { weakSelf.peopleOld = YES; }];
        [self restoreVolume];                                    // this app stopped in the middle of the "find" sound
    }
    return self;
}
- (NSTimeInterval)now { return NSProcessInfo.processInfo.systemUptime; }
- (void)send:(NSDictionary *)packet { if (self.emit && self.linked && self.linked()) self.emit(packet); }

- (void)setCallsUp:(BOOL)up {
    if (up == _callsUp) return;
    _callsUp = up; self.pause = up; if (up) self.pauses++;
    if (up) { [self stopFind:@"A call came in"]; return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self next]; });
}

#pragma mark what this phone can do

- (NSString *)features {
    NSMutableArray *can = [NSMutableArray new];
    if (self.overWiFi && self.overWiFi()) {
        if (access(kSMS.fileSystemRepresentation, R_OK) == 0) [can addObject:@"history"];
        CNAuthorizationStatus s = [CNContactStore authorizationStatusForEntityType:CNEntityTypeContacts];
        if (s != CNAuthorizationStatusDenied && s != CNAuthorizationStatusRestricted) [can addObject:@"contacts"];
    }
    [can addObject:@"status"];
    [can addObject:@"find"];
    if ([self ussdFunction:"CTUSSDSessionSendResponse"] && [self ussdFunction:"CTUSSDSessionCancel"] && [self ussdName:"kCTUSSDSessionStringNotification"] && self.sim.canDialCodes) [can addObject:@"ussd"];
    if ([self canDelete]) [can addObject:@"delete"];
    if (self.sim.canSwap) [can addObject:@"swap"];
    return [can componentsJoinedByString:@","];
}
- (void)greet {
    [self.waiting removeAllObjects];                             // asked before the link broke: it asks again itself
    NSString *features = [self features];
    NSLog(@"[ArcRing] features: %@", features);
    [self send:@{@"type": @"features", @"id": NSUUID.UUID.UUIDString, @"body": features}];
    self.lastStatus = nil; self.statusWanted = YES;
    [self checkStatus];
}

- (BOOL)handle:(NSDictionary *)packet {
    static NSSet *lists, *changes;
    if (!lists) { lists = [NSSet setWithObjects:@"history_get", @"contacts_get", nil]; changes = [NSSet setWithObjects:@"contact_save", @"contact_delete", @"sms_delete", nil]; }
    NSString *type = packet[@"type"], *ident = packet[@"id"];
    if ([lists containsObject:type]) {
        if (!self.overWiFi || !self.overWiFi()) return YES;
        for (NSDictionary *old in self.waiting) if ([old[@"id"] isEqual:ident]) return YES;
        if (self.waiting.count < 8) [self.waiting addObject:packet];
        [self next];
        return YES;
    }
    if ([changes containsObject:type]) { [self change:packet]; return YES; }
    if ([type isEqual:@"find"]) { if ([packet[@"body"] isEqual:@"on"]) [self startFind:ident]; else [self stopFind:@"Stopped"]; return YES; }
    if ([type isEqual:@"ussd"]) { [self startCode:packet]; return YES; }
    if ([type isEqual:@"ussd_answer"]) { [self answerCode:packet]; return YES; }
    if ([type isEqual:@"ussd_cancel"]) { [self cancelCode]; return YES; }
    return NO;
}

#pragma mark long lists, one page at a time

- (void)next {
    if (self.busy || self.callsUp || !self.waiting.count) return;
    self.busy = YES;
    NSDictionary *ask = self.waiting.firstObject; unsigned calls = self.pauses;
    dispatch_async(self.work, ^{
        NSDictionary *page = nil;
        @autoreleasepool {
            if ([ask[@"type"] isEqual:@"contacts_get"]) page = [self contactsPage:ask];
            else if ([ask[@"body"] isEqual:@"calls"]) page = [self callsPage:ask];
            else if ([ask[@"body"] isEqual:@"sms"]) page = [self smsPage:ask];
            else page = @{};
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (page && calls == self.pauses) {
                [self.waiting removeObjectIdenticalTo:ask];
                if (page.count && self.overWiFi && self.overWiFi()) [self send:page];
            }                                                    // else: it stays first in line and is read again after the call
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ self.busy = NO; [self next]; });
        });
    });
}
- (long long)number:(id)value { return [value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class] ? MAX(0, [value longLongValue]) : 0; }

- (sqlite3 *)open:(NSString *)path {                             // read-only, always
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) { if (db) sqlite3_close(db); return NULL; }
    sqlite3_busy_timeout(db, 300);
    return db;
}
- (NSDictionary *)failed:(NSString *)type ask:(NSDictionary *)ask { return @{@"type": type, @"id": ask[@"id"], @"entries": @[], @"next": NSNull.null, @"body": @"The SIM phone could not read this."}; }

- (NSDictionary *)smsPage:(NSDictionary *)ask {
    sqlite3 *db = [self open:kSMS]; sqlite3_stmt *st = NULL;
    if (!db || sqlite3_prepare_v2(db, BR_SMS_PAGE, -1, &st, NULL) != SQLITE_OK) { if (db) sqlite3_close(db); return [self failed:@"history_sms" ask:ask]; }
    __block NSDictionary<NSString *, NSString *> *sent = nil; __block NSString *codes = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{ sent = self.sim.sentRows; codes = self.sim.codesAddress; });
    sqlite3_bind_int64(st, 1, [self number:ask[@"since"]]); sqlite3_bind_int(st, 2, BR_SMS_PER_PAGE);
    NSMutableArray *entries = [NSMutableArray new]; NSUInteger bytes = 0; int looked = 0, rc = SQLITE_DONE; long long last = 0; BOOL full = NO;
    while (!self.pause && (rc = sqlite3_step(st)) == SQLITE_ROW) {
        long long row = sqlite3_column_int64(st, 0);
        NSString *text = [Column(st, 1) stringByReplacingOccurrencesOfString:@"\uFFFC" withString:@""], *number = Column(st, 5);   // FFFC = place of a picture
        BOOL out = sqlite3_column_int(st, 3) != 0;
        if (text.length > 12000) text = [[text substringToIndex:[text rangeOfComposedCharacterSequenceAtIndex:12000].location] stringByAppendingString:@"…"];
        BOOL wanted = Trim(text).length && number.length && !(codes && [codes caseInsensitiveCompare:number] == NSOrderedSame);
        if (wanted) {
            NSDictionary *e = @{@"id": sent[@(row).stringValue] ?: [SIMBridge idForRow:row], @"number": number, @"text": text, @"date": @(br_ms(sqlite3_column_double(st, 2))),
                                @"out": out ? @YES : @NO, @"read": out || sqlite3_column_int(st, 4) ? @YES : @NO};
            NSUInteger size = JSONBytes(e);
            if (entries.count && bytes + size > BR_PAGE_BYTES) { full = YES; break; }          // this row starts the next page
            bytes += size + 1; [entries addObject:e];
        }
        last = row; looked++;
    }
    sqlite3_finalize(st); sqlite3_close(db);
    if (self.pause) return nil;
    if (rc != SQLITE_ROW && rc != SQLITE_DONE) return [self failed:@"history_sms" ask:ask];
    id next = full || looked == BR_SMS_PER_PAGE ? @(last).stringValue : NSNull.null;
    return @{@"type": @"history_sms", @"id": ask[@"id"], @"entries": entries, @"next": next};
}

- (NSDictionary *)callsPage:(NSDictionary *)ask {
    sqlite3 *db = [self open:kCalls]; sqlite3_stmt *st = NULL;
    if (!db || sqlite3_prepare_v2(db, BR_CALLS_PAGE, -1, &st, NULL) != SQLITE_OK) { if (db) sqlite3_close(db); return [self failed:@"history_calls" ask:ask]; }
    long long skip = MIN([self number:ask[@"since"]], BR_CALLS_MAX); int limit = (int)MIN(BR_CALLS_PER_PAGE, BR_CALLS_MAX - skip);
    sqlite3_bind_int64(st, 1, skip); sqlite3_bind_int(st, 2, limit);
    NSMutableArray *entries = [NSMutableArray new]; int looked = 0, rc = SQLITE_DONE;
    while (!self.pause && (rc = sqlite3_step(st)) == SQLITE_ROW) {
        looked++;
        NSString *unique = Column(st, 1); BOOL out = sqlite3_column_int(st, 5) != 0;
        if (unique.length != 36) unique = [NSString stringWithFormat:@"5A5A5A5A-0001-4000-8000-%012llX", (long long)sqlite3_column_int64(st, 0)];
        [entries addObject:@{@"id": unique.uppercaseString, @"number": Column(st, 2), @"date": @(br_ms(sqlite3_column_double(st, 3))),      // number "" = hidden
                             @"seconds": @((int)MAX(0, sqlite3_column_double(st, 4))), @"out": out ? @YES : @NO, @"missed": !out && !sqlite3_column_int(st, 6) ? @YES : @NO}];
    }
    sqlite3_finalize(st); sqlite3_close(db);
    if (self.pause) return nil;
    if (rc != SQLITE_ROW && rc != SQLITE_DONE) return [self failed:@"history_calls" ask:ask];
    return @{@"type": @"history_calls", @"id": ask[@"id"], @"entries": entries, @"next": limit > 0 && looked == limit && skip + looked < BR_CALLS_MAX ? @(skip + looked).stringValue : NSNull.null};
}

#pragma mark contacts

- (BOOL)mayReadContacts:(CNContactStore *)store {                // work queue: may wait for H's answer on the SIM phone
    CNAuthorizationStatus s = [CNContactStore authorizationStatusForEntityType:CNEntityTypeContacts];
    if (s == CNAuthorizationStatusAuthorized) return YES;
    if (s != CNAuthorizationStatusNotDetermined) return NO;
    __block BOOL ok = NO; dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [store requestAccessForEntityType:CNEntityTypeContacts completionHandler:^(BOOL granted, NSError *e) { ok = granted; dispatch_semaphore_signal(done); }];
    return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)) == 0 && ok;
}
static NSString *NameOf(CNContact *c) {
    NSString *name = Trim([CNContactFormatter stringFromContact:c style:CNContactFormatterStyleFullName]);
    return name.length ? name : Trim(c.organizationName);
}
static NSArray *NameKeys(void) { return @[[CNContactFormatter descriptorForRequiredKeysForStyle:CNContactFormatterStyleFullName], CNContactOrganizationNameKey, CNContactPhoneNumbersKey]; }

// The list without pictures stays in memory; its fingerprint covers names, numbers, labels and pictures. nil = interrupted or failed.
- (BOOL)readPeople:(CNContactStore *)store {
    if (!self.peopleOld && self.people) return YES;
    self.peopleOld = NO;                                         // before reading: a change while we read counts as new
    CNContactFetchRequest *request = [[CNContactFetchRequest alloc] initWithKeysToFetch:[NameKeys() arrayByAddingObject:CNContactThumbnailImageDataKey]];
    request.sortOrder = CNContactSortOrderGivenName;
    NSMutableArray *found = [NSMutableArray new]; __block uint64_t hash = BR_HASH_START;
    BOOL ok = [store enumerateContactsWithFetchRequest:request error:NULL usingBlock:^(CNContact *c, BOOL *stop) {
        @autoreleasepool {
            if (self.pause || found.count >= BR_CONTACTS_MAX) { *stop = YES; return; }
            NSString *name = NameOf(c); NSData *photo = c.thumbnailImageData;
            for (CNLabeledValue<CNPhoneNumber *> *phone in c.phoneNumbers) {
                NSString *number = Trim(phone.value.stringValue);
                if (!number.length || number.length > 64) continue;
                NSString *label = phone.label ? [CNLabeledValue localizedStringForLabel:phone.label] : @"";
                [found addObject:@{@"who": c.identifier, @"name": name.length > 200 ? [name substringToIndex:200] : name.length ? name : number, @"number": number, @"label": label ?: @"", @"photo": photo.length ? @YES : @NO}];
                for (NSString *part in @[name ?: @"", number, label ?: @""]) { NSData *d = [part dataUsingEncoding:NSUTF8StringEncoding]; hash = br_hash(hash, d.bytes, d.length); }
                hash = br_hash(hash, photo.bytes, photo.length);
            }
        }
    }];
    if (!ok || self.pause) { self.peopleOld = YES; return NO; }
    self.people = found; self.peopleHash = [NSString stringWithFormat:@"%016llx", (unsigned long long)hash];
    return YES;
}
- (NSString *)smallPhoto:(NSData *)data {                        // JPEG, at most 96 px and 6 KB
    UIImage *image = data.length && data.length < 4000000 ? [UIImage imageWithData:data] : nil;
    CGFloat w = image.size.width, h = image.size.height;
    if (!image || w < 1 || h < 1) return nil;
    for (int side = 96; side >= 48; side -= 24) {
        CGFloat scale = MIN(1, side / MAX(w, h)); CGSize size = CGSizeMake(MAX(1, (int)(w * scale)), MAX(1, (int)(h * scale)));
        UIGraphicsBeginImageContextWithOptions(size, YES, 1);
        [UIColor.whiteColor setFill]; UIRectFill(CGRectMake(0, 0, size.width, size.height));
        [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
        UIImage *small = UIGraphicsGetImageFromCurrentImageContext(); UIGraphicsEndImageContext();
        for (int quality = 7; quality >= 3; quality -= 2) {
            NSData *jpeg = small ? UIImageJPEGRepresentation(small, quality / 10.0) : nil;
            if (jpeg.length && jpeg.length <= 6144) return [jpeg base64EncodedStringWithOptions:0];
        }
    }
    return nil;
}
// ask: body = the hash the main iPhone has, since = "<hash>:<number>" from the page before. The list changed in between: starts again at 0.
- (NSDictionary *)contactsPage:(NSDictionary *)ask {
    CNContactStore *store = [CNContactStore new];
    if (![self mayReadContacts:store] || ![self readPeople:store]) return self.pause ? nil : [self failed:@"contacts_page" ask:ask];
    NSString *since = [ask[@"since"] isKindOfClass:NSString.class] ? ask[@"since"] : @""; NSUInteger from = 0;
    NSArray *parts = [since componentsSeparatedByString:@":"];
    if (parts.count == 2 && [parts[0] isEqual:self.peopleHash]) from = (NSUInteger)MIN([self number:parts[1]], (long long)self.people.count);
    else if (parts.count != 2 && [ask[@"body"] isEqual:self.peopleHash]) return @{@"type": @"contacts_same", @"id": ask[@"id"], @"body": self.peopleHash};
    NSMutableArray *entries = [NSMutableArray new]; NSUInteger bytes = 0, i = from;
    NSString *who = nil, *photo = nil;
    for (; i < self.people.count && entries.count < BR_CONTACTS_PER_PAGE; i++) {
        if (self.pause) return nil;
        @autoreleasepool {
            NSDictionary *p = self.people[i];
            NSMutableDictionary *e = [@{@"name": p[@"name"], @"number": p[@"number"], @"label": p[@"label"]} mutableCopy];
            if ([p[@"photo"] boolValue]) {
                if (![who isEqual:p[@"who"]]) { who = p[@"who"]; photo = [self smallPhoto:[store unifiedContactWithIdentifier:who keysToFetch:@[CNContactThumbnailImageDataKey] error:NULL].thumbnailImageData]; }
                if (photo) e[@"photo"] = photo;
            }
            NSUInteger size = JSONBytes(e);
            if (entries.count && bytes + size > BR_PAGE_BYTES) break;
            bytes += size + 1; [entries addObject:e];
        }
    }
    return @{@"type": @"contacts_page", @"id": ask[@"id"], @"body": self.peopleHash, @"first": from ? @NO : @YES, @"entries": entries,
             @"next": i < self.people.count ? [NSString stringWithFormat:@"%@:%lu", self.peopleHash, (unsigned long)i] : NSNull.null};
}

#pragma mark changes: once per packet id, only what the packet names

- (void)change:(NSDictionary *)packet {
    NSString *ident = packet[@"id"], *type = packet[@"type"]; id before = self.answers[ident];
    if (before) { if ([before isKindOfClass:NSDictionary.class]) [self send:before]; return; }      // NSNull = still at it
    self.answers[ident] = NSNull.null; [self.answerOrder addObject:ident];
    if (self.answerOrder.count > 100) { [self.answers removeObjectForKey:self.answerOrder.firstObject]; [self.answerOrder removeObjectAtIndex:0]; }
    void (^done)(NSString *, NSArray *) = ^(NSString *body, NSArray *gone) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableDictionary *answer = [@{@"type": gone ? @"sms_deleted" : @"contact_result", @"id": ident, @"body": body} mutableCopy];
            if (gone) answer[@"entries"] = gone;
            if (self.answers[ident]) self.answers[ident] = answer;
            [self send:answer];
        });
    };
    BOOL texts = [type isEqual:@"sms_delete"];
    if (self.callsUp) { done(kInCall, texts ? @[] : nil); return; }
    if (texts) { [self deleteTexts:packet done:done]; return; }
    dispatch_async(self.work, ^{ @autoreleasepool { done([type isEqual:@"contact_save"] ? [self saveContact:packet] : [self deleteContact:packet], nil); } });
}

// The one contact with this number. More than one: nobody is touched.
- (CNMutableContact *)contactWith:(NSString *)number in:(CNContactStore *)store count:(int *)count {
    CNContactFetchRequest *request = [[CNContactFetchRequest alloc] initWithKeysToFetch:[NameKeys() arrayByAddingObjectsFromArray:@[
        CNContactGivenNameKey, CNContactFamilyNameKey, CNContactMiddleNameKey, CNContactNamePrefixKey, CNContactNameSuffixKey]]];
    __block CNContact *found = nil; __block int n = 0;
    BOOL ok = [store enumerateContactsWithFetchRequest:request error:NULL usingBlock:^(CNContact *c, BOOL *stop) {
        for (CNLabeledValue<CNPhoneNumber *> *p in c.phoneNumbers) if (SameNumber(p.value.stringValue, number)) { found = c; n++; break; }
    }];
    *count = ok ? n : -1;
    return ok && n == 1 ? [found mutableCopy] : nil;
}
- (NSString *)saveContact:(NSDictionary *)packet {
    NSString *name = Trim(packet[@"callerName"]), *number = Trim(packet[@"callerNumber"]), *old = Trim(packet[@"body"]);
    char digits[32];
    if (!name.length || name.length > 200) return @"The name is missing or too long.";
    if (number.length > 64 || br_digits(Units(number).bytes, (int)number.length, digits) < 2) return @"This is not a phone number.";
    CNContactStore *store = [CNContactStore new]; int count = 0;
    if (![self mayReadContacts:store]) return @"The SIM phone does not allow changing contacts.";
    CNMutableContact *c = [self contactWith:old.length ? old : number in:store count:&count];
    if (count < 0) return @"The SIM phone could not read its contacts.";
    CNSaveRequest *save = [CNSaveRequest new];
    CNPhoneNumber *phone = [CNPhoneNumber phoneNumberWithStringValue:number];
    if (!old.length) {
        if (count == 1 && [NameOf(c) isEqualToString:name]) return @"Saved";                  // asked again after a restart
        if (count) return @"This number is already in the SIM phone's contacts.";
        c = [CNMutableContact new]; c.givenName = name;
        c.phoneNumbers = @[[CNLabeledValue labeledValueWithLabel:CNLabelPhoneNumberMobile value:phone]];
        [save addContact:c toContainerWithIdentifier:nil];
    } else {
        if (count > 1) return @"Several contacts on the SIM phone have this number. Change it there.";
        if (!c) return @"This contact is no longer on the SIM phone.";
        NSMutableArray *phones = [NSMutableArray new]; BOOL replaced = NO;
        for (CNLabeledValue<CNPhoneNumber *> *p in c.phoneNumbers) {
            BOOL this = !replaced && SameNumber(p.value.stringValue, old);
            if (this) replaced = YES;
            [phones addObject:this ? [p labeledValueBySettingValue:phone] : p];
        }
        c.phoneNumbers = phones;
        if (![NameOf(c) isEqualToString:name]) { c.givenName = name; c.familyName = @""; c.middleName = @""; c.namePrefix = @""; c.nameSuffix = @""; }
        [save updateContact:c];
    }
    NSError *error = nil; BOOL ok = [store executeSaveRequest:save error:&error];
    self.peopleOld = YES;
    NSLog(@"[ArcRing] contact saved: %d (%ld)", ok, (long)error.code);
    return ok ? @"Saved" : @"The SIM phone could not save this contact.";
}
- (NSString *)deleteContact:(NSDictionary *)packet {
    NSString *number = Trim(packet[@"callerNumber"]); char digits[32];
    if (number.length > 64 || br_digits(Units(number).bytes, (int)number.length, digits) < 2) return @"This is not a phone number.";
    CNContactStore *store = [CNContactStore new]; int count = 0;
    if (![self mayReadContacts:store]) return @"The SIM phone does not allow changing contacts.";
    CNMutableContact *c = [self contactWith:number in:store count:&count];
    if (count < 0) return @"The SIM phone could not read its contacts.";
    if (count > 1) return @"Several contacts on the SIM phone have this number. Delete it there.";
    if (!c) return @"Deleted";                                   // not there (any more)
    NSMutableArray *others = [NSMutableArray new];
    for (CNLabeledValue<CNPhoneNumber *> *p in c.phoneNumbers) if (!SameNumber(p.value.stringValue, number)) [others addObject:p];
    CNSaveRequest *save = [CNSaveRequest new];
    if (others.count) { c.phoneNumbers = others; [save updateContact:c]; } else [save deleteContact:c];       // other numbers stay
    NSError *error = nil; BOOL ok = [store executeSaveRequest:save error:&error];
    self.peopleOld = YES;
    NSLog(@"[ArcRing] contact deleted: %d (%ld)", ok, (long)error.code);
    return !ok ? @"The SIM phone could not delete this contact." : @"Deleted";
}

// Deleting texts is the job of iOS's own message service (imagent). Offered only when that service really has the call, with
// exactly these arguments (a list of message ids and a request id).
static SEL DeleteSelector(void) { return NSSelectorFromString(@"deleteMessageWithGUIDs:queryID:"); }
- (BOOL)canDelete {
    Protocol *service = objc_getProtocol("IMRemoteDaemonProtocol"); if (!service) return NO;
    struct objc_method_description m = protocol_getMethodDescription(service, DeleteSelector(), YES, YES);
    if (!m.name) m = protocol_getMethodDescription(service, DeleteSelector(), NO, YES);
    if (!m.name || !m.types) return NO;
    NSMethodSignature *s = [NSMethodSignature signatureWithObjCTypes:m.types];
    return s.numberOfArguments == 4 && [s getArgumentTypeAtIndex:2][0] == '@' && [s getArgumentTypeAtIndex:3][0] == '@';
}
// body = ids; optional entries [{id, date}]: a text whose date differs is not the one that is meant (restored inbox) and stays.
- (void)deleteTexts:(NSDictionary *)packet done:(void (^)(NSString *, NSArray *))done {
    NSArray *ids = [packet[@"body"] isKindOfClass:NSString.class] ? [packet[@"body"] componentsSeparatedByString:@","] : @[];
    if (!ids.count || ids.count > 200) { done(@"Nothing to delete.", @[]); return; }
    if (![self canDelete]) { done(@"This SIM phone cannot delete texts.", @[]); return; }
    NSMutableDictionary *dates = [NSMutableDictionary new];
    if ([packet[@"entries"] isKindOfClass:NSArray.class]) for (NSDictionary *e in packet[@"entries"])
        if ([e isKindOfClass:NSDictionary.class] && [e[@"id"] isKindOfClass:NSString.class] && [e[@"date"] isKindOfClass:NSNumber.class]) dates[[e[@"id"] uppercaseString]] = e[@"date"];
    NSMutableDictionary<NSString *, NSNumber *> *rows = [NSMutableDictionary new];                 // id -> row
    for (NSString *one in ids) { NSString *key = Trim(one).uppercaseString; long long row = [self.sim rowForID:key]; if (row > 0) rows[key] = @(row); }
    dispatch_async(self.work, ^{
        NSMutableDictionary<NSString *, NSString *> *guids = [NSMutableDictionary new]; NSMutableArray *gone = [NSMutableArray new];
        sqlite3 *db = [self open:kSMS]; sqlite3_stmt *st = NULL;
        if (!db || sqlite3_prepare_v2(db, BR_SMS_GUID, -1, &st, NULL) != SQLITE_OK) { if (db) sqlite3_close(db); done(@"The SIM phone could not read its texts.", @[]); return; }
        for (NSString *key in rows) {
            sqlite3_reset(st); sqlite3_bind_int64(st, 1, rows[key].longLongValue);
            int rc = sqlite3_step(st);
            if (rc == SQLITE_DONE) { [gone addObject:key]; continue; }                             // deleted there already
            if (rc != SQLITE_ROW) continue;
            NSNumber *date = dates[key]; long long real = br_ms(sqlite3_column_double(st, 1));
            if (date && llabs(date.longLongValue - real) > 2000) continue;
            NSString *guid = Column(st, 0); if (guid.length) guids[key] = guid;
        }
        sqlite3_finalize(st); sqlite3_close(db);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!guids.count) { done(gone.count == ids.count ? @"Deleted" : @"Some texts were not found on the SIM phone.", gone); return; }
            if (self.callsUp) { done(kInCall, gone); return; }
            id daemon = [self.sim messageService];
            if (![daemon methodSignatureForSelector:DeleteSelector()]) { done(@"The SIM phone's Messages service does not answer.", gone); return; }
            @try { ((void (*)(id, SEL, id, id))objc_msgSend)(daemon, DeleteSelector(), guids.allValues, NSUUID.UUID.UUIDString); }
            @catch (NSException *e) { NSLog(@"[ArcRing] delete texts: %@", e.name); done(@"The SIM phone's Messages service refused.", gone); return; }
            NSLog(@"[ArcRing] delete texts: asked for %lu", (unsigned long)guids.count);
            [self checkGone:guids rows:rows gone:gone wanted:ids.count tries:0 done:done];
        });
    });
}
// "Deleted" is only said about texts that are really gone.
- (void)checkGone:(NSDictionary *)guids rows:(NSDictionary *)rows gone:(NSMutableArray *)gone wanted:(NSUInteger)wanted tries:(int)tries done:(void (^)(NSString *, NSArray *))done {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), self.work, ^{
        sqlite3 *db = [self open:kSMS]; sqlite3_stmt *st = NULL;
        NSMutableArray *now = [gone mutableCopy];
        if (db && sqlite3_prepare_v2(db, BR_SMS_GUID, -1, &st, NULL) == SQLITE_OK) for (NSString *key in guids) {
            sqlite3_reset(st); sqlite3_bind_int64(st, 1, [rows[key] longLongValue]);
            if (sqlite3_step(st) == SQLITE_DONE) [now addObject:key];
        }
        sqlite3_finalize(st); if (db) sqlite3_close(db);
        if (now.count < gone.count + guids.count && tries < 7) { [self checkGone:guids rows:rows gone:gone wanted:wanted tries:tries + 1 done:done]; return; }
        done(now.count >= wanted ? @"Deleted" : now.count ? @"Some texts could not be deleted on the SIM phone." : @"The SIM phone did not delete them.", now);
    });
}

#pragma mark status

- (void)everyFiveSeconds { if (self.linked && self.linked()) [self checkStatus]; }
- (void)checkStatus {
    if (self.callsUp || self.statusBusy || (!self.statusWanted && self.now - self.statusAt < 30)) return;
    self.statusBusy = YES; self.statusAt = self.now;
    UIDevice *d = UIDevice.currentDevice; float level = d.batteryLevel;
    BOOL charging = d.batteryState == UIDeviceBatteryStateCharging || d.batteryState == UIDeviceBatteryStateFull;
    dispatch_async(self.work, ^{                                 // asks the radio service: may take a moment
        NSMutableDictionary *s = [NSMutableDictionary new];
        if (level >= 0) s[@"battery"] = @((int)(level * 100 + 0.5f));
        s[@"charging"] = charging ? @YES : @NO;
        s[@"carrier"] = self.network.subscriberCellularProvider.carrierName ?: @"";
        BOOL airplane = [[NSDictionary dictionaryWithContentsOfFile:@"/var/preferences/SystemConfiguration/com.apple.radios.plist"][@"AirplaneMode"] boolValue];
        s[@"airplane"] = airplane ? @YES : @NO;
        void (*strength)(long *, long *, long *) = (void (*)(long *, long *, long *))dlsym(RTLD_DEFAULT, "CTIndicatorsGetSignalStrength");
        long raw = -1, graded = -1, bars = -1;
        if (strength && !airplane) strength(&raw, &graded, &bars);
        if (airplane) s[@"bars"] = @0; else if (bars >= 0 && bars <= 5) s[@"bars"] = @(bars);      // unknown: left out
        NSData *json = [NSJSONSerialization dataWithJSONObject:s options:0 error:NULL];
        NSString *body = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.statusBusy = NO;
            if (!body || self.callsUp || !self.linked || !self.linked()) return;
            BOOL same = [s isEqual:[self statusOf:self.lastStatus]];
            if (same && !self.statusWanted) return;
            self.statusWanted = NO; self.lastStatus = body;
            [self send:@{@"type": @"status", @"id": NSUUID.UUID.UUIDString, @"body": body}];
        });
    });
}
- (NSDictionary *)statusOf:(NSString *)body { NSData *d = [body dataUsingEncoding:NSUTF8StringEncoding]; return d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil; }

#pragma mark find my SIM phone

- (id)volumeControl {
    id c = NSClassFromString(@"AVSystemController"); SEL shared = NSSelectorFromString(@"sharedAVSystemController");
    return [c respondsToSelector:shared] ? ((id (*)(id, SEL))objc_msgSend)(c, shared) : nil;
}
- (void)setMediaVolume:(float)v {
    id c = [self volumeControl]; SEL s = NSSelectorFromString(@"setVolumeTo:forCategory:");
    if ([c respondsToSelector:s]) ((BOOL (*)(id, SEL, float, id))objc_msgSend)(c, s, v, @"Audio/Video");
}
// Music volume only; the ringer is never touched. The old value is on disk, so it comes back even if this app stops half-way.
- (void)raiseVolume {
    id c = [self volumeControl]; SEL s = NSSelectorFromString(@"getVolume:forCategory:"); float v = -1;
    if (![c respondsToSelector:s] || !((BOOL (*)(id, SEL, float *, id))objc_msgSend)(c, s, &v, @"Audio/Video") || v < 0) return;
    NSUserDefaults *store = [NSUserDefaults standardUserDefaults];
    if (![store objectForKey:@"volumeBeforeFind"]) { [store setFloat:v forKey:@"volumeBeforeFind"]; [store synchronize]; }
    [self setMediaVolume:1];
}
- (void)restoreVolume {
    NSUserDefaults *store = [NSUserDefaults standardUserDefaults];
    if (![store objectForKey:@"volumeBeforeFind"]) return;
    [self setMediaVolume:[store floatForKey:@"volumeBeforeFind"]];
    [store removeObjectForKey:@"volumeBeforeFind"];
}
- (void)findStatus:(NSString *)body on:(BOOL)on id:(NSString *)ident { [self send:@{@"type": @"find_status", @"id": ident, @"body": body, @"on": on ? @YES : @NO}]; }

- (void)startFind:(NSString *)ident {
    if (self.callsUp) { [self findStatus:kInCall on:NO id:ident]; return; }
    if (self.tone) { [self findStatus:@"Playing" on:YES id:ident]; return; }
    const uint32_t samples = 44100;                              // one second, repeated; stereo 44.1 kHz so it can never look like call audio to the tap
    NSMutableData *wav = [NSMutableData new]; uint32_t u; uint16_t w;
    [wav appendBytes:"RIFF" length:4]; u = 36 + samples * 4; [wav appendBytes:&u length:4]; [wav appendBytes:"WAVEfmt " length:8];
    u = 16; [wav appendBytes:&u length:4]; w = 1; [wav appendBytes:&w length:2]; w = 2; [wav appendBytes:&w length:2];
    u = 44100; [wav appendBytes:&u length:4]; u = 176400; [wav appendBytes:&u length:4]; w = 4; [wav appendBytes:&w length:2]; w = 16; [wav appendBytes:&w length:2];
    [wav appendBytes:"data" length:4]; u = samples * 4; [wav appendBytes:&u length:4];
    for (uint32_t i = 0; i < samples; i++) { int16_t v = br_tone(i), both[2] = { v, v }; [wav appendBytes:both length:4]; }
    AVAudioSession *session = [AVAudioSession sharedInstance];   // "playback" sounds with the mute switch on as well
    [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:NULL];
    [session setActive:YES error:NULL];
    AVAudioPlayer *tone = [[AVAudioPlayer alloc] initWithData:wav error:NULL];
    tone.numberOfLoops = 14; tone.volume = 1;                    // 15 s, even if the timer below never comes
    [self raiseVolume];
    if (![tone play]) { [self restoreVolume]; [self findStatus:@"The SIM phone could not play the sound." on:NO id:ident]; return; }
    self.tone = tone; self.findID = ident; [self watchDisplay];
    [self findStatus:@"Playing" on:YES id:ident];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (self.tone == tone) [self stopFind:@"Stopped"]; });
}
- (void)stopFind:(NSString *)why {
    if (!self.tone) return;
    [self.tone stop]; self.tone = nil;
    [self restoreVolume];
    if (self.displayToken != -1) { notify_cancel(self.displayToken); self.displayToken = -1; }
    NSString *ident = self.findID; self.findID = nil;
    if (ident) [self findStatus:why on:NO id:ident];
}
- (void)touched { [self stopFind:@"Found: somebody touched the SIM phone"]; }
// Somebody picked it up and pressed a button: the display goes on. A public system message, nothing is hooked.
- (void)watchDisplay {
    uint64_t on = 1; int token = -1; __weak typeof(self) weakSelf = self;
    if (notify_register_dispatch("com.apple.iokit.hid.displayStatus", &token, dispatch_get_main_queue(), ^(int t) {
        uint64_t lit = 0; notify_get_state(t, &lit);
        if (!lit) weakSelf.displayWasOff = YES; else if (weakSelf.displayWasOff) [weakSelf touched];
    }) != NOTIFY_STATUS_OK) return;
    self.displayToken = token; notify_get_state(token, &on); self.displayWasOff = on == 0;
}

#pragma mark carrier codes

- (void *)ussdFunction:(const char *)name { return dlsym(RTLD_DEFAULT, name); }
- (NSString *)ussdName:(const char *)name { CFStringRef *p = (CFStringRef *)dlsym(RTLD_DEFAULT, name); return p && *p ? (__bridge NSString *)*p : nil; }

static void CarrierEvent(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *event = [(__bridge NSString *)name copy]; NSDictionary *data = [(__bridge NSDictionary *)info copy];
    SIMData *me = (__bridge SIMData *)observer;                  // lives as long as the app
    dispatch_async(dispatch_get_main_queue(), ^{ [me carrierEvent:event data:data]; });
}
- (void)listenToCarrier {
    static BOOL listening; if (listening) return; listening = YES;
    CFNotificationCenterRef (*center)(void) = (CFNotificationCenterRef (*)(void))dlsym(RTLD_DEFAULT, "CTTelephonyCenterGetDefault");
    void (*add)(CFNotificationCenterRef, const void *, CFNotificationCallback, CFStringRef, const void *, CFNotificationSuspensionBehavior) =
        (void (*)(CFNotificationCenterRef, const void *, CFNotificationCallback, CFStringRef, const void *, CFNotificationSuspensionBehavior))dlsym(RTLD_DEFAULT, "CTTelephonyCenterAddObserver");
    if (!center || !add) return;
    const char *names[] = { "kCTUSSDSessionStringNotification", "kCTUSSDSessionErrorNotification", "kCTUSSDSessionTerminatedNotification", "kCTUSSDSessionEndNotification" };
    for (int i = 0; i < 4; i++) { NSString *n = [self ussdName:names[i]]; if (n) add(center(), (__bridge const void *)self, CarrierEvent, (__bridge CFStringRef)n, NULL, CFNotificationSuspensionBehaviorDeliverImmediately); }
}
- (void)codeReply:(NSString *)body more:(BOOL)more failed:(BOOL)failed {
    NSString *ident = self.ussdID; if (!ident) return;
    self.ussdRound++;
    if (!more) self.ussdID = nil;
    [self send:@{@"type": @"ussd_reply", @"id": ident, @"body": body, @"more": more ? @YES : @NO, @"failed": failed ? @YES : @NO}];
}
- (void)waitForCarrier:(int)seconds {
    int round = ++self.ussdRound;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.ussdID && self.ussdRound == round) [self codeReply:@"No answer came back. Look at the SIM phone's screen before you try again: the code may have worked." more:NO failed:YES];
    });
}
- (void)startCode:(NSDictionary *)packet {
    NSString *ident = packet[@"id"], *body = [packet[@"body"] isKindOfClass:NSString.class] ? packet[@"body"] : @"";
    void (^refuse)(NSString *) = ^(NSString *why) { [self send:@{@"type": @"ussd_reply", @"id": ident, @"body": why, @"more": @NO, @"failed": @YES}]; };
    if ([self.ussdID isEqual:ident]) return;                     // asked again, still running
    // A code can cost money: each id is used once, also after a restart of this app.
    NSUserDefaults *store = [NSUserDefaults standardUserDefaults];
    NSMutableArray *used = [[store arrayForKey:@"usedCodes"] mutableCopy] ?: [NSMutableArray new];
    if ([used containsObject:ident]) { refuse(@"This code was already sent once. It is not sent again by itself."); return; }
    if (self.callsUp) { refuse(kInCall); return; }
    if (self.ussdID) { refuse(@"Another code is still running."); return; }
    char code[64]; int n = body.length <= 64 ? br_carrier_code(Units(body).bytes, (int)body.length, code) : 0;
    if (n < 0) { refuse(@"PIN and PUK codes only work on the SIM phone itself: a typing error could lock the SIM card."); return; }
    if (!n) { refuse(@"This is not a carrier code. It starts with * or # and ends with #."); return; }
    [used addObject:ident]; while (used.count > 50) [used removeObjectAtIndex:0];
    [store setObject:used forKey:@"usedCodes"]; [store synchronize];
    [self listenToCarrier];
    self.ussdID = ident;
    [self waitForCarrier:60];
    NSLog(@"[ArcRing] carrier code: sending");
    if (![self.sim dialCode:@(code)]) [self codeReply:@"The SIM phone could not send this code." more:NO failed:YES];
}
- (void)answerCode:(NSDictionary *)packet {
    NSString *text = [packet[@"body"] isKindOfClass:NSString.class] ? packet[@"body"] : @"";
    int (*answer)(CFStringRef) = (int (*)(CFStringRef))[self ussdFunction:"CTUSSDSessionSendResponse"];
    if (!self.ussdID || !answer || !text.length || text.length > 160) return;
    static NSString *last; if ([last isEqual:packet[@"id"]] && ![last isEqual:self.ussdID]) return;       // a repeated packet
    last = [packet[@"id"] copy];
    [self waitForCarrier:60];
    answer((__bridge CFStringRef)text);
}
- (void)cancelCode {
    if (!self.ussdID) return;
    self.ussdID = nil; self.ussdRound++;
    void (*cancel)(void) = (void (*)(void))[self ussdFunction:"CTUSSDSessionCancel"];
    if (cancel) cancel();
}
- (void)carrierEvent:(NSString *)event data:(NSDictionary *)data {
    if (!self.ussdID) return;                                    // not started from the main iPhone: none of our business
    NSString *(^value)(const char *) = ^NSString *(const char *key) { NSString *k = [self ussdName:key]; id v = k ? data[k] : nil; return [v isKindOfClass:NSString.class] ? v : nil; };
    if ([event isEqual:[self ussdName:"kCTUSSDSessionStringNotification"]]) {
        NSString *out = [self ussdName:"kCTUSSDSessionStringIsOutgoing"], *ask = [self ussdName:"kCTUSSDSessionResponseRequested"];
        if (out && [data[out] respondsToSelector:@selector(boolValue)] && [data[out] boolValue]) return;
        NSString *text = value("kCTUSSDSessionString"); if (!text.length) return;
        BOOL more = ask && [data[ask] respondsToSelector:@selector(boolValue)] && [data[ask] boolValue];
        [self codeReply:text.length > 2000 ? [text substringToIndex:2000] : text more:more failed:NO];
    } else if ([event isEqual:[self ussdName:"kCTUSSDSessionErrorNotification"]]) {
        [self codeReply:value("kCTUSSDSessionErrorString") ?: @"The network refused this code." more:NO failed:YES];
    } else {                                                     // ended: its last text may still be on the way
        int round = self.ussdRound;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (self.ussdID && self.ussdRound == round) [self codeReply:@"The network ended the session." more:NO failed:NO]; });
    }
}
@end
