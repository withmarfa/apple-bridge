#import "AppleBridgeObjC.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

NSErrorDomain const ABReminderKitErrorDomain = @"so.marfa.apple-bridge.reminderkit";
NSString *const ABReminderKitDetailKey = @"ABReminderKitDetail";

NSString *ABCatchException(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        return exception.name ?: @"NSException";
    } @catch (id other) {
        return @"unknown exception";
    }
}

BOOL ABSectionLeftOnSubtask(BOOL changesParent, BOOL setsParent, BOOL isSubtask) {
    return changesParent ? setsParent : isSubtask;
}

NSNumber *ABIntegerValue(id object, NSString *key) {
    if (!object || ![object respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try {
        id value = [object valueForKey:key];
        return [value isKindOfClass:[NSNumber class]] ? value : nil;
    } @catch (NSException *exception) {
        return nil;
    }
}

// The ReminderKit methods the writer calls, declared so the compiler knows their types. Every one is probed
// with respondsToSelector: before an action that calls it runs.
@interface NSObject (ABReminderKit)
+ (id)objectIDWithURL:(NSURL *)url;
- (NSUUID *)uuid;
- (id)remObjectID;
- (id)list;
- (id)storage;
- (id)initWithStore:(id)store;
- (id)fetchReminderWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchReminderIncludingMarkedForDeleteWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchListWithObjectID:(id)objectID error:(NSError **)error;
- (NSArray *)fetchListSectionsWithListObjectID:(id)objectID error:(NSError **)error;
- (NSArray *)fetchRemindersWithError:(NSError **)error;
- (id)updateReminder:(id)reminder;
- (id)updateList:(id)list;
- (id)addListSectionWithDisplayName:(NSString *)name toListSectionContextChangeItem:(id)context;
- (BOOL)saveSynchronouslyWithError:(NSError **)error;
- (id)hashtagContext;
- (id)flaggedContext;
- (id)subtaskContext;
- (id)sectionsContextChangeItem;
- (NSArray *)hashtags;
- (id)addHashtagWithType:(NSInteger)type name:(NSString *)name;
- (void)removeHashtag:(id)hashtag;
- (void)addReminderChangeItem:(id)changeItem;
- (void)undeleteRemindersWithoutUndoWithIDs:(NSArray *)ids;
- (BOOL)isSubtask;
- (BOOL)isShared;
- (NSInteger)sharingStatus;
- (NSArray *)sharees;
- (id)parentReminderID;
- (NSString *)displayName;
- (NSString *)name;
- (void)setUnsavedSectionIDsOrdering:(NSArray *)ordering;
- (void)setShouldUpdateSectionsOrdering:(BOOL)update;
- (void)setUnsavedMembershipsOfRemindersInSections:(id)memberships;
- (id)initWithMemberIdentifier:(NSUUID *)member
               groupIdentifier:(NSUUID *)group
                    isObsolete:(BOOL)obsolete
                    modifiedOn:(NSDate *)date;
- (id)initWithMemberships:(NSArray *)memberships;
@end

@implementation ABReminderKitChange
- (instancetype)init {
    if ((self = [super init])) {
        _reminderID = @"";
        _expectedList = @"";
        _addTags = @[];
        _removeTags = @[];
        _sectionOrder = @[];
    }
    return self;
}
@end

// Each entry: class, "+" or "-", selector. A change item forwards what it doesn't implement to its storage, so a
// forwarded selector is asked of the storage class.
static NSDictionary<NSString *, NSArray<NSArray<NSString *> *> *> *requirements(void) {
    static NSDictionary *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"base": @[
                @[@"REMStore", @"-", @"fetchReminderWithObjectID:error:"],
                @[@"REMStore", @"-", @"fetchListWithObjectID:error:"],
                @[@"REMObjectID", @"+", @"objectIDWithURL:"],
                @[@"REMObjectID", @"-", @"uuid"],
                @[@"REMSaveRequest", @"-", @"initWithStore:"],
                @[@"REMSaveRequest", @"-", @"updateReminder:"],
                @[@"REMSaveRequest", @"-", @"updateList:"],
                @[@"REMSaveRequest", @"-", @"saveSynchronouslyWithError:"],
                @[@"REMReminder", @"-", @"list"],
                @[@"REMReminder", @"-", @"remObjectID"],
                @[@"REMList", @"-", @"isShared"],
                @[@"REMList", @"-", @"remObjectID"],
                @[@"REMList", @"-", @"storage"],
                @[@"REMListStorage", @"-", @"sharingStatus"],
                @[@"REMListStorage", @"-", @"sharees"],
                @[@"REMReminderStorage", @"-", @"remObjectID"],
            ],
            @"tags": @[
                @[@"REMReminderChangeItem", @"-", @"hashtagContext"],
                @[@"REMReminderHashtagContextChangeItem", @"-", @"hashtags"],
                @[@"REMReminderHashtagContextChangeItem", @"-", @"addHashtagWithType:name:"],
                @[@"REMReminderHashtagContextChangeItem", @"-", @"removeHashtag:"],
                @[@"REMHashtag", @"-", @"name"],
            ],
            @"flag": @[
                @[@"REMReminderChangeItem", @"-", @"flaggedContext"],
                @[@"REMReminderFlaggedContextChangeItem", @"-", @"setFlagged:"],
            ],
            @"subtasks": @[
                @[@"REMReminder", @"-", @"isSubtask"],
                @[@"REMReminder", @"-", @"storage"],
                @[@"REMReminder", @"-", @"subtaskContext"],
                @[@"REMReminderStorage", @"-", @"parentReminderID"],
                @[@"REMReminderSubtaskContext", @"-", @"fetchRemindersWithError:"],
                @[@"REMReminderChangeItem", @"-", @"subtaskContext"],
                @[@"REMReminderSubtaskContextChangeItem", @"-", @"addReminderChangeItem:"],
                @[@"REMListChangeItem", @"-", @"addReminderChangeItem:"],
            ],
            @"sections": @[
                @[@"REMReminder", @"-", @"isSubtask"],
                @[@"REMStore", @"-", @"fetchListSectionsWithListObjectID:error:"],
                @[@"REMBaseSection", @"-", @"remObjectID"],
                @[@"REMBaseSectionStorage", @"-", @"displayName"],
                @[@"REMBaseSectionStorage", @"-", @"remObjectID"],
                @[@"REMListChangeItem", @"-", @"sectionsContextChangeItem"],
                @[@"REMSaveRequest", @"-", @"addListSectionWithDisplayName:toListSectionContextChangeItem:"],
                @[@"REMListSectionContextChangeItem", @"-", @"setUnsavedMembershipsOfRemindersInSections:"],
                @[@"REMListSectionContextChangeItem", @"-", @"setUnsavedSectionIDsOrdering:"],
                @[@"REMListSectionContextChangeItem", @"-", @"setShouldUpdateSectionsOrdering:"],
                @[@"REMMembership", @"-", @"initWithMemberIdentifier:groupIdentifier:isObsolete:modifiedOn:"],
                @[@"REMMemberships", @"-", @"initWithMemberships:"],
            ],
            @"restore": @[
                @[@"REMStore", @"-", @"fetchReminderIncludingMarkedForDeleteWithObjectID:error:"],
                @[@"REMListChangeItem", @"-", @"undeleteRemindersWithoutUndoWithIDs:"],
            ],
        };
    });
    return table;
}

