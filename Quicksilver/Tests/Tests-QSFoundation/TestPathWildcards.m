//
//  TestPathWildcards.m
//  Quicksilver
//
//  Created by Henning Jungkurth on 21/2/12.
//  Copyright 2012 __MyCompanyName__. All rights reserved.
//

#import <XCTest/XCTest.h>
#import "NSString_BLTRExtensions.h"

@interface TestPathWildcards : XCTestCase {
	NSString *basePath;
}
@end

@implementation TestPathWildcards

-(void)setUp{
	basePath = [[NSBundle bundleForClass:[self class]] resourcePath];
}

-(void) testOneNonambiguousWildcard{
	NSString *unresolvedPath = [basePath stringByAppendingPathComponent:@"PathWildcardsData/*/testSubFolder1/testFile1.txt"];
	NSString *resolvedPath = [unresolvedPath stringByResolvingWildcardsInPath];
	NSString *correctPath = [basePath stringByAppendingPathComponent:@"PathWildcardsData/testFolder1/testSubFolder1/testFile1.txt"];
	
	XCTAssertTrue([resolvedPath isEqualToString:correctPath], @"Path not resolved correctly. Got %@ instead of %@", resolvedPath, correctPath);
}

-(void) testTwoNonambiguousWildcards{
	// documents issue #633
	NSString *unresolvedPath = [basePath stringByAppendingPathComponent:@"PathWildcardsData/*/*/testFile2.txt"];
	NSString *resolvedPath = [unresolvedPath stringByResolvingWildcardsInPath];
	NSString *correctPath = [basePath stringByAppendingPathComponent:@"PathWildcardsData/testFolder1/testSubFolder1/testFile2.txt"];
	
	XCTAssertTrue([resolvedPath isEqualToString:correctPath], @"Path not resolved correctly. Got %@ instead of %@", resolvedPath, correctPath);
}

-(void) testOneAmbiguousWildcard{
	// documents issue #633
	NSString *unresolvedPath = [basePath stringByAppendingPathComponent:@"PathWildcardsData/testFolder1/*/testFile1.txt"];
	NSString *resolvedPath = [unresolvedPath stringByResolvingWildcardsInPath];
	NSString *correctPath = [basePath stringByAppendingPathComponent:@"PathWildcardsData/testFolder1/testSubFolder1/testFile1.txt"];
	
	XCTAssertTrue([resolvedPath isEqualToString:correctPath], @"Path not resolved correctly. Got %@ instead of %@", resolvedPath, correctPath);
}

-(void) testNoWildcard{
	NSString *unresolvedPath = [basePath stringByAppendingPathComponent:@"PathWildcardsData"];
	NSString *resolvedPath = [unresolvedPath stringByResolvingWildcardsInPath];
	NSString *correctPath = [basePath stringByAppendingPathComponent:@"PathWildcardsData"];
	
	XCTAssertTrue([resolvedPath isEqualToString:correctPath], @"Path not resolved correctly. Got %@ instead of %@", resolvedPath, correctPath);
}

-(void) testStandardizingAndNoWildcard{
	NSString *unresolvedPath = @"~/Library";
	NSString *resolvedPath = [unresolvedPath stringByResolvingWildcardsInPath];
	NSString *correctPath = [@"~/Library" stringByStandardizingPath];
	
	XCTAssertTrue([resolvedPath isEqualToString:correctPath], @"Path not resolved correctly. Got %@ instead of %@", resolvedPath, correctPath);
}

-(void) testResolvedPathNotFound {
	// issue 814
	NSString *unresolvedPath = @"Contents/Resources/ExtraScripts/";
	NSString *resolvedPath = [unresolvedPath stringByResolvingWildcardsInPath];
	NSString *correctPath = unresolvedPath;

	XCTAssertTrue([resolvedPath isEqualToString:correctPath], @"Path not resolved correctly. Got %@ instead of %@", resolvedPath, correctPath);
}


@end

#import "NSFileManager_BLTRExtensions.h"

@interface QSDirectoryModificationTests : XCTestCase
@end
@implementation QSDirectoryModificationTests
- (void)testIncludedDirectoryAndSiblingDepth {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSArray *relative = @[@"", @"a", @"a/deep", @"b", @"b/deep"];
    NSDate *indexDate = [NSDate dateWithTimeIntervalSinceNow:-1000];
    NSDate *old = [indexDate dateByAddingTimeInterval:-100];
    NSDate *new = [indexDate dateByAddingTimeInterval:100];
    for (NSString *part in relative) {
        XCTAssertTrue([manager createDirectoryAtPath:[root stringByAppendingPathComponent:part] withIntermediateDirectories:YES attributes:nil error:NULL]);
    }
    [self addTeardownBlock:^{ [manager removeItemAtPath:root error:NULL]; }];
    for (NSString *part in relative) {
        [manager setAttributes:@{NSFileModificationDate:old} ofItemAtPath:[root stringByAppendingPathComponent:part] error:NULL];
    }
    [manager setAttributes:@{NSFileModificationDate:new} ofItemAtPath:[root stringByAppendingPathComponent:@"b/deep"] error:NULL];
    XCTAssertNil([manager path:root wasModifiedAfter:indexDate depth:1]);
    XCTAssertNil([manager path:root wasModifiedAfter:indexDate depth:2]);
    XCTAssertNotNil([manager path:root wasModifiedAfter:indexDate depth:3]);
    XCTAssertNotNil([manager path:root wasModifiedAfter:indexDate depth:-1]);
}
- (void)testMissingRootIsUntrusted {
    NSString *missing = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    XCTAssertNotNil([NSFileManager.defaultManager path:missing wasModifiedAfter:[NSDate date] depth:1]);
}
@end
