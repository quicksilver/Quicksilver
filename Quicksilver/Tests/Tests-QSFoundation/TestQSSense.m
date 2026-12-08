//
//  TestQSSense.m
//  Quicksilver
//
//  Created by Etienne on 15/04/2017.
//
//

#import <XCTest/XCTest.h>
#import "QSSense.h"

// Keep the CF operations as an independent oracle for the ASCII C scorer,
// including the historical choice to omit masks for transliterated matches.
static CGFloat QSReferenceCFScore(NSString *string, NSString *abbreviation, NSMutableIndexSet *mask) {
    CFStringRef str = (__bridge CFStringRef)string, abbr = (__bridge CFStringRef)abbreviation;
    CGFloat score = QSScoreForAbbreviationWithRanges(str, abbr, mask,
                                                    CFRangeMake(0, string.length), CFRangeMake(0, abbreviation.length));
    if (!score) {
        NSMutableString *latin = [string mutableCopy];
        CFStringTransform((__bridge CFMutableStringRef)latin, nil, kCFStringTransformToLatin, false);
        if (![string isEqualToString:latin]) {
            score = QSScoreForAbbreviationWithRanges((__bridge CFStringRef)latin, abbr, nil,
                                                     CFRangeMake(0, latin.length), CFRangeMake(0, abbreviation.length));
        }
    }
    return score;
}

@interface TestQSSense : XCTestCase

@end

@implementation TestQSSense

- (void)assertPreparedString:(NSString *)string abbreviation:(NSString *)abbreviation {
    NSMutableIndexSet *expectedMask = [NSMutableIndexSet indexSet], *actualMask = [NSMutableIndexSet indexSet];
    CGFloat expected = QSReferenceCFScore(string, abbreviation, expectedMask);
    QSPreparedAbbreviation *prepared = QSPrepareAbbreviation((__bridge CFStringRef)abbreviation);
    XCTAssertEqual(QSScoreForPreparedAbbreviation((__bridge CFStringRef)string, prepared, actualMask), expected,
                   @"score for %@ / %@", string, abbreviation);
    XCTAssertEqualObjects(actualMask, expectedMask, @"mask for %@ / %@", string, abbreviation);
    XCTAssertEqual(QSScoreForPreparedAbbreviation((__bridge CFStringRef)string, prepared, nil), expected,
                   @"mask-free score for %@ / %@", string, abbreviation);
}

- (void)testPreparedASCIIScoresAndMasksMatchCoreFoundation {
    // Every printable ASCII character covers case, punctuation and separator
    // handling; generated subsequences exercise recursive grouping and ties.
    for (unichar character = 32; character <= 126; character++) {
        NSString *string = [NSString stringWithCharacters:&character length:1];
        for (unichar query = 32; query <= 126; query++) {
            [self assertPreparedString:string abbreviation:[NSString stringWithCharacters:&query length:1]];
        }
    }
    uint32_t state = 0x51b3a47u;
    NSString *alphabet = @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ._-/()[]!@#$%^&*+=,;:'\"<>?`~\\|";
    for (NSUInteger iteration = 0; iteration < 3000; iteration++) {
        @autoreleasepool {
            state = state * 1664525u + 1013904223u;
            NSUInteger length = state % 64;
            NSMutableString *string = [NSMutableString string], *query = [NSMutableString string];
            for (NSUInteger index = 0; index < length; index++) {
                state = state * 1664525u + 1013904223u;
                [string appendFormat:@"%C", [alphabet characterAtIndex:state % alphabet.length]];
            }
            if (iteration % 2) {
                for (NSUInteger index = 0; index < length && query.length < 8; index += 1 + state % 9) {
                    state = state * 1664525u + 1013904223u;
                    [query appendFormat:@"%C", [string characterAtIndex:index]];
                }
            } else {
                for (NSUInteger index = 0; index < iteration % 8; index++) {
                    state = state * 1664525u + 1013904223u;
                    [query appendFormat:@"%C", [alphabet characterAtIndex:state % alphabet.length]];
                }
            }
            [self assertPreparedString:string abbreviation:query];
        }
    }
}

- (void)testPreparedUnicodeControlsAndLongStringsUseEquivalentFallback {
    NSArray *strings = @[@"Crème Brûlée", @"東京", @"Καλημέρα", @"Istanbul", @"FILE", @"straße",
                         @"a\tb\nc", @"🙂 Search", @"Cafe\u0301",
                         [@"Long ASCII File Name " stringByPaddingToLength:2048 withString:@"Folder " startingAtIndex:0]];
    NSArray *queries = @[@"", @"cb", @"tokyo", @"kal", @"i", @"I", @"ss", @"abc", @"🙂", @"café", @"lfn",
                         [@"a" stringByPaddingToLength:300 withString:@"a" startingAtIndex:0]];
    for (NSString *string in strings) for (NSString *query in queries) [self assertPreparedString:string abbreviation:query];
}