static BOOL loadFramework(void) {
    static BOOL loaded;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        loaded = dlopen("/System/Library/PrivateFrameworks/ReminderKit.framework/ReminderKit", RTLD_NOW) != NULL;
    });
    return loaded;
}

static NSError *failure(ABReminderKitError code, NSString *detail) {
    return [NSError errorWithDomain:ABReminderKitErrorDomain
                               code:code
                           userInfo:detail ? @{ABReminderKitDetailKey: detail} : @{}];
}

static NSError *frameworkFailure(NSError *error) {
    NSString *detail = error ? [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code] : @"no error";
    return failure(ABReminderKitErrorFailed, detail);
}

static id objectID(NSString *entity, NSString *uuid) {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"x-apple-reminderkit://%@/%@", entity, uuid]];
    return url ? [NSClassFromString(@"REMObjectID") objectIDWithURL:url] : nil;
}

static NSString *uuidOf(id object) {
    id oid = [object respondsToSelector:@selector(remObjectID)] ? [object remObjectID] : object;
    if (![oid respondsToSelector:@selector(uuid)]) return @"";
    return [[oid uuid] UUIDString].uppercaseString ?: @"";
}

static ABSharing sharingOf(id list) {
    if (!list) return ABSharingUnknown;
    if (![list respondsToSelector:@selector(isShared)] || ![list respondsToSelector:@selector(storage)])
        return ABSharingUnknown;
    if ([list isShared]) return ABSharingShared;
    id storage = [list storage];
    if (![storage respondsToSelector:@selector(sharingStatus)] || ![storage respondsToSelector:@selector(sharees)])
        return ABSharingUnknown;
    if ([storage sharingStatus] != 0) return ABSharingShared;
    if ([[storage sharees] count] > 0) return ABSharingShared;
    return ABSharingNotShared;
}

