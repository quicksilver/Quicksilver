//
// QSObjectRanker.m
// Quicksilver
//
// Created by Alcor on 1/28/05.
// Copyright 2005 Blacktree. All rights reserved.
//

#import "QSObjectRanker.h"
#import "QSCatalogSearchIndex.h"
#import "QSStringRanker.h"

#import "QSRankedObject.h"
#import "QSMnemonics.h"
#import "QSObject.h"

#import "QSRegistry.h"
#import "QSLibrarian.h"
#import <QSFoundation/QSSense.h>
#import <objc/runtime.h>
#import <stdatomic.h>

static atomic_uint_fast64_t QSRankingRevision = 1;
uint64_t QSCurrentRankingRevision(void) { return atomic_load_explicit(&QSRankingRevision, memory_order_acquire); }
static atomic_uint_fast64_t QSCatalogContentRevision = 1;
uint64_t QSCurrentCatalogContentRevision(void) { return atomic_load_explicit(&QSCatalogContentRevision, memory_order_acquire); }
void QSAdvanceMnemonicRevision(void) { atomic_fetch_add_explicit(&QSRankingRevision, 1, memory_order_release); }
void QSAdvanceRankingRevision(void) {
    atomic_fetch_add_explicit(&QSCatalogContentRevision, 1, memory_order_release);
    QSAdvanceMnemonicRevision();
}

static NSString * const QSRankingUsageSnapshot = @"QSRankingUsageSnapshot";
static NSString * const QSRankingMinimumSnapshot = @"QSRankingMinimumSnapshot";

@class QSBackgroundRankedObject;

@interface QSBuiltInRankingQuery : NSObject {
@public
    NSString *abbreviation;
    QSPreparedAbbreviation *preparedAbbreviation;
    NSArray *explicitMnemonics;
    NSDictionary *usageByIdentifier;
    BOOL mnemonicsOnly;
    BOOL usePureString;
    CGFloat minimumScore;
}
@end
@implementation QSBuiltInRankingQuery
@end

@interface QSDefaultObjectRanker ()
- (instancetype)initWithImmutableStrings:(NSArray *)strings;
- (QSBackgroundRankedObject *)rankSource:(QSBasicObject *)source name:(NSString *)name
                             identifier:(NSString *)identifier sortKey:(NSData *)sortKey
                                  query:(QSBuiltInRankingQuery *)query;
@end

// A descriptor contains only immutable strings and private, read-only built-in
// string rankers. It deliberately does not retain its source catalog object.
@interface QSImmutableRankingObject : NSObject {
@public
    NSArray *_strings;
    QSDefaultObjectRanker *_objectRanker;
    NSData *_asciiSortKey;
}
@end
@implementation QSImmutableRankingObject
- (NSString *)name { return _strings[0] == NSNull.null ? nil : _strings[0]; }
- (NSString *)identifier { return _strings[3] == NSNull.null ? nil : _strings[3]; }
@end

@interface QSBackgroundRankedObject : QSRankedObject {
@public
    NSData *_asciiSortKey;
    const unsigned char *_sortBytes;
    NSUInteger _sortLength;
}
@property (copy) NSString *sortName;
@property BOOL legacyComparison;
@property (strong) QSRankedObject *legacyResult;
@end
@implementation QSBackgroundRankedObject
@end

static BOOL QSRankingCancelled(BOOL (^isCancelled)(void)) { return isCancelled && isCancelled(); }

static NSArray *QSCopyRankedCandidates(NSArray *candidates, BOOL (^isCancelled)(void)) {
    NSMutableArray *copies = [NSMutableArray arrayWithCapacity:candidates.count];
    for (id candidate in candidates) {
        if (QSRankingCancelled(isCancelled)) return nil;
        [copies addObject:[candidate isKindOfClass:QSRankedObject.class] ? [candidate qs_rankingCopy] : candidate];
    }
    return [copies copy];
}

static CGFloat QSScoreIncludingUsage(CGFloat score, NSString *abbreviation, NSDictionary *usage) {
    if (!usage.count) return score;
    NSUInteger count = 0;
    if (abbreviation.length) {
        count = [usage[abbreviation] integerValue];
    } else {
        for (NSString *key in usage) count += [usage[key] integerValue];
    }
    if (count) return score + (1.0 - 1.0 / (count + 1.0));
    if (abbreviation.length) {
        for (NSString *key in usage) {
            if (prefixCompare(key, abbreviation) == NSOrderedSame) {
                score += (1 - 1 / [usage[key] doubleValue]) / 4;
            }
        }
    }
    return score;
}

