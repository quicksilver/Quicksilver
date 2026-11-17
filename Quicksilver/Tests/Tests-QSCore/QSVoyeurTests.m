//
//  QSVoyeurTests.m
//  QSCoreTests
//

#import <XCTest/XCTest.h>
#import "QSVoyeur.h"

@interface QSVoyeurTests : XCTestCase

@end

@implementation QSVoyeurTests

- (NSString *)makeTemporaryDirectory
{
    char *resolved = realpath(NSTemporaryDirectory().fileSystemRepresentation, NULL);
    if (resolved == NULL) {
        XCTFail(@"Unable to resolve the temporary directory");
        return nil;
    }
    NSString *base = [NSFileManager.defaultManager stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
    free(resolved);
    NSString *directory = [base stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL]);
    [self addTeardownBlock:^{
        [NSFileManager.defaultManager removeItemAtPath:directory error:NULL];
    }];
    return directory;
}

- (XCTNSNotificationExpectation *)expectNotification:(NSString *)name forPath:(NSString *)path
{
    return [[XCTNSNotificationExpectation alloc] initWithName:name
                                                       object:path
                                           notificationCenter:NSWorkspace.sharedWorkspace.notificationCenter];
}

/// Watches `path` with the shared voyeur until the end of the test.
- (void)watch:(NSString *)path notifyingAbout:(QSVoyeurEvent)events
{
    QSVoyeur *voyeur = [QSVoyeur sharedInstance];
    [voyeur addPath:path notifyingAbout:events];
    [self addTeardownBlock:^{
        [voyeur removePath:path];
    }];
}

- (void)createFileInDirectory:(NSString *)directory
{
    NSString *file = [directory stringByAppendingPathComponent:@"f"];
    XCTAssertTrue([@"x" writeToFile:file atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
}

- (void)testRecreatedEmptyDirectoryIsReportedAfterDelete
{
    NSString *directory = [self makeTemporaryDirectory];
    NSFileManager *fileManager = NSFileManager.defaultManager;
    [self watch:directory notifyingAbout:QSVoyeurEventAll];

    XCTNSNotificationExpectation *deleted = [self expectNotification:QSVoyeurDeleteNotification forPath:directory];
    XCTAssertTrue([fileManager removeItemAtPath:directory error:NULL]);
    [self waitForExpectations:@[deleted] timeout:5];

    XCTNSNotificationExpectation *written = [self expectNotification:QSVoyeurWriteNotification forPath:directory];
    XCTAssertTrue([fileManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL]);
    [self waitForExpectations:@[written] timeout:5];

    XCTNSNotificationExpectation *contentWritten = [self expectNotification:QSVoyeurWriteNotification forPath:directory];
    [self createFileInDirectory:directory];
    [self waitForExpectations:@[contentWritten] timeout:5];
}

- (void)testEventMaskSurvivesDeletingAndRecreatingThePath
{
    NSString *directory = [self makeTemporaryDirectory];
    NSFileManager *fileManager = NSFileManager.defaultManager;
    [self watch:directory notifyingAbout:QSVoyeurEventDelete];

    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    __block BOOL sawWrite = NO;
    id observer = [center addObserverForName:QSVoyeurWriteNotification object:directory queue:nil usingBlock:^(NSNotification *note) {
        sawWrite = YES;
    }];
    [self addTeardownBlock:^{
        [center removeObserver:observer];
    }];

    XCTNSNotificationExpectation *deleted = [self expectNotification:QSVoyeurDeleteNotification forPath:directory];
    XCTAssertTrue([fileManager removeItemAtPath:directory error:NULL]);
    [self waitForExpectations:@[deleted] timeout:5];

    XCTAssertTrue([fileManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL]);
    [self createFileInDirectory:directory];

    XCTNSNotificationExpectation *deletedAgain = [self expectNotification:QSVoyeurDeleteNotification forPath:directory];
    XCTAssertTrue([fileManager removeItemAtPath:directory error:NULL]);
    [self waitForExpectations:@[deletedAgain] timeout:5];

    XCTAssertFalse(sawWrite, @"A path watched only for deletion must not report writes after being recreated");
}

- (void)testNotificationsAreNotPostedOnTheMainThread
{
    NSString *directory = [self makeTemporaryDirectory];
    [self watch:directory notifyingAbout:QSVoyeurEventAll];

    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    XCTestExpectation *received = [self expectationWithDescription:@"write notification"];
    received.assertForOverFulfill = NO;
    __block BOOL onMainThread = YES;
    id observer = [center addObserverForName:QSVoyeurWriteNotification object:directory queue:nil usingBlock:^(NSNotification *note) {
        onMainThread = NSThread.isMainThread;
        [received fulfill];
    }];
    [self addTeardownBlock:^{
        [center removeObserver:observer];
    }];

    [self createFileInDirectory:directory];
    [self waitForExpectations:@[received] timeout:5];
    XCTAssertFalse(onMainThread);
}

- (void)testNotificationObjectIsTheStringThatWasRegistered
{
    // A mutable string never survives the trip through Swift as the same object.
    NSString *directory = [[self makeTemporaryDirectory] mutableCopy];
    [self watch:directory notifyingAbout:QSVoyeurEventAll];

    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    XCTestExpectation *posted = [self expectationWithDescription:@"a write notification for an equal path was posted"];
    posted.assertForOverFulfill = NO;
    id equalObserver = [center addObserverForName:QSVoyeurWriteNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        if ([note.object isEqual:directory]) {
            [posted fulfill];
        }
    }];
    XCTestExpectation *matched = [self expectationWithDescription:@"the observer registered with the same string object was called"];
    matched.assertForOverFulfill = NO;
    id pointerObserver = [center addObserverForName:QSVoyeurWriteNotification object:directory queue:nil usingBlock:^(NSNotification *note) {
        [matched fulfill];
    }];
    [self addTeardownBlock:^{
        [center removeObserver:equalObserver];
        [center removeObserver:pointerObserver];
    }];

    [self createFileInDirectory:directory];
    [self waitForExpectations:@[posted, matched] timeout:5];
}

- (void)testEmptyAndNilPathsAreIgnored
{
    QSVoyeur *voyeur = [QSVoyeur sharedInstance];
    NSUInteger before = voyeur.numberOfWatchedPaths;
    NSString *missing = nil;
    [voyeur addPath:@""];
    [voyeur addPath:missing];
    [voyeur removePath:missing];
    XCTAssertEqual(voyeur.numberOfWatchedPaths, before);
}

@end
