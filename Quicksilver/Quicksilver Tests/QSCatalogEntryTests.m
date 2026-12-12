//
//  QSPathsTests.m
//  QSCoreTests
//
//  Created by Nathan Henrie on 2023-09-11.
//

#import <XCTest/XCTest.h>
#import "QSLibrarian.h"
#import "QSCatalogEntry_Private.h"
#import <objc/runtime.h>


@interface QSCatalogEntryTests : XCTestCase

@end

@implementation QSCatalogEntryTests

-(NSURL *)tmpPath {
	NSURL *tempFolder = [NSURL fileURLWithPath:NSTemporaryDirectory()];
	NSURL *testFolder = [tempFolder URLByAppendingPathComponent:@"qstest"];
	return testFolder;
}
-(void)setUp {
	NSFileManager *fileManager = [NSFileManager defaultManager];
	[fileManager removeItemAtURL:[self tmpPath] error:nil];
	[fileManager createDirectoryAtURL:[self tmpPath] withIntermediateDirectories:YES attributes:nil error:nil];
}

-(void)tearDown {
	// delete the folder
	NSFileManager *fileManager = [NSFileManager defaultManager];
	[fileManager removeItemAtURL:[self tmpPath] error:nil];
}
-(NSURL *)createTempFolderWithFileCount:(NSUInteger)count {
	// create a folder called 'qstest' in the temp folder, and add 'coun't number of empty files
	NSError *error;
	NSFileManager *fileManager = [NSFileManager defaultManager];
	NSURL *tempFolder = [NSURL fileURLWithPath:NSTemporaryDirectory()];
	NSURL *testFolder = [tempFolder URLByAppendingPathComponent:@"qstest"];
	[fileManager createDirectoryAtURL:testFolder withIntermediateDirectories:YES attributes:nil error:&error];
	XCTAssertNil(error, @"Error creating temp folder: %@", error);
	for (NSUInteger i = 0; i < count; i++) {
		NSURL *file = [testFolder URLByAppendingPathComponent:[NSString stringWithFormat:@"file%lu", (unsigned long)i]];
		[fileManager createFileAtPath:file.path contents:nil attributes:nil];
	}
	return testFolder;
}

-(void)testCatalogEntry {
	// create a new catalog entry and attempt to scan

	NSURL *testFolder = [self createTempFolderWithFileCount:5];

	NSDictionary *settings = @{@"parser": @"QSDirectoryParser",
							  @"folderDepth": @1,
							  @"scanContents": @1,
							  @"kind": @"Folder",
							  @"path": [testFolder path],
							  @"type": @""};
	NSDictionary *dict = @{@"source": @"QSFileSystemObjectSource",
						  @"settings": settings,
						  @"ID": @"QSTestCatalogEntry",
						  @"name": @"Test Catalog Entry"};
	QSCatalogEntry *entry = [[QSCatalogEntry alloc] initWithDictionary:dict];
	XCTAssertNotNil(entry, @"Catalog entry should not be nil");

	// scan the catalog entry
	NSArray *objs = [entry scannedObjects];

	// make sure there are 5 items in it
	XCTAssertEqual([objs count], 6, @"Catalog entry should have 5 items");

	
	// test and make sure these files can be stored to a shelf
	NSString *shelfPath = [[[self tmpPath] URLByAppendingPathComponent:@"test_shelf.qsshelf"] path];
	[QSLib saveObjects:objs toPath:shelfPath];

}

@end



#import "QSVoyeur.h"
@interface QSCatalogEntry (WatchingTestAccess)
- (void)enableWatching;
- (void)disableWatching;
- (dispatch_queue_t)fileWatchPreparationQueue;
- (NSArray *)fileWatchPathsForSettings:(NSDictionary *)settings;
- (QSVoyeur *)fileWatchRegistrationService;
@end

