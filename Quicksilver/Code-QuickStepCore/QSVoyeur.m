#include <Cocoa/Cocoa.h>

#import "QSVoyeur.h"
#import <QSCore/QSCore-Swift.h>

NSString *const QSVoyeurRenameNotification = @"QSVoyeurRenameNotification";
NSString *const QSVoyeurWriteNotification = @"QSVoyeurWriteNotification";
NSString *const QSVoyeurDeleteNotification = @"QSVoyeurDeleteNotification";
NSString *const QSVoyeurAttributeChangeNotification = @"QSVoyeurAttributeChangeNotification";

id QSVoy;

@interface QSVoyeur () <QSFileWatcherDelegate>
@property (nonatomic, strong) QSFileWatcher *watcher;
/// Maps each watched path to the exact string object the caller registered.
/// Observers are matched by object identity, so that object is the one that must be posted.
/// Guarded by @synchronized on the dictionary itself.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *registeredPaths;
@end

@implementation QSVoyeur

+ (id)sharedInstance {
	@synchronized(self) {
		if (!QSVoy)
			QSVoy = [[[self class] allocWithZone:nil] init];
	}
	return QSVoy;
}

- (id)init {
	self = [super init];
	if (self != nil) {
		_registeredPaths = [NSMutableDictionary dictionary];
		// Observers rescan catalogs synchronously, so notify them off the main thread
		dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
		_watcher = [[QSFileWatcher alloc] initWithDeliveryQueue:dispatch_queue_create("com.blacktree.Quicksilver.voyeur", attributes)];
		_watcher.delegate = self;
	}
	return self;
}

- (void)addPath:(NSString *)path {
	[self addPath:path notifyingAbout:QSVoyeurEventAll];
}

- (void)addPath:(NSString *)path notifyingAbout:(QSVoyeurEvent)events {
    [self addPaths:@[path ?: @""] notifyingAbout:events coverage:nil];
}

- (NSProgress *)addPaths:(NSArray<NSString *> *)paths notifyingAbout:(QSVoyeurEvent)events coverage:(void (^)(BOOL))completion {
    @synchronized (self.registeredPaths) {
        for (NSString *path in paths) {
            if (path.length && !self.registeredPaths[path]) self.registeredPaths[path] = path;
        }
        return [self.watcher addPaths:paths notifyingAbout:events coverage:completion];
    }
}

- (void)removePath:(NSString *)path { [self removePaths:@[path ?: @""]]; }

- (void)removePaths:(NSArray<NSString *> *)paths {
    @synchronized (self.registeredPaths) {
        [self.registeredPaths removeObjectsForKeys:paths];
        [self.watcher removePaths:paths];
    }
}

- (NSProgress *)subscribeToPath:(NSString *)path handler:(void (^)(NSString *, uint32_t))handler coverage:(void (^)(BOOL))completion {
    return [self.watcher subscribeToPath:path handler:handler coverage:completion];
}

- (void)removeAllPaths {
	@synchronized (self.registeredPaths) {
		[self.registeredPaths removeAllObjects];
		[self.watcher removeAllPaths];
	}
}

- (NSUInteger)numberOfWatchedPaths {
	return self.watcher.numberOfWatchedPaths;
}

- (BOOL)isDegraded {
	return self.watcher.isDegraded;
}

- (void)fileWatcher:(QSFileWatcher *)watcher didReceiveEvents:(uint32_t)events forPath:(NSString *)path {
	NSString *registered = nil;
	@synchronized (self.registeredPaths) {
		registered = self.registeredPaths[path];
	}
	if (!registered) return;
	NSNotificationCenter *center = [[NSWorkspace sharedWorkspace] notificationCenter];
	if (events & QSVoyeurEventRename)
		[center postNotificationName:QSVoyeurRenameNotification object:registered];
	if (events & QSVoyeurEventWrite)
		[center postNotificationName:QSVoyeurWriteNotification object:registered];
	if (events & QSVoyeurEventDelete)
		[center postNotificationName:QSVoyeurDeleteNotification object:registered];
	if (events & QSVoyeurEventAttributeChange)
		[center postNotificationName:QSVoyeurAttributeChangeNotification object:registered];
}

@end
