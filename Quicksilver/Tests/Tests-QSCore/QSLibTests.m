//
//  QSPathsTests.m
//  QSCoreTests
//
//  Created by Nathan Henrie on 2023-09-11.
//

#import <XCTest/XCTest.h>
#import "QSLibrarian.h"
#import "QSObject.h"
#import "QSRankedObject.h"
#import "../../Code-QuickStepCore/QSCatalogSearchIndex.h"
#import <stdatomic.h>


@interface QSLibrarian (IndexTests)
- (void)prepareCatalogSearchIndex;
- (QSCatalogSearchIndex *)currentCatalogSearchIndex;
@end

// Drive index preparation deterministically without touching the active catalog.
@interface QSIndexTestLibrarian : QSLibrarian
@end
@implementation QSIndexTestLibrarian
- (void)scheduleCatalogSearchIndex {}
- (void)writeCatalog:(id)sender {}
@end

@interface QSIdentityCheckingRanker : NSObject <QSObjectRanker>
@end

@implementation QSIdentityCheckingRanker
- (id)initWithObject:(QSBasicObject *)object { return [super init]; }
- (NSString *)matchedStringForAbbreviation:(NSString *)abbreviation hitmask:(NSIndexSet **)hitmask inContext:(NSString *)context {
    return nil;
}
- (QSRankedObject *)rankedObject:(QSBasicObject *)candidate forAbbreviation:(NSString *)abbreviation options:(NSDictionary *)options {
    NSArray *candidates = options[QSRankingObjectsInSet];
    if ([candidates indexOfObjectIdenticalTo:candidate] == NSNotFound) return nil;
    return (QSRankedObject *)candidate;
}
@end

@interface QSIdentityRankedObject : QSObject
@end

@implementation QSIdentityRankedObject
- (Class)getRanker { return QSIdentityCheckingRanker.class; }
@end

@interface QSLibTests : XCTestCase

@end

@implementation QSLibTests

-(void)testFail {
	// create an object and try to write it to the "TESTING" shelf
	
}
- (QSObject *)searchObjectNamed:(NSString *)name {
    QSObject *object = [QSObject new];
    [object setName:name];
    // An intentionally anonymous object can use the immutable built-in ranker.
    [object setIdentifier:nil];
    return object;
}

- (void)testInteractiveRankingMatchesLegacyAndLeavesEarlierResultsUntouched {
    QSLibrarian *librarian = [QSLibrarian sharedInstance];
    QSObject *first = [self searchObjectNamed:@"Alpha Planet"];
    QSObject *second = [self searchObjectNamed:@"Alphabet Soup"];
    QSObject *labelMatch = [self searchObjectNamed:@"Nominal"];
    [labelMatch setLabel:@"Álpine Label"];
    NSArray *objects = @[first, second, labelMatch, [self searchObjectNamed:@"Distractor"]];

    NSArray<QSRankedObject *> *prefix = [librarian scoredArrayForString:@"a" inSet:objects];
    NSArray *previousStrings = [prefix valueForKey:@"rankedString"];
    NSArray *previousScores = [prefix valueForKey:@"score"];
    NSArray *previousOrders = [prefix valueForKey:@"order"];
    NSArray<QSRankedObject *> *expected = [librarian scoredArrayForString:@"alp" inSet:objects];
    XCTAssertEqual(expected.count, 3u);

    XCTestExpectation *completed = [self expectationWithDescription:@"rank refinement on worker"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<QSRankedObject *> *actual = [librarian scoredArrayForString:@"alp" inSet:prefix
                                                             mnemonicsOnly:NO cancellation:^BOOL{ return NO; }];
        XCTAssertEqual(actual.count, expected.count);
        for (NSUInteger i = 0; i < MIN(actual.count, expected.count); i++) {
            XCTAssertEqual(actual[i].object, expected[i].object);
            XCTAssertEqual(actual[i].score, expected[i].score);
            XCTAssertEqual(actual[i].order, expected[i].order);
            XCTAssertEqualObjects(actual[i].rankedString, expected[i].rankedString);
            XCTAssertEqual([prefix indexOfObjectIdenticalTo:actual[i]], NSNotFound);
        }
        [completed fulfill];
    });
    [self waitForExpectationsWithTimeout:5 handler:nil];
    XCTAssertEqualObjects([prefix valueForKey:@"rankedString"], previousStrings);
    XCTAssertEqualObjects([prefix valueForKey:@"score"], previousScores);
    XCTAssertEqualObjects([prefix valueForKey:@"order"], previousOrders);
}