@interface QSRecordingRegistrar : QSVoyeur
@property NSArray *added;
@property NSArray *removed;
@property BOOL calledOnMain;
@property NSUInteger subscriptionCount;
@property (strong) NSMutableDictionary<NSString *, NSProgress *> *subscriptions;
@property (copy) void (^accepted)(void);
@end
@implementation QSRecordingRegistrar
- (NSProgress *)addPaths:(NSArray *)paths notifyingAbout:(QSVoyeurEvent)events coverage:(void (^)(BOOL))completion {
    self.calledOnMain |= NSThread.isMainThread;
    if (paths.count) self.added = paths;
    if (completion && self.accepted) self.accepted();
    return [NSProgress progressWithTotalUnitCount:1]; // Deliberately withhold active coverage.
}
- (void)removePaths:(NSArray *)paths { self.removed = paths; }
- (NSProgress *)subscribeToPath:(NSString *)path handler:(void (^)(NSString *, uint32_t))handler coverage:(void (^)(BOOL))completion {
    self.calledOnMain |= NSThread.isMainThread;
    self.subscriptionCount++;
    NSProgress *token = [NSProgress progressWithTotalUnitCount:1];
    if (!self.subscriptions) self.subscriptions = [NSMutableDictionary dictionary];
    self.subscriptions[path.stringByStandardizingPath] = token;
    if (self.accepted) self.accepted();
    return token;
}
@end

@interface QSControlledWatchEntry : QSCatalogEntry
@property dispatch_queue_t testQueue;
@property QSRecordingRegistrar *registrar;
@property (copy) NSArray *(^enumerate)(NSDictionary *);
@end
@implementation QSControlledWatchEntry
- (dispatch_queue_t)fileWatchPreparationQueue { return self.testQueue; }
- (QSVoyeur *)fileWatchRegistrationService { return self.registrar; }
- (NSArray *)fileWatchPathsForSettings:(NSDictionary *)settings { return self.enumerate(settings); }
@end