static void QSPerformRankingOnMain(dispatch_block_t block) {
    __block NSException *failure;
    dispatch_block_t protectedBlock = ^{
        @try { block(); }
        @catch (NSException *exception) { failure = exception; }
    };
    if (NSThread.isMainThread) protectedBlock();
    else dispatch_sync(dispatch_get_main_queue(), protectedBlock);
    if (failure) @throw failure;
}

static BOOL QSHasBuiltInRankingAccessors(QSBasicObject *object) {
    Class objectClass = [object class];
    Class accessorClass = [object isKindOfClass:QSObject.class] ? QSObject.class : QSBasicObject.class;
    SEL selectors[] = {@selector(name), @selector(label), @selector(identifier), @selector(additionalSearchContext), @selector(qs_rankingStrings)};
    for (NSUInteger index = 0; index < sizeof(selectors) / sizeof(selectors[0]); index++) {
        if (class_getMethodImplementation(objectClass, selectors[index]) != class_getMethodImplementation(accessorClass, selectors[index])) return NO;
    }
    SEL rankingSelectors[] = {@selector(getRanker), @selector(ranker), @selector(nameCompare:), @selector(qs_backgroundRankingSnapshot)};
    for (NSUInteger index = 0; index < sizeof(rankingSelectors) / sizeof(rankingSelectors[0]); index++) {
        if (class_getMethodImplementation(objectClass, rankingSelectors[index]) != class_getMethodImplementation(QSBasicObject.class, rankingSelectors[index])) return NO;
    }
    return YES;
}

static QSBackgroundRankedObject *QSCopyBackgroundResult(QSRankedObject *result, QSBasicObject *source, NSString *name, BOOL legacyComparison) {
    if (!result) return nil;
    QSBackgroundRankedObject *copy = [[QSBackgroundRankedObject alloc] initWithObject:source matchString:[result.rankedString copy] order:result.order score:result.score];
    copy.sortName = name;
    copy.legacyComparison = legacyComparison;
    return copy;
}

static QSRankedObject *QSLegacyScoreObject(id candidate, NSString *abbreviation, NSDictionary *options) {
    id<QSObjectRanker> ranker = (id)[candidate ranker];
    if ([(id)ranker isKindOfClass:QSDefaultObjectRanker.class]) {
        typedef QSRankedObject * (*ScoreIMP)(id, SEL, QSBasicObject *, NSString *, NSDictionary *);
        ScoreIMP implementation = (ScoreIMP)[QSDefaultObjectRanker instanceMethodForSelector:@selector(rankedObject:forAbbreviation:options:)];
        return implementation(ranker, @selector(rankedObject:forAbbreviation:options:), candidate, abbreviation, options);
    }
    return [(id)ranker respondsToSelector:@selector(rankedObject:forAbbreviation:options:)] ? [ranker rankedObject:candidate forAbbreviation:abbreviation options:options] : nil;
}

static BOOL QSNeedsLegacyNameComparison(QSBasicObject *source) {
    return class_getMethodImplementation([source class], @selector(nameCompare:)) != class_getMethodImplementation(QSBasicObject.class, @selector(nameCompare:));
}

static QSBackgroundRankedObject *QSCopyLegacyResult(QSRankedObject *result) {
    if (!result) return nil;
    QSBasicObject *target = result.object;
    BOOL customComparison = QSNeedsLegacyNameComparison(target) ||
        class_getMethodImplementation(result.class, @selector(scoreCompare:)) != class_getMethodImplementation(QSRankedObject.class, @selector(scoreCompare:)) ||
        class_getMethodImplementation(result.class, @selector(nameCompare:)) != class_getMethodImplementation(QSRankedObject.class, @selector(nameCompare:));
    QSBackgroundRankedObject *copy = QSCopyBackgroundResult(result, target, [target name], customComparison);
    copy.legacyResult = result;
    return copy;
}

