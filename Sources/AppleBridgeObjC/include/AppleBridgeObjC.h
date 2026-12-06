#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Swift can't catch an Objective-C exception, so every call that may raise one runs inside this.
// Returns the exception's name, or nil when the block returned normally.
NSString *_Nullable ABCatchException(NS_NOESCAPE void (^block)(void));

// The integer value of `key` on `object`, or nil when the object doesn't respond to it. Never raises.
NSNumber *_Nullable ABIntegerValue(id object, NSString *key);

extern NSErrorDomain const ABReminderKitErrorDomain;
// The detail of an error: a missing selector, an exception's name or a framework error's domain and code.
extern NSString *const ABReminderKitDetailKey;

typedef NS_ERROR_ENUM(ABReminderKitErrorDomain, ABReminderKitError) {
    ABReminderKitErrorUnsupported = 1,
    ABReminderKitErrorNotFound = 2,
    ABReminderKitErrorListChanged = 3,
    ABReminderKitErrorShared = 4,
    ABReminderKitErrorSharingUnknown = 5,
    ABReminderKitErrorNestedSubtask = 6,
    ABReminderKitErrorParentNotFound = 7,
    ABReminderKitErrorParentInAnotherList = 8,
    ABReminderKitErrorSectionAmbiguous = 9,
    ABReminderKitErrorFailed = 10,
    ABReminderKitErrorException = 11,
    ABReminderKitErrorSectionOnSubtask = 12,
};

// Whether a change that writes a section leaves the reminder a subtask, which has no section of its own.
BOOL ABSectionLeftOnSubtask(BOOL changesParent, BOOL setsParent, BOOL isSubtask);

typedef NS_ENUM(NSInteger, ABSharing) {
    ABSharingUnknown = 0,
    ABSharingNotShared = 1,
    ABSharingShared = 2,
};

@interface ABReminderKitChange : NSObject
@property (nonatomic, copy) NSString *reminderID;
// The reminder's list as the database named it; the fetched reminder must be in it.
@property (nonatomic, copy) NSString *expectedList;
@property (nonatomic, copy) NSArray<NSString *> *addTags;
@property (nonatomic, copy) NSArray<NSString *> *removeTags;
@property (nonatomic, copy, nullable) NSNumber *flagged;
@property (nonatomic) BOOL changesParent;
// With `changesParent`, nil moves the reminder to the top level of its list.
@property (nonatomic, copy, nullable) NSString *parent;
@property (nonatomic) BOOL changesSection;
// With `changesSection`, nil takes the reminder out of its section.
@property (nonatomic, copy, nullable) NSString *sectionName;
// The list's section identifiers in the order the database records them.
@property (nonatomic, copy) NSArray<NSString *> *sectionOrder;
@end

@interface ABReminderKit : NSObject
// Every selector `action` calls that this macOS lacks: `base`, `tags`, `flag`, `subtasks`, `sections` or `restore`.
+ (NSArray<NSString *> *)missingSelectorsForAction:(NSString *)action;
// Every selector `action` calls, as "Class -selector" or "Class +selector", whether or not this macOS has it.
+ (NSArray<NSString *> *)requiredSelectorsForAction:(NSString *)action;
- (ABSharing)sharingOfList:(NSString *)listID;
- (BOOL)applyChange:(ABReminderKitChange *)change error:(NSError **)error;
- (BOOL)restoreReminder:(NSString *)reminderID intoList:(NSString *)listID error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