@interface QSFileSystemWatchingTests : XCTestCase
@end
@implementation QSFileSystemWatchingTests
- (QSControlledWatchEntry *)entry {
    Class source = NSClassFromString(@"QSFileSystemObjectSource");
    XCTAssertNotNil(source, @"Core Support must be loaded");
    XCTAssertTrue([QSCatalogEntry instancesRespondToSelector:@selector(enableWatching)]);
    if (!source || ![QSCatalogEntry instancesRespondToSelector:@selector(enableWatching)]) return nil;
    QSControlledWatchEntry *entry = [[QSControlledWatchEntry alloc] initWithDictionary:@{@"source":@"QSFileSystemObjectSource", @"ID":NSUUID.UUID.UUIDString, @"settings":@{@"watchTarget":@YES, @"path":@"/test", @"folderDepth":@2}}];
    entry.testQueue = dispatch_queue_create("watch-test", DISPATCH_QUEUE_SERIAL);
    entry.registrar = [QSRecordingRegistrar new];
    return entry;
}
- (void)testEnableReturnsWhileEnumerationIsHeldAndCancellationPreventsRegistration {
    QSControlledWatchEntry *entry = [self entry];
    if (!entry) return;
    XCTestExpectation *entered = [self expectationWithDescription:@"background enumeration"];
    XCTestExpectation *heartbeat = [self expectationWithDescription:@"main heartbeat"];
    XCTestExpectation *finished = [self expectationWithDescription:@"cleanup complete"];
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    [self addTeardownBlock:^{ dispatch_semaphore_signal(gate); }];
    entry.enumerate = ^NSArray *(NSDictionary *settings) {
        XCTAssertFalse(NSThread.isMainThread);
        [entered fulfill];
        if (!NSThread.isMainThread) XCTAssertEqual(dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)), 0);
        return @[@"/test", @"/test/a", @"/test/a/b", @"/test/c"];
    };
    [entry enableWatching];
    dispatch_async(dispatch_get_main_queue(), ^{ [heartbeat fulfill]; });
    [self waitForExpectations:@[entered, heartbeat] timeout:5];
    [entry disableWatching];
    dispatch_semaphore_signal(gate);
    dispatch_async(entry.testQueue, ^{ [finished fulfill]; });
    [self waitForExpectations:@[finished] timeout:5];
    XCTAssertNil(entry.registrar.added);
}
- (void)testCancelBeforeWorkerStartsAndReleaseEntry {
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    [self addTeardownBlock:^{ dispatch_semaphore_signal(gate); }];
    __weak QSCatalogEntry *weakEntry;
    dispatch_queue_t queue;
    @autoreleasepool {
        QSControlledWatchEntry *entry = [self entry];
        if (!entry) return;
        queue = entry.testQueue;
        dispatch_async(queue, ^{ dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)); });
        entry.enumerate = ^NSArray *(NSDictionary *settings) { XCTFail(@"Cancelled queued session must not enumerate"); return @[]; };
        weakEntry = entry;
        [entry enableWatching];
        [entry disableWatching];
    }
    XCTAssertNil(weakEntry);
    dispatch_semaphore_signal(gate);
    XCTestExpectation *done = [self expectationWithDescription:@"cancelled worker and cleanup complete"];
    dispatch_async(queue, ^{ [done fulfill]; });
    [self waitForExpectations:@[done] timeout:5];
}
- (void)testChangingSettingsReplacesPendingSessionWithSnapshot {
    QSControlledWatchEntry *entry = [self entry];
    if (!entry) return;
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    [self addTeardownBlock:^{ dispatch_semaphore_signal(gate); }];
    XCTestExpectation *entered = [self expectationWithDescription:@"old session entered"];
    XCTestExpectation *accepted = [self expectationWithDescription:@"replacement accepted"];
    __block NSUInteger walks = 0;
    entry.enumerate = ^NSArray *(NSDictionary *settings) {
        if (++walks == 1) {
            [entered fulfill];
            XCTAssertEqual(dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)), 0);
            XCTAssertEqualObjects(settings[@"path"], @"/test");
        }
        return @[settings[@"path"]];
    };
    entry.registrar.accepted = ^{ [accepted fulfill]; };
    [entry enableWatching];
    [self waitForExpectations:@[entered] timeout:5];
    entry.sourceSettings[@"path"] = @"/replacement";
    [entry refresh:NO];
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[accepted] timeout:5];
    XCTAssertEqualObjects(entry.registrar.added, (@[@"/replacement"]));
    [entry disableWatching];
}
- (void)testRecursiveSetupUsesOneSubscriptionWithoutWalkingDescendants {
    QSControlledWatchEntry *entry = [self entry];
    if (!entry) return;
    entry.sourceSettings[@"parser"] = @"QSDirectoryParser";
    entry.enumerate = ^NSArray *(NSDictionary *settings) { XCTFail(@"Recursive setup must not walk the tree"); return @[]; };
    XCTestExpectation *accepted = [self expectationWithDescription:@"one root subscription"];
    entry.registrar.accepted = ^{ [accepted fulfill]; };
    NSTimeInterval began = NSDate.timeIntervalSinceReferenceDate;
    [entry enableWatching];
    NSLog(@"Watch benchmark: recursive_enable_main_ms=%.3f", (NSDate.timeIntervalSinceReferenceDate - began) * 1000);
    [self waitForExpectations:@[accepted] timeout:5];
    XCTAssertEqual(entry.registrar.subscriptionCount, 1u);
    XCTAssertFalse(entry.registrar.calledOnMain);
    [entry disableWatching];
}
- (void)testCleanupUsesRecordedPathsAndAcceptedRegistrationIsNotFresh {
    QSControlledWatchEntry *entry = [self entry];
    if (!entry) return;
    NSArray *paths = @[@"/test", @"/test/a", @"/test/a/b", @"/test/c"];
    __block NSUInteger walks = 0;
    entry.enumerate = ^NSArray *(NSDictionary *settings) { walks++; return paths; };
    XCTestExpectation *accepted = [self expectationWithDescription:@"accepted"];
    entry.registrar.accepted = ^{ [accepted fulfill]; };
    [entry enableWatching];
    [self waitForExpectations:@[accepted] timeout:5];
    XCTAssertFalse([entry.source indexIsValidFromDate:NSDate.date forEntry:entry]);
    [entry disableWatching];
    XCTestExpectation *cleaned = [self expectationWithDescription:@"removed"];
    dispatch_async(entry.testQueue, ^{ [cleaned fulfill]; });
    [self waitForExpectations:@[cleaned] timeout:5];
    XCTAssertEqual(walks, 1u);
    XCTAssertEqualObjects(entry.registrar.removed, paths);
    XCTAssertFalse(entry.registrar.calledOnMain);
}
@end