static NSString *sectionName(id section) {
    id name = nil;
    @try {
        name = [section displayName];
    } @catch (NSException *exception) {
        return nil;
    }
    if ([name isKindOfClass:[NSAttributedString class]]) name = [name string];
    return [name isKindOfClass:[NSString class]] ? name : nil;
}

@implementation ABReminderKit {
    id _store;
}

+ (NSArray<NSString *> *)missingSelectorsForAction:(NSString *)action {
    if (!loadFramework()) return @[@"ReminderKit.framework"];
    if (!requirements()[action]) return @[action];
    NSMutableArray *missing = [NSMutableArray array];
    NSArray *entries = [action isEqualToString:@"base"]
        ? requirements()[@"base"]
        : [requirements()[@"base"] arrayByAddingObjectsFromArray:requirements()[action]];
    for (NSArray<NSString *> *entry in entries) {
        Class cls = NSClassFromString(entry[0]);
        SEL selector = NSSelectorFromString(entry[2]);
        BOOL present = cls && ([entry[1] isEqualToString:@"+"] ? [cls respondsToSelector:selector]
                                                                : [cls instancesRespondToSelector:selector]);
        if (!present) [missing addObject:[NSString stringWithFormat:@"%@ %@%@", entry[0], entry[1], entry[2]]];
    }
    return missing;
}

+ (NSArray<NSString *> *)requiredSelectorsForAction:(NSString *)action {
    NSMutableArray *selectors = [NSMutableArray array];
    for (NSArray<NSString *> *entry in requirements()[action] ?: @[]) {
        [selectors addObject:[NSString stringWithFormat:@"%@ %@%@", entry[0], entry[1], entry[2]]];
    }
    return selectors;
}

- (instancetype)init {
    if ((self = [super init])) {
        if (loadFramework()) _store = [NSClassFromString(@"REMStore") new];
    }
    return self;
}

- (id)fetchList:(NSString *)listID {
    NSError *error = nil;
    return [_store fetchListWithObjectID:objectID(@"REMCDList", listID) error:&error];
}

- (ABSharing)sharingOfList:(NSString *)listID {
    if (!_store || [ABReminderKit missingSelectorsForAction:@"base"].count > 0) return ABSharingUnknown;
    __block ABSharing sharing = ABSharingUnknown;
    NSString *raised = ABCatchException(^{
        sharing = sharingOf([self fetchList:listID]);
    });
    return raised ? ABSharingUnknown : sharing;
}

- (NSError *)checkList:(id)list expected:(NSString *)listID {
    if (!list) return failure(ABReminderKitErrorListChanged, nil);
    if (![uuidOf(list) isEqualToString:listID.uppercaseString]) return failure(ABReminderKitErrorListChanged, nil);
    switch (sharingOf(list)) {
    case ABSharingNotShared: return nil;
    case ABSharingShared: return failure(ABReminderKitErrorShared, nil);
    case ABSharingUnknown: break;
    }
    return failure(ABReminderKitErrorSharingUnknown, nil);
}

