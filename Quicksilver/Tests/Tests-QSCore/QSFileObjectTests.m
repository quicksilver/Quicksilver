//
//  QSFileObjectTests.m
//  Quicksilver
//
//  Created by Patrick Robertson on 29/05/2014.
//
//

#import <XCTest/XCTest.h>
#import "QSTypes.h"
#import "QSObject.h"
#import "QSObject_FileHandling.h"
#import "QSDirectoryParser.h"

@interface QSFileObjectTests : XCTestCase

@end

@implementation QSFileObjectTests

- (void)setUp
{
    [super setUp];
    // Put setup code here. This method is called before the invocation of each test method in the class.
}

- (void)tearDown
{
    // Put teardown code here. This method is called after the invocation of each test method in the class. 
    [super tearDown];
}

- (void)testFileNaming
{
    NSString *path = @"/bin/ls";
    QSObject *object = [QSObject fileObjectWithPath:path];
    XCTAssertEqualObjects([object name], @"ls", @"");
    XCTAssertNil([object label], @"");
    // label is localized, so this test might only work for a specific locale
    path = @"/Applications/Safari.app";
    object = [QSObject fileObjectWithPath:path];
    XCTAssertEqualObjects([object name], @"Safari.app", @"");
    XCTAssertEqualObjects([object label], @"Safari", @"");
    
    path = @"/System/Library/PreferencePanes/Accounts.prefPane";
    object = [QSObject fileObjectWithPath:path];
    XCTAssertEqualObjects(@"Accounts.prefPane", [object name], @"The name for pref pane objects should be the same as the filename");
    XCTAssertEqualObjects(@"Users & Groups", [object label], @"The label for pref pane objects should be 'nice' (not the filename)");

}