#import <CoreServices/CoreServices.h>
@interface NSObject (QSParserTestPolicy)
+ (BOOL)eventAtPath:(NSString *)path affectsRoot:(NSString *)root depth:(NSInteger)depth settings:(NSDictionary *)settings flags:(uint32_t)flags;
- (NSArray *)objectsFromPath:(NSString *)path withSettings:(NSDictionary *)settings;
@end

@implementation QSFileSystemWatchingTests (RecursiveIntegration)
- (NSString *)temporaryTree {
    NSString *root = [[NSTemporaryDirectory() stringByResolvingSymlinksInPath] stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL]);
    [self addTeardownBlock:^{ [NSFileManager.defaultManager removeItemAtPath:root error:NULL]; }];
    return root;
}
- (QSCatalogEntry *)recursiveEntry:(NSString *)root {
    XCTAssertNotNil(NSClassFromString(@"QSDirectoryParser"), @"Core Support must be loaded");
    QSCatalogEntry *entry = [[QSCatalogEntry alloc] initWithDictionary:@{@"source":@"QSFileSystemObjectSource", @"ID":NSUUID.UUID.UUIDString, @"enabled":@YES, @"settings":@{@"watchTarget":@YES, @"path":root, @"parser":@"QSDirectoryParser", @"folderDepth":@(-1)}}];
    [self addTeardownBlock:^{ [entry disableWatching]; }];
    return entry;
}
- (XCTestExpectation *)expectEntry:(QSCatalogEntry *)entry includesPath:(NSString *)path {
    XCTestExpectation *expectation = [self expectationWithDescription:[@"catalog includes " stringByAppendingString:path]];
    __block BOOL fulfilled = NO;
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:QSCatalogEntryIndexedNotification object:entry queue:nil usingBlock:^(NSNotification *note) {
        if (fulfilled) return;
        for (QSObject *object in entry.contents) {
            if ([object.singleFilePath isEqual:path]) { fulfilled = YES; [expectation fulfill]; break; }
        }
    }];
    [self addTeardownBlock:^{ [NSNotificationCenter.defaultCenter removeObserver:observer]; }];
    return expectation;
}
- (void)testNewSubfolderGetsCoverageAndRootDeletionRecreationRecovers {
    NSString *root = [self temporaryTree];
    QSCatalogEntry *entry = [self recursiveEntry:root];
    XCTestExpectation *initial = [self expectEntry:entry includesPath:root];
    [entry enableWatching];
    [self waitForExpectations:@[initial] timeout:10];
    NSString *child = [root stringByAppendingPathComponent:@"new"];
    XCTestExpectation *newFolder = [self expectEntry:entry includesPath:child];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:child withIntermediateDirectories:YES attributes:nil error:NULL]);
    [self waitForExpectations:@[newFolder] timeout:10];
    NSString *file = [child stringByAppendingPathComponent:@"file"];
    XCTestExpectation *newFile = [self expectEntry:entry includesPath:file];
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:file contents:[NSData data] attributes:nil]);
    [self waitForExpectations:@[newFile] timeout:10];
    XCTNSNotificationExpectation *empty = [[XCTNSNotificationExpectation alloc] initWithName:QSCatalogEntryIndexedNotification object:entry];
    empty.handler = ^BOOL(NSNotification *note) { return entry.contents.count == 0; };
    XCTAssertTrue([NSFileManager.defaultManager removeItemAtPath:root error:NULL]);
    [self waitForExpectations:@[empty] timeout:10];
    XCTestExpectation *restored = [self expectEntry:entry includesPath:file];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:child withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:file contents:[NSData data] attributes:nil]);
    [self waitForExpectations:@[restored] timeout:10];
}
- (void)testExternalDirectoryLinkReceivesCoverageAndCycleTerminates {
    NSString *root = [self temporaryTree];
    NSString *target = [self temporaryTree];
    NSString *link = [root stringByAppendingPathComponent:@"link"];
    XCTAssertTrue([NSFileManager.defaultManager createSymbolicLinkAtPath:link withDestinationPath:target error:NULL]);
    XCTAssertTrue([NSFileManager.defaultManager createSymbolicLinkAtPath:[target stringByAppendingPathComponent:@"cycle"] withDestinationPath:root error:NULL]);
    QSCatalogEntry *entry = [self recursiveEntry:root];
    XCTestExpectation *initial = [self expectEntry:entry includesPath:link];
    [entry enableWatching];
    [self waitForExpectations:@[initial] timeout:10];
    NSString *file = [target stringByAppendingPathComponent:@"file"];
    XCTestExpectation *changed = [self expectEntry:entry includesPath:file];
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:[target stringByAppendingPathComponent:@"file"] contents:[NSData data] attributes:nil]);
    [self waitForExpectations:@[changed] timeout:10];
    XCTestExpectation *targetGone = [self expectationWithDescription:@"target deletion scanned"];
    __block BOOL gone = NO;
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:QSCatalogEntryIndexedNotification object:entry queue:nil usingBlock:^(NSNotification *note) {
        if (gone) return;
        for (QSObject *object in entry.contents) if ([object.singleFilePath isEqual:file]) return;
        gone = YES;
        [targetGone fulfill];
    }];
    [self addTeardownBlock:^{ [NSNotificationCenter.defaultCenter removeObserver:observer]; }];
    XCTAssertTrue([NSFileManager.defaultManager removeItemAtPath:target error:NULL]);
    [self waitForExpectations:@[targetGone] timeout:10];
    XCTestExpectation *restored = [self expectEntry:entry includesPath:file];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:file contents:[NSData data] attributes:nil]);
    [self waitForExpectations:@[restored] timeout:10];
    NSString *replacement = [self temporaryTree];
    NSString *replacementFile = [replacement stringByAppendingPathComponent:@"replacement"];
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:replacementFile contents:[NSData data] attributes:nil]);
    XCTestExpectation *retargeted = [self expectEntry:entry includesPath:replacementFile];
    XCTAssertTrue([NSFileManager.defaultManager removeItemAtPath:link error:NULL]);
    XCTAssertTrue([NSFileManager.defaultManager createSymbolicLinkAtPath:link withDestinationPath:replacement error:NULL]);
    [self waitForExpectations:@[retargeted] timeout:10];

}
- (void)testExplicitDirectoryLinkRootCanBeRetargeted {
    NSString *parent = [self temporaryTree];
    NSString *first = [self temporaryTree];
    NSString *second = [self temporaryTree];
    NSString *root = [parent stringByAppendingPathComponent:@"root-link"];
    NSString *firstFile = [first stringByAppendingPathComponent:@"first"];
    NSString *secondFile = [second stringByAppendingPathComponent:@"second"];
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:firstFile contents:[NSData data] attributes:nil]);
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:secondFile contents:[NSData data] attributes:nil]);
    XCTAssertTrue([NSFileManager.defaultManager createSymbolicLinkAtPath:root withDestinationPath:first error:NULL]);
    QSCatalogEntry *entry = [self recursiveEntry:root];
    XCTestExpectation *initial = [self expectEntry:entry includesPath:firstFile];
    [entry enableWatching];
    [self waitForExpectations:@[initial] timeout:10];
    XCTestExpectation *changed = [self expectEntry:entry includesPath:secondFile];
    XCTAssertTrue([NSFileManager.defaultManager removeItemAtPath:root error:NULL]);
    XCTAssertTrue([NSFileManager.defaultManager createSymbolicLinkAtPath:root withDestinationPath:second error:NULL]);
    [self waitForExpectations:@[changed] timeout:10];
}
- (void)testContentOnlyWritesDoNotContinuouslyRescanCatalog {
    NSString *root = [self temporaryTree];
    QSCatalogEntry *entry = [self recursiveEntry:root];
    XCTestExpectation *initial = [self expectEntry:entry includesPath:root];
    [entry enableWatching];
    [self waitForExpectations:@[initial] timeout:10];
    // Create the file in place. An atomic write adds a temporary sibling and a rename
    // whose events can arrive during the content-only measurement.
    NSString *file = [root stringByAppendingPathComponent:@"existing"];
    XCTestExpectation *added = [self expectEntry:entry includesPath:file];
    XCTAssertTrue([NSData.data writeToFile:file atomically:NO]);
    [self waitForExpectations:@[added] timeout:10];
    NSObject *counterLock = [NSObject new];
    __block NSUInteger followups = 0;
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:QSCatalogEntryIndexedNotification object:entry queue:nil usingBlock:^(NSNotification *note) {
        @synchronized (counterLock) { followups++; }
    }];
    [self addTeardownBlock:^{ [NSNotificationCenter.defaultCenter removeObserver:observer]; }];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:file];
    XCTAssertNotNil(handle);
    for (NSUInteger i = 0; i < 100; i++) [handle writeData:[@"content" dataUsingEncoding:NSUTF8StringEncoding]];
    [handle closeFile];
    XCTestExpectation *window = [self expectationWithDescription:@"content event observation window"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [window fulfill]; });
    [self waitForExpectations:@[window] timeout:3];
    // FSEvents can coalesce old ItemCreated flags with a write, and replay may
    // still be arriving after coverage. Permit bounded conservative followups.
    @synchronized (counterLock) { XCTAssertLessThanOrEqual(followups, 2u); }
}
- (void)testRecursivePolicyDepthVisibilityAndPackages {
    Class parser = NSClassFromString(@"QSDirectoryParser");
    XCTAssertNotNil(parser);
    NSString *root = [self temporaryTree];
    NSString *child = [root stringByAppendingPathComponent:@"child"];
    NSString *file = [child stringByAppendingPathComponent:@"file"];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:child withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([NSFileManager.defaultManager createFileAtPath:file contents:[NSData data] attributes:nil]);
    for (NSNumber *depth in @[@0, @1]) XCTAssertFalse([parser eventAtPath:file affectsRoot:root depth:depth.integerValue settings:@{} flags:kFSEventStreamEventFlagItemCreated]);
    for (NSNumber *depth in @[@2, @(-1)]) XCTAssertTrue([parser eventAtPath:file affectsRoot:root depth:depth.integerValue settings:@{} flags:kFSEventStreamEventFlagItemCreated]);
    NSURL *url = [NSURL fileURLWithPath:child];
    XCTAssertTrue([url setResourceValue:@YES forKey:NSURLIsHiddenKey error:NULL]);
    XCTAssertFalse([parser eventAtPath:file affectsRoot:root depth:-1 settings:@{} flags:kFSEventStreamEventFlagItemCreated]);
    XCTAssertTrue([parser eventAtPath:child affectsRoot:root depth:-1 settings:@{} flags:kFSEventStreamEventFlagItemFinderInfoMod]);
    XCTAssertTrue([parser eventAtPath:file affectsRoot:child depth:1 settings:@{} flags:kFSEventStreamEventFlagItemCreated]);
    NSString *package = [root stringByAppendingPathComponent:@"Test.app"];
    NSString *inside = [package stringByAppendingPathComponent:@"Contents"];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:inside withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertFalse([parser eventAtPath:inside affectsRoot:root depth:-1 settings:@{} flags:kFSEventStreamEventFlagItemCreated]);
    XCTAssertTrue([parser eventAtPath:inside affectsRoot:root depth:-1 settings:@{@"descendIntoBundles":@YES} flags:kFSEventStreamEventFlagItemCreated]);
}
@end