- (void)testPreparedAbbreviationCopiesMutableQueryAndCanBeShared {
    NSMutableString *query = [@"fs" mutableCopy];
    QSPreparedAbbreviation *prepared = QSPrepareAbbreviation((__bridge CFStringRef)query);
    [query setString:@"zz"];
    NSString *string = @"File Search";
    CGFloat expected = QSReferenceCFScore(string, @"fs", nil);
    dispatch_apply(128, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t index) {
        XCTAssertEqual(QSScoreForPreparedAbbreviation((__bridge CFStringRef)string, prepared, nil), expected);
    });
}

- (void)testScoreSimple {
	CFStringRef str  = CFSTR("Test string");
	CGFloat score = 0;
	CGFloat prev_score = 0;
	// each abbreviation should score higher than the one before
	NSArray *testAbbreviations = @[
		@"ng", @"ts", @"tet", @"str", @"t",  @"te", @"tstr"
	];
	for (NSString *abbr in testAbbreviations) {
		score = QSScoreForAbbreviation(str, (__bridge CFStringRef)(abbr), nil);
		XCTAssertGreaterThanOrEqual(score, prev_score, @"score for %@ was not higher", abbr);
		prev_score = score;
	}
}

- (void)testScoreLongString {
	CFStringRef str = CFSTR("This is a really long test string for testing");
	CGFloat score = 0;
	CGFloat prev_score = 0;
	// each abbreviation should score higher than the one before
	NSArray *testAbbreviations = @[
		@"ng", @"testi", @"for", @"str", @"tstr", @"tet", @"te", @"ts", @"t"
	];
	for (NSString *abbr in testAbbreviations) {
		score = QSScoreForAbbreviation(str, (__bridge CFStringRef)(abbr), nil);
		NSLog(@"%@ %g", abbr, score);
		XCTAssertGreaterThanOrEqual(score, prev_score, @"score for %@ was not higher", abbr);
		prev_score = score;
	}
}

- (void)testLongString {
	CFStringRef str = CFSTR("This excellent string tells us an interesting story");
	CFRange strRange = CFRangeMake(0, 27); // tells^
	CFStringRef abbr = CFSTR("test");
	CFRange abbrRange = CFRangeMake(0, CFStringGetLength(abbr));
	CGFloat score = 0;
	const float ACC = 0.00001;
	const int STEP = 4;
	NSMutableIndexSet *indexes = [[NSMutableIndexSet alloc] init];
	NSIndexSet *results = nil;

	score = QSScoreForAbbreviationWithRanges(str, abbr, indexes, strRange, abbrRange);
	XCTAssertEqualWithAccuracy(score, 0.881481, ACC);
	results = [NSIndexSet indexSetFromArray:@[@(0), @(5), @(15), @(16)]];
	XCTAssertEqualObjects(indexes, results);

	strRange.length += STEP;
	indexes = [[NSMutableIndexSet alloc] init];
	score = QSScoreForAbbreviationWithRanges(str, CFSTR("testing"), indexes, strRange, CFRangeMake(0, 7));
	XCTAssertEqualWithAccuracy(score, 0.8737327, ACC);
	results = [NSIndexSet indexSetFromArray:@[@(0), @(5), @(15), @(16), @(18), @(19), @(20)]];
	XCTAssertEqualObjects(indexes, results);

	strRange.length += STEP;
	indexes = [[NSMutableIndexSet alloc] init];
	score = QSScoreForAbbreviationWithRanges(str, CFSTR("telling"), indexes, strRange, CFRangeMake(0, 7));
	XCTAssertEqualWithAccuracy(score, 0.674285, ACC);
	results = [NSIndexSet indexSetFromArray:@[@(0), @(8), @(9), @(10), @(18), @(19), @(20)]];
	XCTAssertEqualObjects(indexes, results);

	strRange.length = 51;
	indexes = [[NSMutableIndexSet alloc] init];
	score = QSScoreForAbbreviationWithRanges(str, CFSTR("history"), indexes, strRange, CFRangeMake(0, 7));
	XCTAssertEqualWithAccuracy(score, 0.383753, ACC);
	results = [NSIndexSet indexSetFromArray:@[@(1), @(2), @(3), @(47), @(48), @(49), @(50)]];
	XCTAssertEqualObjects(indexes, results);
}

- (void)testPerformance {
    [self measureBlock:^{
		CFStringRef str  = CFSTR("Test string");
		CFStringRef abbr = CFSTR("tsg");

		QSScoreForAbbreviationWithRanges(str, abbr, nil,
										 CFRangeMake(0, CFStringGetLength(str)),
										 CFRangeMake(0, CFStringGetLength(abbr)));
	}];
}

- (void)testPerformanceMicro {
	[self measureBlock:^{
		CFStringRef str  = CFSTR("This is a really long test string for testing");
		CFStringRef abbr = CFSTR("tsg");

		for (int i = 0; i <= 100000; i++) {
			QSScoreForAbbreviationWithRanges(str, abbr, nil,
											 CFRangeMake(0, CFStringGetLength(str)),
											 CFRangeMake(0, CFStringGetLength(abbr)));
		}
	}];
}

@end