static NSData *QSPrintableASCIISortKey(NSString *name) {
    char bytes[256];
    NSUInteger length = name.length;
    if (!length || length >= sizeof(bytes) ||
        ![name getCString:bytes maxLength:sizeof(bytes) encoding:NSASCIIStringEncoding]) return nil;
    for (NSUInteger index = 0; index < length; index++) {
        unsigned char character = bytes[index];
        if (character < 0x20 || character > 0x7e) return nil;
        if (character >= 'A' && character <= 'Z') bytes[index] += 'a' - 'A';
    }
    return [NSData dataWithBytes:bytes length:length];
}

static NSComparisonResult QSCompareBackgroundResults(QSBackgroundRankedObject * __unsafe_unretained left,
                                                     QSBackgroundRankedObject * __unsafe_unretained right,
                                                     BOOL (^isCancelled)(void)) {
    if (!left.legacyComparison && !right.legacyComparison) {
        if (left->order != right->order) return left->order < right->order ? NSOrderedAscending : NSOrderedDescending;
        if (left->score != right->score) return left->score > right->score ? NSOrderedAscending : NSOrderedDescending;
        if (left->_sortBytes && right->_sortBytes) {
            // For printable ASCII, the ordinary case-insensitive comparison
            // is lexical comparison of the folded bytes.
            NSUInteger length = MIN(left->_sortLength, right->_sortLength);
            int order = memcmp(left->_sortBytes, right->_sortBytes, length);
            if (order) return order < 0 ? NSOrderedAscending : NSOrderedDescending;
            if (left->_sortLength == right->_sortLength) return NSOrderedSame;
            return left->_sortLength < right->_sortLength ? NSOrderedAscending : NSOrderedDescending;
        }
        return [left.sortName caseInsensitiveCompare:right.sortName];
    }
    __block NSComparisonResult result = NSOrderedSame;
    QSPerformRankingOnMain(^{
        if (!QSRankingCancelled(isCancelled)) result = [(left.legacyResult ?: left) scoreCompare:(right.legacyResult ?: right)];
    });
    return result;
}

Class QSCurrentStringRanker = nil;

typedef QSRankedObject * (*QSScoreForObjectIMP) (id instance, SEL selector, QSBasicObject *object, NSString *anAbbreviation, NSDictionary *options);

@implementation QSDefaultObjectRanker
+ (void)initialize {
    NSString *className = [[NSUserDefaults standardUserDefaults] stringForKey:@"QSStringRankers"];
    [self setDefaultStringRanker:className];
}

+ (BOOL)setDefaultStringRanker:(NSString *)className {
    Class rankerClass = NSClassFromString(className);

    if (!rankerClass) {
        // ok, maybe the bundle wasn't loaded right away, let's try to load it now
        NSBundle *rankerBundle = [QSReg bundleForClassName:className];
        if (rankerBundle && [rankerBundle load]) {
            rankerClass = NSClassFromString(className);
        }
    }

    if (!rankerClass) {
        QSShowNotifierWithAttributes([NSDictionary dictionaryWithObjectsAndKeys:NSLocalizedString(@"Ranker Changed", nil), QSNotifierTitle, NSLocalizedString(@"Could not load preferred string ranker. Switching to default", nil), QSNotifierText, [QSResourceManager imageNamed:kQSBundleID], QSNotifierIcon, nil]);
        className = @"QSDefaultStringRanker";
        rankerClass = NSClassFromString(className);
        if (!rankerClass) {
            [NSException raise:NSInternalInconsistencyException format:@"No %@ class found !", className];
        }
    }

    if ([rankerClass instancesRespondToSelector:@selector(scoreForAbbreviation:)]) {
        @synchronized(QSDefaultObjectRanker.class) {
        QSCurrentStringRanker = rankerClass;
        QSAdvanceRankingRevision();
        }
        return YES;
    }
    return NO;
}

+ (id)rankerForObject:(QSBasicObject *)object {
	return [[self alloc] initWithObject:object];
}

NSString *QSRankingMnemonicsOnly = @"QSRankingMnemonicsOnly";   // BOOL
NSString *QSRankingObjectsInSet = @"QSRankingObjectsInSet";     // NSArray
NSString *QSRankingContext = @"QSRankingContext";               // NSString, unused ?
NSString *QSRankingUsePureString = @"QSRankingUsePureString";   // BOOL
NSString *QSRankingIncludeOmitted = @"QSRankingIncludeOmitted"; // BOOL

NSString *QSRankingAbbreviationMnemonics = @"QSRankingAbbreviationMnemonics"; // NSArray (internal)