- (BOOL)applyChange:(ABReminderKitChange *)change error:(NSError **)error {
    NSMutableArray *actions = [NSMutableArray array];
    if (change.addTags.count + change.removeTags.count > 0) [actions addObject:@"tags"];
    if (change.flagged) [actions addObject:@"flag"];
    if (change.changesParent) [actions addObject:@"subtasks"];
    if (change.changesSection) [actions addObject:@"sections"];
    for (NSString *action in actions) {
        NSArray *missing = [ABReminderKit missingSelectorsForAction:action];
        if (missing.count > 0) {
            if (error) *error = failure(ABReminderKitErrorUnsupported, [missing componentsJoinedByString:@", "]);
            return NO;
        }
    }
    if (!_store) {
        if (error) *error = failure(ABReminderKitErrorUnsupported, @"REMStore");
        return NO;
    }
    __block NSError *result = nil;
    NSString *raised = ABCatchException(^{
        result = [self performChange:change];
    });
    if (raised) result = failure(ABReminderKitErrorException, raised);
    if (result && error) *error = result;
    return result == nil;
}

- (NSError *)performChange:(ABReminderKitChange *)change {
    NSError *error = nil;
    id reminder = [_store fetchReminderWithObjectID:objectID(@"REMCDReminder", change.reminderID) error:&error];
    if (!reminder) return failure(ABReminderKitErrorNotFound, nil);
    id list = [reminder list];
    NSError *listProblem = [self checkList:list expected:change.expectedList];
    if (listProblem) return listProblem;

    id save = [[NSClassFromString(@"REMSaveRequest") alloc] initWithStore:_store];
    id item = [save updateReminder:reminder];
    id listItem = nil;

    if (change.addTags.count + change.removeTags.count > 0) {
        id context = [item hashtagContext];
        NSMutableSet *held = [NSMutableSet set];
        for (id tag in [[context hashtags] copy]) {
            NSString *name = [tag name];
            if (![name isKindOfClass:[NSString class]]) continue;
            BOOL removing = NO;
            for (NSString *removed in change.removeTags) {
                if ([name caseInsensitiveCompare:removed] == NSOrderedSame) removing = YES;
            }
            if (removing) {
                [context removeHashtag:tag];
            } else {
                [held addObject:name.lowercaseString];
            }
        }
        for (NSString *name in change.addTags) {
            if ([held containsObject:name.lowercaseString]) continue;
            // Type 0 is what Reminders itself writes on macOS 27.0.1.
            if (![context addHashtagWithType:0 name:name]) return failure(ABReminderKitErrorFailed, @"a tag");
            [held addObject:name.lowercaseString];
        }
    }

    if (change.flagged) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            [item flaggedContext], NSSelectorFromString(@"setFlagged:"), change.flagged.boolValue ? 1 : 0);
    }

    if (change.changesParent) {
        if (change.parent) {
            if ([change.parent caseInsensitiveCompare:change.reminderID] == NSOrderedSame)
                return failure(ABReminderKitErrorNestedSubtask, nil);
            id parent = [_store fetchReminderWithObjectID:objectID(@"REMCDReminder", change.parent) error:&error];
            if (!parent) return failure(ABReminderKitErrorParentNotFound, nil);
            if (![uuidOf([parent list]) isEqualToString:uuidOf(list)])
                return failure(ABReminderKitErrorParentInAnotherList, nil);
            if ([parent isSubtask] || [[parent storage] parentReminderID])
                return failure(ABReminderKitErrorNestedSubtask, nil);
            NSArray *subtasks = [[reminder subtaskContext] fetchRemindersWithError:&error];
            if (!subtasks) return frameworkFailure(error);
            if (subtasks.count > 0) return failure(ABReminderKitErrorNestedSubtask, nil);
            [[[save updateReminder:parent] subtaskContext] addReminderChangeItem:item];
        } else {
            // removeFromParentReminder on its own deletes the reminder on macOS 27.0.1, so the reminder is added
            // to its list instead, which takes it out of its parent.
            listItem = listItem ?: [save updateList:list];
            [listItem addReminderChangeItem:item];
        }
    }

    if (change.changesSection) {
        if (ABSectionLeftOnSubtask(change.changesParent, change.parent != nil, [reminder isSubtask]))
            return failure(ABReminderKitErrorSectionOnSubtask, nil);
        listItem = listItem ?: [save updateList:list];
        id context = [listItem sectionsContextChangeItem];
        NSUUID *group = nil;
        if (change.sectionName) {
            NSArray *sections = [_store fetchListSectionsWithListObjectID:[list remObjectID] error:&error];
            if (!sections) return frameworkFailure(error);
            NSMutableArray *exact = [NSMutableArray array];
            NSMutableArray *folded = [NSMutableArray array];
            for (id section in sections) {
                NSString *name = sectionName(section);
                if (!name) continue;
                if ([name isEqualToString:change.sectionName]) [exact addObject:section];
                if ([name caseInsensitiveCompare:change.sectionName] == NSOrderedSame) [folded addObject:section];
            }
            NSArray *matches = exact.count > 0 ? exact : folded;
            if (matches.count > 1) return failure(ABReminderKitErrorSectionAmbiguous, nil);
            if (matches.count == 1) {
                group = [[matches.firstObject remObjectID] uuid];
            } else {
                id added = [save addListSectionWithDisplayName:change.sectionName toListSectionContextChangeItem:context];
                if (!added) return failure(ABReminderKitErrorFailed, @"a section");
                // A partial order replaces the whole stored order, so every existing section is named.
                NSMutableArray *ordering = [NSMutableArray array];
                NSMutableSet *named = [NSMutableSet set];
                NSMutableDictionary *byID = [NSMutableDictionary dictionary];
                for (id section in sections) byID[uuidOf(section)] = [section remObjectID];
                for (NSString *identifier in change.sectionOrder) {
                    id oid = byID[identifier.uppercaseString];
                    if (oid && ![named containsObject:identifier.uppercaseString]) {
                        [ordering addObject:oid];
                        [named addObject:identifier.uppercaseString];
                    }
                }
                for (id section in sections) {
                    if ([named containsObject:uuidOf(section)]) continue;
                    [ordering addObject:[section remObjectID]];
                    [named addObject:uuidOf(section)];
                }
                [ordering addObject:[added remObjectID]];
                [context setUnsavedSectionIDsOrdering:ordering];
                [context setShouldUpdateSectionsOrdering:YES];
                group = [[added remObjectID] uuid];
            }
        }
        id membership = [[NSClassFromString(@"REMMembership") alloc] initWithMemberIdentifier:[[item remObjectID] uuid]
                                                                              groupIdentifier:group
                                                                                   isObsolete:NO
                                                                                   modifiedOn:[NSDate date]];
        id memberships = [[NSClassFromString(@"REMMemberships") alloc] initWithMemberships:@[membership]];
        [context setUnsavedMembershipsOfRemindersInSections:memberships];
    }

    if (![save saveSynchronouslyWithError:&error]) return frameworkFailure(error);
    return nil;
}