@interface QSSettingsScanEntry : QSCatalogEntry
@property (copy) NSArray *(^scan)(NSDictionary *settings);
@property (copy) NSString *indexFile;
@end

@implementation QSSettingsScanEntry
- (NSArray *)scannedObjects { return self.scan(self.scanSettingsSnapshot); }
- (BOOL)canBeIndexed { return self.indexFile != nil; }
- (NSString *)indexLocation { return self.indexFile; }
@end

@interface QSHeldCatalogIndexObject : NSObject
@property (copy) dispatch_block_t duringSerialization;
@end
@implementation QSHeldCatalogIndexObject
- (NSDictionary *)dictionaryRepresentation {
    self.duringSerialization();
    return @{@"path":@"obsolete"};
}
@end

@implementation QSFileSystemWatchingTests (ScanPublication)

- (void)testEditingSettingsWhileScanningPublishesOnlyTheReplacement {
    QSSettingsScanEntry *entry = [[QSSettingsScanEntry alloc] initWithDictionary:@{@"settings":@{@"path":@"A"}}];
    entry.indexFile = [[self temporaryTree] stringByAppendingPathComponent:@"entry.qsindex"];
    XCTestExpectation *entered = [self expectationWithDescription:@"old settings scan entered"];
    XCTestExpectation *heartbeat = [self expectationWithDescription:@"main queue free after editing"];
    XCTestExpectation *indexed = [self expectationWithDescription:@"new settings published"];
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    [self addTeardownBlock:^{ dispatch_semaphore_signal(gate); }];
    entry.scan = ^NSArray *(NSDictionary *settings) {
        if ([settings[@"path"] isEqual:@"A"]) {
            [entered fulfill];
            XCTAssertEqual(dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)), 0);
        }
        return @[[QSObject objectWithString:settings[@"path"]]];
    };
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:QSCatalogEntryIndexedNotification object:entry queue:nil usingBlock:^(NSNotification *note) {
        XCTAssertEqualObjects([entry.contents.firstObject stringValue], @"B");
        [indexed fulfill];
    }];
    [self addTeardownBlock:^{ [NSNotificationCenter.defaultCenter removeObserver:observer]; }];
    [entry invalidateIndex:nil];
    [self waitForExpectations:@[entered] timeout:5];
    entry.sourceSettings[@"path"] = @"B";
    [entry refresh:NO];
    [entry invalidateIndex:nil];
    dispatch_async(dispatch_get_main_queue(), ^{ [heartbeat fulfill]; });
    [self waitForExpectations:@[heartbeat] timeout:2];
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[indexed] timeout:5];
    NSArray *disk = [QSObject objectsWithDictionaryArray:[NSArray arrayWithContentsOfFile:entry.indexFile]];
    XCTAssertEqualObjects([disk.firstObject stringValue], @"B");
}