- (void)testInteractiveRankingInvalidatesCachedNameAndSupportsCancellation {
    QSLibrarian *librarian = [QSLibrarian sharedInstance];
    QSObject *object = [self searchObjectNamed:@"Alpha"];
    NSArray *objects = @[object];
    XCTAssertEqual([librarian scoredArrayForString:@"alpha" inSet:objects mnemonicsOnly:NO
                                      cancellation:^BOOL{ return NO; }].count, 1u);
    [object setName:@"Jade"];
    XCTAssertEqual([librarian scoredArrayForString:@"alpha" inSet:objects mnemonicsOnly:NO
                                      cancellation:^BOOL{ return NO; }].count, 0u);
    XCTAssertEqual([librarian scoredArrayForString:@"jade" inSet:objects mnemonicsOnly:NO
                                      cancellation:^BOOL{ return NO; }].count, 1u);

    __block atomic_uint checks = 0;
    XCTAssertNil([librarian scoredArrayForString:@"jade" inSet:objects mnemonicsOnly:NO
                                    cancellation:^BOOL{
        return atomic_fetch_add_explicit(&checks, 1, memory_order_relaxed) > 0;
    }]);
}

- (void)testCustomRankerReceivesTheCandidateFromItsOptions {
    QSObject *custom = [QSIdentityRankedObject new];
    custom.name = @"Custom object";
    QSRankedObject *wrapper = [[QSRankedObject alloc] initWithObject:custom
        matchString:@"Custom object" order:NSNotFound score:1];
    NSArray *candidates = @[[self searchObjectNamed:@"Other item"], wrapper];
    NSArray *matches = [QSLibrarian.sharedInstance scoredArrayForString:@"custom" inSet:candidates
        mnemonicsOnly:NO cancellation:^BOOL{ return NO; }];
    XCTAssertEqual(matches.count, 1U);
    XCTAssertEqual([(QSRankedObject *)matches.firstObject object], custom);
    XCTAssertNotEqual(matches.firstObject, wrapper);
}

- (void)testInteractiveRankingSortsAcrossMultipleRuns {
    const NSUInteger count = 5200;
    NSMutableArray<QSObject *> *candidates = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSString *> *expected = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        NSString *name = [NSString stringWithFormat:@"Item %04lu", (unsigned long)i];
        [expected addObject:name];
        [candidates addObject:[self searchObjectNamed:name]];
    }
    NSArray *reversed = candidates.reverseObjectEnumerator.allObjects;
    QSLibrarian *librarian = [QSLibrarian sharedInstance];
    NSArray *results = [librarian scoredArrayForString:@"item" inSet:reversed mnemonicsOnly:NO
                                        cancellation:^BOOL{ return NO; }];
    XCTAssertEqualObjects([results valueForKeyPath:@"object.name"], expected);
}

- (void)assertIndexedMatches:(NSArray *)actual equalTo:(NSArray *)reference {
    XCTAssertNotNil(actual);
    XCTAssertEqual(actual.count, reference.count);
    for (NSUInteger i = 0; i < MIN(actual.count, reference.count); i++) {
        QSRankedObject *a = actual[i], *b = reference[i];
        if (a.object != b.object || a.score != b.score || a.order != b.order ||
            ![a.rankedString isEqual:b.rankedString]) {
            XCTFail(@"Ranked result differs at index %lu", (unsigned long)i);
            break;
        }
    }
}

- (void)testIndexedCatalogAndRefinementMatchTheWorker {
    XCTSkipUnless([NSLocale.currentLocale.languageCode isEqual:@"en"], @"Printable ASCII acceleration requires an English locale");
    NSMutableArray *objects = [NSMutableArray array];
    for (NSUInteger i = 0; i < 4500; i++) {
        QSObject *obj = [self searchObjectNamed:[NSString stringWithFormat:@"File %04lu", (unsigned long)i]];
        if (!(i % 3)) obj.label = @"Final Draft";
        if (!(i % 7)) [obj setObject:@"File Room" forCache:kAdditionalSearchContext];
        [objects addObject:obj];
    }
    [objects addObject:[self searchObjectNamed:@"Filé"]];
    [objects addObject:[self searchObjectNamed:@"file 0000"]];
    QSObject *omitted = [self searchObjectNamed:@"File Cabinet"];
    omitted.identifier = @"QSIndexTest-Omitted";
    [objects addObject:omitted];
    NSSet *omissions = [NSSet setWithObject:omitted.identifier];
    BOOL (^keepGoing)(void) = ^BOOL{ return NO; };
    QSCatalogSearchIndex *index = [[QSCatalogSearchIndex alloc] initWithObjects:objects omitted:omissions cancellation:keepGoing];
    NSDictionary *options = @{QSRankingObjectsInSet:objects, QSRankingOmittedIdentifiers:omissions};
    NSMutableArray *reference = [QSDefaultObjectRanker rankedObjectsForAbbreviation:@"f" options:options cancellation:keepGoing];
    [QSDefaultObjectRanker sortRankedObjects:reference cancellation:keepGoing];
    NSMutableArray *actual = [index matchesForQuery:@"f" subset:nil options:options cancellation:keepGoing];
    [self assertIndexedMatches:actual equalTo:reference];
    NSArray *prefix = [actual copy];
    XCTAssertEqual(actual.firstObject, prefix.firstObject);
    [actual removeObjectAtIndex:0];
    XCTAssertEqual(actual.count + 1, prefix.count);
    XCTAssertEqualObjects(actual.firstObject, prefix[1]);
    NSMutableDictionary *refineOptions = [options mutableCopy];
    refineOptions[QSRankingIncludeOmitted] = @YES;
    refineOptions[QSRankingObjectsInSet] = reference;
    NSMutableArray *refined = [QSDefaultObjectRanker rankedObjectsForAbbreviation:@"fr" options:refineOptions cancellation:keepGoing];
    [QSDefaultObjectRanker sortRankedObjects:refined cancellation:keepGoing];
    [self assertIndexedMatches:[index matchesForQuery:@"fr" subset:prefix options:refineOptions cancellation:keepGoing] equalTo:refined];
    XCTAssertNil([index matchesForQuery:@"fr" subset:objects options:options cancellation:keepGoing]);
    XCTAssertNil([index matchesForQuery:@"f" subset:nil options:options cancellation:^BOOL{ return YES; }]);
    [QSLib removeObjectWithIdentifier:omitted.identifier];
}