+ (BOOL)usesDefaultStringRanker {
    @synchronized(QSDefaultObjectRanker.class) { return QSCurrentStringRanker == QSDefaultStringRanker.class; }
}

+ (BOOL)canIndexRankingClassOfObject:(QSBasicObject *)object {
    Class cls = object.class;
    for (NSString *name in @[@"getRanker", @"ranker", @"nameCompare:"]) {
        SEL selector = NSSelectorFromString(name);
        if (class_getMethodImplementation(cls, selector) != class_getMethodImplementation(QSBasicObject.class, selector)) return NO;
    }
    return YES;
}

+ (NSString *)snapshotSortName:(QSRankedObject *)result {
    return ((QSBackgroundRankedObject *)result).sortName;
}

+ (BOOL)hasBuiltInRankingAccessors:(QSBasicObject *)object {
    return QSHasBuiltInRankingAccessors(object);
}

+ (NSArray *)immutableCatalogStringsForObject:(QSBasicObject *)object {
    QSImmutableRankingObject *snapshot = [object qs_backgroundRankingSnapshot];
    return snapshot ? snapshot->_strings : nil;
}

+ (id)immutableRankingSnapshotForStrings:(NSArray *)strings {
    QSImmutableRankingObject *snapshot = [[QSImmutableRankingObject alloc] init];
    snapshot->_strings = [strings copy];
    snapshot->_asciiSortKey = QSPrintableASCIISortKey(snapshot.name);
    snapshot->_objectRanker = [[self alloc] initWithImmutableStrings:strings];
    return snapshot;
}

- (instancetype)initWithImmutableStrings:(NSArray *)strings {
    if ((self = [super init])) {
        if (strings[0] != NSNull.null) nameRanker = [[QSDefaultStringRanker alloc] initWithString:strings[0]];
        if (strings[1] != NSNull.null && ![strings[1] isEqual:strings[0]]) labelRanker = [[QSDefaultStringRanker alloc] initWithString:strings[1]];
        if (strings[2] != NSNull.null) cacheRanker = [[QSDefaultStringRanker alloc] initWithString:strings[2]];
    }
    return self;
}

