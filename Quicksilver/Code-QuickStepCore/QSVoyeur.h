#import <Foundation/Foundation.h>

#include <sys/event.h>

/// Events a watched path can be subscribed to. The values match the kqueue `NOTE_*` bits.
typedef NS_OPTIONS(uint32_t, QSVoyeurEvent) {
	QSVoyeurEventRename = NOTE_RENAME,
	QSVoyeurEventWrite = NOTE_WRITE,
	QSVoyeurEventDelete = NOTE_DELETE,
	QSVoyeurEventAttributeChange = NOTE_ATTRIB,
	QSVoyeurEventAll = QSVoyeurEventRename | QSVoyeurEventWrite | QSVoyeurEventDelete | QSVoyeurEventAttributeChange,
};

/// Posted on the workspace notification center, with the watched path as the object.
/// The object is the very string that was passed to -addPath:, so it can be used as the `object:` of an observer.
extern NSString *const QSVoyeurRenameNotification;
extern NSString *const QSVoyeurWriteNotification;
extern NSString *const QSVoyeurDeleteNotification;
extern NSString *const QSVoyeurAttributeChangeNotification;

/// Watches files and folders for changes, without keeping a file descriptor open for each one.
/// A path does not have to exist to be watched, and stays watched if it is deleted and recreated.
@interface QSVoyeur : NSObject

+ (id)sharedInstance;

/// Watches `path` for all events. Does nothing if the path is already watched.
- (void)addPath:(NSString *)path;
/// Watches `path` for `events`. Does nothing, not even change the events, if the path is already watched.
- (void)addPath:(NSString *)path notifyingAbout:(QSVoyeurEvent)events;
/// Bulk mutations preserve first-registration masks and NSString notification identity.
- (NSProgress *)addPaths:(NSArray<NSString *> *)paths notifyingAbout:(QSVoyeurEvent)events coverage:(void (^)(BOOL covered))completion;
- (void)removePaths:(NSArray<NSString *> *)paths;
- (void)removePath:(NSString *)path;
/// Recursive structural/visibility events. Each returned token owns only this subscription.
- (NSProgress *)subscribeToPath:(NSString *)path handler:(void (^)(NSString *path, uint32_t flags))handler coverage:(void (^)(BOOL covered))completion;
- (void)removeAllPaths;
- (NSUInteger)numberOfWatchedPaths;
/// YES while the file system watcher could not start, so watched paths may be missing notifications.
/// Code that skips work because a path is watched should not skip it while this is YES.
- (BOOL)isDegraded;

@end