- (void)testSettingsChangeDuringIndexSerializationDoesNotCommitOldFile {
    QSSettingsScanEntry *entry = [[QSSettingsScanEntry alloc] initWithDictionary:@{@"settings":@{@"path":@"A"}}];
    entry.indexFile = [[self temporaryTree] stringByAppendingPathComponent:@"entry.qsindex"];
    NSArray *original = @[@{@"path":@"previous"}];
    XCTAssertTrue([original writeToFile:entry.indexFile atomically:YES]);
    XCTestExpectation *serializing = [self expectationWithDescription:@"writing index representation"];
    XCTestExpectation *finished = [self expectationWithDescription:@"discarded obsolete index"];
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    [self addTeardownBlock:^{ dispatch_semaphore_signal(gate); }];
    QSHeldCatalogIndexObject *object = [QSHeldCatalogIndexObject new];
    object.duringSerialization = ^{
        [serializing fulfill];
        XCTAssertEqual(dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)), 0);
    };
    entry.scan = ^NSArray *(NSDictionary *settings) { return @[object]; };
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:QSCatalogEntryIndexedNotification object:entry queue:nil usingBlock:^(NSNotification *note) {
        XCTFail(@"An obsolete scan sent an indexed notification");
    }];
    [self addTeardownBlock:^{ [NSNotificationCenter.defaultCenter removeObserver:observer]; }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        XCTAssertNil([entry scanAndCache]);
        [finished fulfill];
    });
    [self waitForExpectations:@[serializing] timeout:5];
    entry.sourceSettings[@"path"] = @"B";
    [entry refresh:NO]; // The edit must finish while serialization is still held.
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[finished] timeout:5];
    XCTAssertEqualObjects([NSArray arrayWithContentsOfFile:entry.indexFile], original);
}