+ (NSMutableArray *)rankedObjectsForAbbreviation:(NSString *)anAbbreviation options:(NSDictionary *)anOptions cancellation:(BOOL (^)(void))isCancelled {
    if (QSRankingCancelled(isCancelled)) return nil;
    anAbbreviation = [anAbbreviation copy] ?: @"";
    NSArray *candidates = anOptions[QSRankingObjectsInSet] ?: @[];
    NSDictionary *mnemonics = [QSMnemonics.sharedInstance rankingSnapshot];
    NSMutableDictionary *options = [anOptions mutableCopy];
    options[QSRankingObjectsInSet] = candidates;
    options[QSRankingUsageSnapshot] = mnemonics[@"implied"];
    options[QSRankingAbbreviationMnemonics] = mnemonics[@"abbreviation"][anAbbreviation] ?: @[];
    options[QSRankingMinimumSnapshot] = @(QSMinScore);
    BOOL includeOmitted = [options[QSRankingIncludeOmitted] boolValue];
    NSSet *omitted = options[QSRankingOmittedIdentifiers] ?: [NSSet set];
    __block BOOL builtInStringRanker;
    @synchronized(QSDefaultObjectRanker.class) { builtInStringRanker = QSCurrentStringRanker == QSDefaultStringRanker.class; }

    // Preserve custom ranker contracts on the main thread. In particular, do
    // not construct plugin rankers while taking snapshots on a worker.
    if (!builtInStringRanker) {
        NSArray *privateCandidates = QSCopyRankedCandidates(candidates, isCancelled);
        if (!privateCandidates) return nil;
        options[QSRankingObjectsInSet] = privateCandidates;
        NSMutableArray *results = [NSMutableArray array];
        for (NSUInteger start = 0; start < privateCandidates.count; start += 32) {
            if (QSRankingCancelled(isCancelled)) return nil;
            NSUInteger end = MIN(start + 32, privateCandidates.count);
            QSPerformRankingOnMain(^{
            for (NSUInteger index = start; index < end; index++) {
                if (QSRankingCancelled(isCancelled)) return;
                id candidate = privateCandidates[index];
                QSBasicObject *source = [candidate isKindOfClass:QSRankedObject.class] ? [candidate object] : candidate;
                NSString *identifier = [source identifier];
                if (!includeOmitted && identifier && [omitted containsObject:identifier]) continue;
                QSRankedObject *result = QSLegacyScoreObject(candidate, anAbbreviation, options);
                if (result) [results addObject:QSCopyLegacyResult(result)];
            }
            });
        }
        return QSRankingCancelled(isCancelled) ? nil : results;
    }

    QSBuiltInRankingQuery *query = [QSBuiltInRankingQuery new];
    query->abbreviation = anAbbreviation;
    query->explicitMnemonics = options[QSRankingAbbreviationMnemonics];
    query->usageByIdentifier = options[QSRankingUsageSnapshot];
    query->mnemonicsOnly = [options[QSRankingMnemonicsOnly] boolValue];
    if (!query->mnemonicsOnly) {
        query->preparedAbbreviation = QSPrepareAbbreviation((__bridge CFStringRef)anAbbreviation);
    }
    query->usePureString = [options[QSRankingUsePureString] boolValue];
    query->minimumScore = [options[QSRankingMinimumSnapshot] doubleValue];

    const NSUInteger batchSize = 512;
    NSUInteger batchCount = (candidates.count + batchSize - 1) / batchSize;
    NSMutableDictionary *batches = [NSMutableDictionary dictionaryWithCapacity:batchCount];
    NSMutableDictionary *legacyBatches = [NSMutableDictionary dictionary];
    NSObject *batchLock = [[NSObject alloc] init];
    __block NSException *batchFailure;
    dispatch_apply(batchCount, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t batch) {
        @autoreleasepool {
            @try {
            @synchronized(batchLock) { if (batchFailure) return; }
            if (QSRankingCancelled(isCancelled)) return;
            NSMutableArray *matches = [NSMutableArray array];
            NSMutableArray<NSNumber *> *legacyIndices = [NSMutableArray array];
            Class previousClass = Nil;
            BOOL builtInAccessors = NO;
            NSUInteger end = MIN(candidates.count, (batch + 1) * batchSize);
            for (NSUInteger index = batch * batchSize; index < end; index++) {
                if ((index & 15) == 0 && QSRankingCancelled(isCancelled)) return;
                if ((index & 127) == 0) { @synchronized(batchLock) { if (batchFailure) return; } }
                id candidate = candidates[index];
                QSBasicObject *source = [candidate isKindOfClass:QSRankedObject.class] ? [candidate object] : candidate;
                if ([source class] != previousClass) {
                    previousClass = [source class];
                    builtInAccessors = QSHasBuiltInRankingAccessors(source);
                }
                QSImmutableRankingObject *snapshot = builtInAccessors ? [source qs_backgroundRankingSnapshot] : nil;
                if (!snapshot) { [legacyIndices addObject:@(index)]; continue; }
                NSString *identifier = snapshot.identifier;
                if (!includeOmitted && identifier && [omitted containsObject:identifier]) continue;
                QSBackgroundRankedObject *match = [snapshot->_objectRanker rankSource:source
                    name:snapshot.name identifier:identifier sortKey:snapshot->_asciiSortKey query:query];
                if (match) [matches addObject:match];
            }
            @synchronized(batchLock) {
                batches[@(batch)] = matches;
                if (legacyIndices.count) legacyBatches[@(batch)] = legacyIndices;
            }
            } @catch (NSException *exception) {
                @synchronized(batchLock) { if (!batchFailure) batchFailure = exception; }
            }
        }
    });
    if (batchFailure) @throw batchFailure;
    if (QSRankingCancelled(isCancelled)) return nil;
    NSMutableArray *results = [NSMutableArray array];
    NSMutableArray<NSNumber *> *legacyIndices = [NSMutableArray array];
    for (NSUInteger batch = 0; batch < batchCount; batch++) {
        if (QSRankingCancelled(isCancelled)) return nil;
        [results addObjectsFromArray:batches[@(batch)] ?: @[]];
        [legacyIndices addObjectsFromArray:legacyBatches[@(batch)] ?: @[]];
    }
    if (legacyIndices.count) {
        // A plugin can inspect its entire option set. Give it private wrappers
        // while the built-in path can safely read result identities in place.
        NSArray *privateCandidates = QSCopyRankedCandidates(candidates, isCancelled);
        if (!privateCandidates) return nil;
        options[QSRankingObjectsInSet] = privateCandidates;
        for (NSUInteger start = 0; start < legacyIndices.count; start += 32) {
            if (QSRankingCancelled(isCancelled)) return nil;
            NSUInteger end = MIN(start + 32, legacyIndices.count);
            QSPerformRankingOnMain(^{
                for (NSUInteger index = start; index < end; index++) {
                    if (QSRankingCancelled(isCancelled)) return;
                    id candidate = privateCandidates[legacyIndices[index].unsignedIntegerValue];
                    QSBasicObject *source = [candidate isKindOfClass:QSRankedObject.class] ? [candidate object] : candidate;
                    NSString *identifier = [source identifier];
                    if (!includeOmitted && identifier && [omitted containsObject:identifier]) continue;
                    QSRankedObject *match = QSLegacyScoreObject(candidate, anAbbreviation, options);
                    if (match) [results addObject:QSCopyLegacyResult(match)];
                }
            });
        }
    }
    return QSRankingCancelled(isCancelled) ? nil : results;
}