- (void)testCatalogIndexTracksSmallMembershipChangesAndInvalidatesOnRename {
    XCTSkipUnless([NSLocale.currentLocale.languageCode isEqual:@"en"], @"Printable ASCII acceleration requires an English locale");
    QSIndexTestLibrarian *librarian = [QSIndexTestLibrarian new];
    NSMutableDictionary *objects = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < 4096; i++) {
        NSString *name = [NSString stringWithFormat:@"File %04lu", (unsigned long)i];
        objects[name] = [self searchObjectNamed:name];
    }
    librarian.objectDictionary = objects;
    [librarian prepareCatalogSearchIndex];
    XCTAssertNotNil(librarian.currentCatalogSearchIndex);
    BOOL (^keepGoing)(void) = ^BOOL{ return NO; };
    QSObject *added = [self searchObjectNamed:@"Zebra"];
    [librarian setIdentifier:@"test-new" forObject:added];
    XCTAssertNotNil(librarian.currentCatalogSearchIndex);
    NSArray *first = [librarian scoredArrayForString:@"zeb" inSet:nil mnemonicsOnly:NO cancellation:keepGoing];
    XCTAssertEqual([(QSRankedObject *)first.firstObject object], added);
    QSObject *replacement = [self searchObjectNamed:@"Zebrafish"];
    [librarian setIdentifier:@"test-new" forObject:replacement];
    NSArray *second = [librarian scoredArrayForString:@"zeb" inSet:nil mnemonicsOnly:NO cancellation:keepGoing];
    XCTAssertEqual(second.count, 1u);
    XCTAssertEqual([(QSRankedObject *)second.firstObject object], replacement);
    XCTAssertEqual([(QSRankedObject *)first.firstObject object], added);
    [librarian removeObjectWithIdentifier:@"test-new"];
    XCTAssertNotNil(librarian.currentCatalogSearchIndex);
    XCTAssertEqual([librarian scoredArrayForString:@"zeb" inSet:nil mnemonicsOnly:NO cancellation:keepGoing].count, 0u);
    QSObject *renamed = objects[@"File 0001"];
    renamed.name = @"Zebra";
    XCTAssertNil(librarian.currentCatalogSearchIndex);
    NSArray *latest = [librarian scoredArrayForString:@"zeb" inSet:nil mnemonicsOnly:NO cancellation:keepGoing];
    XCTAssertEqual([(QSRankedObject *)latest.firstObject object], renamed);
}

- (void)testCatalogResultsOutliveTheirCompiledIndex {
    XCTSkipUnless([NSLocale.currentLocale.languageCode isEqual:@"en"], @"Printable ASCII acceleration requires an English locale");
    QSObject *object = [self searchObjectNamed:@"Zebra"];
    NSArray *objects = @[object];
    NSDictionary *options = @{QSRankingObjectsInSet: objects};
    BOOL (^keepGoing)(void) = ^BOOL{ return NO; };
    __weak QSCatalogSearchIndex *retired;
    NSArray *results;
    @autoreleasepool {
        QSCatalogSearchIndex *index = [[QSCatalogSearchIndex alloc] initWithObjects:objects omitted:[NSSet set]
                                                                                    cancellation:keepGoing];
        retired = index;
        results = [[index matchesForQuery:@"z" subset:nil options:options cancellation:keepGoing] copy];
        XCTAssertNotNil(retired);
    }
    XCTAssertNil(retired);
    XCTAssertEqual([(QSRankedObject *)results.firstObject object], object);
    QSCatalogSearchIndex *replacement = [[QSCatalogSearchIndex alloc] initWithObjects:objects omitted:[NSSet set]
                                                                                       cancellation:keepGoing];
    XCTAssertNil([replacement matchesForQuery:@"ze" subset:results options:options cancellation:keepGoing]);
}

@end