- (void)testClearingWebSourceURLRemovesPreviouslyPublishedContents {
    QSCatalogEntry *entry = [[QSCatalogEntry alloc] initWithDictionary:@{@"source":@"QSWebSource",
        @"settings":@{@"path":@"https://example.invalid/previous"}}];
    XCTAssertTrue([entry.source isMemberOfClass:NSClassFromString(@"QSWebSource")]);
    [entry setValue:@[[QSObject objectWithString:@"previous bookmark"]] forKey:@"contents"];
    XCTAssertEqual(entry.contents.count, 1u);
    [entry.sourceSettings removeObjectForKey:@"path"];
    [entry refresh:NO];
    XCTAssertNil([entry scanAndCache]);
    XCTAssertNil(entry.contents);
}

- (void)testFailedDirectoryWalkPreservesExternalCoverageAndContents {
    QSControlledWatchEntry *entry = [self entry];
    NSString *root = [self temporaryTree];
    NSString *target = [self temporaryTree];
    NSString *link = [root stringByAppendingPathComponent:@"link"];
    NSFileManager *manager = NSFileManager.defaultManager;
    XCTAssertTrue([manager createSymbolicLinkAtPath:link withDestinationPath:target error:nil]);
    entry.sourceSettings[@"path"] = root;
    entry.sourceSettings[@"parser"] = @"QSDirectoryParser";
    entry.sourceSettings[@"folderDepth"] = @(-1);
    XCTestExpectation *started = [self expectationWithDescription:@"initial root installed"];
    entry.registrar.accepted = ^{ [started fulfill]; };
    [entry enableWatching];
    [self addTeardownBlock:^{ [entry disableWatching]; }];
    [self waitForExpectations:@[started] timeout:5];
    dispatch_sync(entry.testQueue, ^{ entry.registrar.accepted = nil; });
    NSArray *initial = [entry scanAndCache];
    XCTAssertGreaterThan(initial.count, 0u);
    __block NSProgress *external;
    dispatch_sync(entry.testQueue, ^{ external = entry.registrar.subscriptions[target.stringByStandardizingPath]; });
    XCTAssertNotNil(external);
    XCTAssertFalse(external.cancelled);

    // A failed walk now discovers no external targets. That partial answer must not retire the old ones.
    XCTAssertTrue([manager removeItemAtPath:link error:nil]);
    NSString *denied = [root stringByAppendingPathComponent:@"denied"];
    XCTAssertTrue([manager createDirectoryAtPath:denied withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0} error:nil]);
    [self addTeardownBlock:^{ [manager setAttributes:@{NSFilePosixPermissions:@0700} ofItemAtPath:denied error:nil]; }];
    XCTSkipIf([manager isReadableFileAtPath:denied], @"This fixture requires an unprivileged test runner");
    XCTAssertNil([entry scanAndCache]);
    XCTAssertEqualObjects(entry.contents, initial);
    dispatch_sync(entry.testQueue, ^{ XCTAssertFalse(external.cancelled); });
    XCTAssertTrue([manager setAttributes:@{NSFilePosixPermissions:@0700} ofItemAtPath:denied error:nil]);
    XCTAssertTrue([manager removeItemAtPath:root error:nil]);
    XCTAssertEqualObjects([entry scanAndCache], @[]);
    XCTAssertEqualObjects(entry.contents, @[]);
    dispatch_sync(entry.testQueue, ^{
        XCTAssertTrue(external.cancelled);
        NSProgress *lexical = entry.registrar.subscriptions[root.stringByStandardizingPath];
        XCTAssertNotNil(lexical);
        XCTAssertFalse(lexical.cancelled);
    });
}