- (void)testFileUTI
{
    NSString *fakePythonScriptPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"/qs_test_script.py"];
    [[NSFileManager defaultManager] createFileAtPath:fakePythonScriptPath contents:nil attributes:nil];
    QSObject *object = [QSObject fileObjectWithPath:fakePythonScriptPath];
    NSString *type = [object fileUTI];

    XCTAssertEqualObjects(type, @"public.python-script", @"");
    object = [QSObject fileObjectWithPath:@"/usr/bin/yes"];
    XCTAssertTrue(UTTypeConformsTo((__bridge CFStringRef)[object fileUTI], (__bridge CFStringRef)@"public.executable"), @"/usr/bin/yes does not conform to public.executable");
    
    // Test that folders with extensions are given the correct UTI. Issue #1742
    NSString *path = @"/tmp/javascript.js";
    [[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    object = [QSObject fileObjectWithPath:path];
    XCTAssertEqualObjects([object fileUTI], (NSString *)kUTTypeFolder, @"Folders with extensions should still be considered as folders (UTI of public.folder");
    
    // Test that text scripts are still considered as public.script. Issue #1841
    path = [[NSBundle bundleForClass:[self class]] pathForResource:@"Fast Logout" ofType:@"sh"];
    object = [QSObject fileObjectWithPath:path];
    XCTAssertTrue(UTTypeConformsTo((__bridge CFStringRef)[object fileUTI], (__bridge CFStringRef)@"public.script"), @"The fast logout script should be seen as a script by Quicksilver");
}

- (void)testCryptexApplicationDetailsAndParent
{
    // Cryptex-backed apps keep their real backing path as identity (so they remain
    // real application bundles rather than symlinks), while displaying their
    // /Applications location and resolving their parent to /Applications. Issue #3125
    NSString *backingPath = [@"/Applications/Safari.app" stringByResolvingSymlinksInPath];
    if ([backingPath isEqualToString:@"/Applications/Safari.app"]) {
        XCTSkip(@"Safari is not cryptex-backed on this system");
    }
    QSFileSystemObjectHandler *handler = [[QSFileSystemObjectHandler alloc] init];
    QSObject *object = [QSObject fileObjectWithPath:backingPath];
    XCTAssertEqualObjects([handler detailsOfObject:object], @"/Applications/Safari.app");
    XCTAssertEqualObjects([[handler parentOfObject:object] singleFilePath], @"/Applications");
    XCTAssertTrue([object isApplication], @"Cryptex-backed Safari should be seen as an application");
    XCTAssertFalse([object isAlias], @"Cryptex-backed Safari should not be seen as an alias");
    XCTAssertEqualObjects([object fileUTI], @"com.apple.application-bundle");

    // The /Applications symlink to the cryptex should also show /Applications/Safari.app
    object = [QSObject fileObjectWithPath:@"/Applications/Safari.app"];
    XCTAssertEqualObjects([handler detailsOfObject:object], @"/Applications/Safari.app");
}

- (void)testSystemApplicationDetailsAndParent
{
    // Apps in /System/Applications are shown by the Finder in /Applications,
    // so that's what details should show. Issue #3125
    NSString *terminalPath = @"/System/Applications/Utilities/Terminal.app";
    if (![[NSFileManager defaultManager] fileExistsAtPath:terminalPath]) {
        XCTSkip(@"Terminal.app is not in /System/Applications on this system");
    }
    QSFileSystemObjectHandler *handler = [[QSFileSystemObjectHandler alloc] init];
    QSObject *object = [QSObject fileObjectWithPath:terminalPath];
    XCTAssertEqualObjects([handler detailsOfObject:object], @"/Applications/Utilities/Terminal.app");
    XCTAssertEqualObjects([[handler parentOfObject:object] singleFilePath], @"/System/Applications/Utilities");

    // ...but paths inside their bundles are not remapped
    NSString *interiorPath = [terminalPath stringByAppendingPathComponent:@"Contents/Info.plist"];
    object = [QSObject fileObjectWithPath:interiorPath];
    XCTAssertEqualObjects([handler detailsOfObject:object], interiorPath);
}

- (void)testOrdinarySymlinksKeepAliasBehavior
{
    NSString *targetPath = @"/System/Applications/Utilities/Terminal.app";
    if (![[NSFileManager defaultManager] fileExistsAtPath:targetPath]) {
        XCTSkip(@"Terminal.app is not in /System/Applications on this system");
    }
    NSString *linkPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"qs_test_terminal_link.app"];
    [[NSFileManager defaultManager] removeItemAtPath:linkPath error:nil];
    NSError *error = nil;
    XCTAssertTrue([[NSFileManager defaultManager] createSymbolicLinkAtPath:linkPath withDestinationPath:targetPath error:&error], @"%@", error);

    QSObject *object = [QSObject fileObjectWithPath:linkPath];
    XCTAssertTrue([object isAlias], @"A user-made symlink should still be seen as an alias");
    XCTAssertFalse([object isApplication]);
    QSFileSystemObjectHandler *handler = [[QSFileSystemObjectHandler alloc] init];
    XCTAssertEqualObjects([handler detailsOfObject:object], @"/Applications/Utilities/Terminal.app");

    [[NSFileManager defaultManager] removeItemAtPath:linkPath error:nil];
}

- (void)testFileObject
{
    NSString *path;
    if (@available(macOS 12, *)) {
        path = @"/System/Applications/TextEdit.app";
    } else {
        path = @"/Applications/TextEdit.app";
    }

    QSObject *object = [QSObject fileObjectWithPath:path];
    XCTAssertEqualObjects([object objectForType:QSFilePathType], path, @"");
    XCTAssertEqualObjects([object singleFilePath], path, @"");
    XCTAssertTrue([object isApplication], @"%@ should be seen as an application.", [object displayName]);
    XCTAssertTrue([object isDirectory], @"%@ should be seen as a directory.", [object displayName]);
    XCTAssertFalse([object isFolder], @"%@ should not be seen as a folder.", [object displayName]);
    XCTAssertEqualObjects([object fileExtension], @"app", @"");
    XCTAssertEqualObjects([object fileUTI], @"com.apple.application-bundle", @"");
}


@end