typedef struct {
    QSBackgroundRankedObject * __unsafe_unretained result;
    NSUInteger originalIndex;
} QSRankingSortEntry;

+ (BOOL)sortRankedObjects:(NSMutableArray *)objects cancellation:(BOOL (^)(void))isCancelled {
    NSUInteger count = objects.count;
    if (count < 2) return !QSRankingCancelled(isCancelled);
    QSRankingSortEntry *source = calloc(count, sizeof(*source));
    QSRankingSortEntry *target = calloc(count, sizeof(*target));
    if (!source || !target) {
        free(source);
        free(target);
        return NO;
    }

    // The input array owns every result until the sorted array takes ownership.
    // C buffers avoid retaining and releasing every result at every merge level.
    @try {
        for (NSUInteger i = 0; i < count; i++) {
            if ((i & 255) == 0 && QSRankingCancelled(isCancelled)) return NO;
            source[i] = (QSRankingSortEntry){objects[i], i};
        }

        const NSUInteger runSize = 2048;
        for (NSUInteger start = 0; start < count; start += runSize) {
            if (QSRankingCancelled(isCancelled)) return NO;
            NSUInteger runCount = MIN(runSize, count - start);
            qsort_b(source + start, runCount, sizeof(*source), ^int(const void *first, const void *second) {
                const QSRankingSortEntry *left = first;
                const QSRankingSortEntry *right = second;
                NSComparisonResult order = QSCompareBackgroundResults(left->result, right->result, isCancelled);
                if (order != NSOrderedSame) return order < 0 ? -1 : 1;
                if (left->originalIndex == right->originalIndex) return 0;
                return left->originalIndex < right->originalIndex ? -1 : 1;
            });
        }
        for (NSUInteger width = runSize; width < count; width *= 2) {
            for (NSUInteger start = 0; start < count; start += width * 2) {
                NSUInteger middle = MIN(start + width, count);
                NSUInteger end = MIN(start + width * 2, count);
                NSUInteger left = start, right = middle;
                for (NSUInteger output = start; output < end; output++) {
                    if ((output & 63) == 0 && QSRankingCancelled(isCancelled)) return NO;
                    if (right == end || (left < middle &&
                        QSCompareBackgroundResults(source[left].result, source[right].result, isCancelled) <= NSOrderedSame)) {
                        target[output] = source[left++];
                    } else {
                        target[output] = source[right++];
                    }
                }
            }
            QSRankingSortEntry *swap = source;
            source = target;
            target = swap;
            if (width > count / 2) break;
        }
        NSMutableArray *sorted = [NSMutableArray arrayWithCapacity:count];
        for (NSUInteger i = 0; i < count; i++) {
            if ((i & 255) == 0 && QSRankingCancelled(isCancelled)) return NO;
            [sorted addObject:source[i].result];
        }
        if (QSRankingCancelled(isCancelled)) return NO;
        [objects setArray:sorted];
        return YES;
    } @finally {
        free(source);
        free(target);
    }
}