- (void)testDirectoryParserSubclassUsesOriginalParsingSelector {
    Class base = NSClassFromString(@"QSDirectoryParser");
    XCTAssertNotNil(base);
    if (!base) return;
    static Class subclass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // The app loads Core Support dynamically. Register a test plugin subclass after its base exists.
        subclass = objc_allocateClassPair(base, "QSOverrideDirectoryParserForTests", 0);
        SEL selector = @selector(objectsFromPath:withSettings:);
        IMP implementation = imp_implementationWithBlock(^NSArray *(id receiver, NSString *path, NSDictionary *settings) {
            return @[[QSObject objectWithString:@"plugin result"]];
        });
        class_addMethod(subclass, selector, implementation, method_getTypeEncoding(class_getInstanceMethod(base, selector)));
        objc_registerClassPair(subclass);
    });
    NSString *root = [self temporaryTree];
    for (NSNumber *watch in @[@NO, @YES]) {
        QSCatalogEntry *entry = [[QSCatalogEntry alloc] initWithDictionary:@{@"source":@"QSFileSystemObjectSource",
            @"settings":@{@"path":root, @"parser":NSStringFromClass(subclass), @"watchTarget":watch, @"skipItem":@YES}}];
        NSArray *contents = [entry scannedObjects];
        XCTAssertEqual(contents.count, 1u);
        XCTAssertEqualObjects([contents.firstObject stringValue], @"plugin result");
    }
}

@end