- (BOOL)restoreReminder:(NSString *)reminderID intoList:(NSString *)listID error:(NSError **)error {
    NSArray *missing = [ABReminderKit missingSelectorsForAction:@"restore"];
    if (missing.count > 0 || !_store) {
        if (error) *error = failure(ABReminderKitErrorUnsupported, [missing componentsJoinedByString:@", "]);
        return NO;
    }
    __block NSError *result = nil;
    NSString *raised = ABCatchException(^{
        NSError *inner = nil;
        id oid = objectID(@"REMCDReminder", reminderID);
        id deleted = [self->_store fetchReminderIncludingMarkedForDeleteWithObjectID:oid error:&inner];
        if (!deleted) {
            result = failure(ABReminderKitErrorNotFound, nil);
            return;
        }
        id former = [deleted list];
        if (former && sharingOf(former) != ABSharingNotShared) {
            result = failure(sharingOf(former) == ABSharingShared ? ABReminderKitErrorShared
                                                                  : ABReminderKitErrorSharingUnknown,
                nil);
            return;
        }
        id list = [self fetchList:listID];
        result = [self checkList:list expected:listID];
        if (result) return;
        id save = [[NSClassFromString(@"REMSaveRequest") alloc] initWithStore:self->_store];
        [[save updateList:list] undeleteRemindersWithoutUndoWithIDs:@[oid]];
        if (![save saveSynchronouslyWithError:&inner]) result = frameworkFailure(inner);
    });
    if (raised) result = failure(ABReminderKitErrorException, raised);
    if (result && error) *error = result;
    return result == nil;
}

@end