+ (NSMutableArray *)rankedObjectsForAbbreviation:(NSString *)anAbbreviation options:(NSDictionary *)anOptions {
    NSArray *abbreviationMnemonics = [[QSMnemonics sharedInstance] abbrevMnemonicsForString:anAbbreviation];

    NSMutableDictionary *options = [anOptions mutableCopy];
    if (abbreviationMnemonics)
        [options setObject:abbreviationMnemonics forKey:QSRankingAbbreviationMnemonics];

    NSArray *objectsInSet = [options objectForKey:QSRankingObjectsInSet];
	NSMutableArray *rankObjects = [NSMutableArray arrayWithCapacity:[objectsInSet count]];

    BOOL includeOmitted = [[options objectForKey:QSRankingIncludeOmitted] boolValue];
    QSScoreForObjectIMP scoreForObjectIMP =
        (QSScoreForObjectIMP) [self instanceMethodForSelector:@selector(rankedObject:forAbbreviation:options:)];
    
    NSObject *lock = [[NSObject alloc] init];
    
    @autoreleasepool {
        [objectsInSet enumerateObjectsWithOptions:NSEnumerationConcurrent usingBlock:^(id thisObject, NSUInteger idx, BOOL *stop) {
            if (!includeOmitted && [[QSLibrarian sharedInstance] itemIsOmitted:thisObject]) return;
            
            id ranker = [thisObject ranker];
            
            QSRankedObject *rankedObject = nil;
            if ([ranker isKindOfClass:[QSDefaultObjectRanker class]]) {
                rankedObject = (*scoreForObjectIMP) (ranker, @selector(rankedObject:forAbbreviation:options:),
                                                     thisObject, anAbbreviation, options);
            } else if ([ranker respondsToSelector:@selector(rankedObject:forAbbreviation:options:)]) {
                rankedObject = [ranker rankedObject:thisObject
                                    forAbbreviation:anAbbreviation
                                            options:options];
            }
            
            if (rankedObject) {
                @synchronized(lock) {
                    [rankObjects addObject:rankedObject];
                }
            }
        }];
    }
	return rankObjects;
}

+ (NSMutableArray *)rankedObjectsForAbbreviation:(NSString *)anAbbreviation inSet:(NSArray *)set inContext:(NSString *)context mnemonicsOnly:(BOOL)mnemonicsOnly {
    NSMutableDictionary *options = [NSMutableDictionary dictionary];
    if (set)
        [options setObject:set forKey:QSRankingObjectsInSet];
    if (context)
        [options setObject:context forKey:QSRankingContext];
    if (mnemonicsOnly)
        [options setObject:[NSNumber numberWithBool:mnemonicsOnly] forKey:QSRankingMnemonicsOnly];
    return [self rankedObjectsForAbbreviation:anAbbreviation options:options];
}

- (id)initWithObject:(QSBasicObject *)object {
	if (self = [super init]) {
        Class stringRankerClass;
        @synchronized(QSDefaultObjectRanker.class) { stringRankerClass = QSCurrentStringRanker; }
		nameRanker = nil;
		labelRanker = nil;
		cacheRanker = nil;
		if ([object name])
			nameRanker = [[stringRankerClass alloc] initWithString:[object name]];
		if ([object label] && ![[object label] isEqualToString:[object name]])
			labelRanker = [[stringRankerClass alloc] initWithString:[object label]];
		// Initialize cache ranker with additional search context (e.g., OCR text from images)
		id cacheContent = [object additionalSearchContext];
		if (cacheContent && [cacheContent isKindOfClass:[NSString class]])
			cacheRanker = [[stringRankerClass alloc] initWithString:(NSString *)cacheContent];
		usageMnemonics = [[QSMnemonics sharedInstance] objectMnemonicsForID:[object identifier]];
	}
	return self;
}

- (void)dealloc {
	usageMnemonics = nil;
	nameRanker = nil;
	labelRanker = nil;
	cacheRanker = nil;
}

- (NSString*)description {
    return [NSString stringWithFormat:@"%@ for object %@ with %lu mnemonics:\n%@", [super description], [nameRanker rankedString], (unsigned long)[usageMnemonics count], usageMnemonics];
}

- (NSString*)matchedStringForAbbreviation:(NSString*)anAbbreviation hitmask:(NSIndexSet **)hitmask inContext:(NSString *)context {
	if (!anAbbreviation) return nil;
    
	if (labelRanker && [labelRanker scoreForAbbreviation:anAbbreviation] > 0) {
		*hitmask = [labelRanker maskForAbbreviation:anAbbreviation];
		return [labelRanker rankedString];
	} else {
		*hitmask = [nameRanker maskForAbbreviation:anAbbreviation];
		return [nameRanker rankedString];
	}
	return nil;
}

static CGFloat QSScoreStringRanker(NSObject<QSStringRanker> *ranker, NSString *abbreviation,
                                  QSPreparedAbbreviation *prepared) {
    if (!prepared) return [ranker scoreForAbbreviation:abbreviation];
    return QSScoreForPreparedAbbreviation((__bridge CFStringRef)[ranker rankedString], prepared, nil);
}

- (CGFloat)baseScoreForAbbreviation:(NSString *)abbreviation prepared:(QSPreparedAbbreviation *)prepared
                             winner:(NSObject<QSStringRanker> * __autoreleasing *)winner {
    CGFloat score = QSScoreStringRanker(nameRanker, abbreviation, prepared);
    *winner = nameRanker;
    if (labelRanker) {
        CGFloat labelScore = QSScoreStringRanker(labelRanker, abbreviation, prepared);
        if (labelScore > score) {
            score = labelScore;
            *winner = labelRanker;
        }
    }
    if (cacheRanker) {
        CGFloat cacheScore = QSScoreStringRanker(cacheRanker, abbreviation, prepared);
        if (cacheScore > score) {
            score = cacheScore;
            *winner = cacheRanker;
        }
    }
    return score;
}

- (QSBackgroundRankedObject *)rankSource:(QSBasicObject *)source name:(NSString *)name
                             identifier:(NSString *)identifier sortKey:(NSData *)sortKey
                                  query:(QSBuiltInRankingQuery *)query {
    if (!nameRanker) return nil;
    NSObject<QSStringRanker> *winner = nil;
    CGFloat score = query->mnemonicsOnly ? 1.0 : [self baseScoreForAbbreviation:query->abbreviation prepared:query->preparedAbbreviation winner:&winner];
    NSInteger order = NSNotFound;
    if (score && (!query->usePureString || query->mnemonicsOnly) && identifier) {
        if (query->explicitMnemonics.count) order = [query->explicitMnemonics indexOfObject:identifier];
        if (query->usageByIdentifier.count) {
            score = QSScoreIncludingUsage(score, query->abbreviation, query->usageByIdentifier[identifier]);
        }
    }
    if (!(score > query->minimumScore)) return nil;
    QSBackgroundRankedObject *result = [[QSBackgroundRankedObject alloc] initWithObject:source
        matchString:[winner rankedString] order:order score:score];
    result.sortName = name;
    result->_asciiSortKey = sortKey;
    result->_sortBytes = sortKey.bytes;
    result->_sortLength = sortKey.length;
    return result;
}

- (QSRankedObject *)rankedObject:(QSBasicObject *)object forAbbreviation:(NSString *)abbreviation options:(NSDictionary *)options {
    if (!nameRanker) return nil;
    QSRankedObject *previous;
    if ([object isKindOfClass:QSRankedObject.class]) {
        previous = (QSRankedObject *)object;
        object = previous.object;
    }
    if (!abbreviation.length) abbreviation = @"";
    BOOL mnemonicsOnly = [options[QSRankingMnemonicsOnly] boolValue];
    BOOL usePureString = [options[QSRankingUsePureString] boolValue];
    NSObject<QSStringRanker> *winner = nil;
    CGFloat score = mnemonicsOnly ? 1.0 : [self baseScoreForAbbreviation:abbreviation prepared:nil winner:&winner];
    NSInteger order = NSNotFound;
    if (score && (!usePureString || mnemonicsOnly)) {
        NSString *identifier = [object identifier];
        NSArray *mnemonics = options[QSRankingAbbreviationMnemonics];
        if (identifier && mnemonics.count) order = [mnemonics indexOfObject:identifier];
        NSDictionary *usageSnapshot = options[QSRankingUsageSnapshot];
        NSDictionary *usage = usageSnapshot ? (identifier ? usageSnapshot[identifier] : nil) : usageMnemonics;
        score = QSScoreIncludingUsage(score, abbreviation, usage);
    }
    // Earlier ranked objects are reused only on the established synchronous path.
    previous.score = score;
    previous.order = order;
    NSNumber *minimumScore = options[QSRankingMinimumSnapshot];
    if (!(score > (minimumScore ? minimumScore.doubleValue : QSMinScore))) return nil;
    NSString *matchedString = [winner rankedString];
    if (previous) {
        previous.rankedString = matchedString;
        return previous;
    }
    return [[QSRankedObject alloc] initWithObject:object matchString:matchedString order:order score:score];
}

@end
