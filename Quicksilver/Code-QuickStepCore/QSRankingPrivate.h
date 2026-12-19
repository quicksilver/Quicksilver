// Internal ranking implementation shared by Core source files and its tests.
// This header is deliberately excluded from the framework's exported headers.
#pragma once

#import "QSBasicObject.h"
#import "QSLibrarian.h"
#import "QSMnemonics.h"
#import "QSRankedObject.h"

// These stamps never call the librarian, so object mutations can advance them
// while holding their own lock. They are not part of the framework's C ABI.
__attribute__((visibility("hidden"))) uint64_t QSCurrentRankingRevision(void);
__attribute__((visibility("hidden"))) uint64_t QSCurrentCatalogContentRevision(void);
__attribute__((visibility("hidden"))) void QSAdvanceRankingRevision(void);
__attribute__((visibility("hidden"))) void QSAdvanceMnemonicRevision(void);

// A private option key needs no exported global symbol.
#define QSRankingOmittedIdentifiers @"QSRankingOmittedIdentifiers"

@interface QSDefaultObjectRanker (SearchImplementation)
// Returns only job-owned results; nil means cancellation. Sorting accepts the
// private results produced here, rather than arbitrary QSRankedObject arrays.
+ (NSMutableArray *)rankedObjectsForAbbreviation:(NSString *)abbreviation options:(NSDictionary *)options cancellation:(BOOL (^)(void))isCancelled;
+ (BOOL)sortRankedObjects:(NSMutableArray *)objects cancellation:(BOOL (^)(void))isCancelled;
+ (id)immutableRankingSnapshotForStrings:(NSArray *)strings;
+ (BOOL)usesDefaultStringRanker;
+ (BOOL)canIndexRankingClassOfObject:(QSBasicObject *)object;
+ (NSString *)snapshotSortName:(QSRankedObject *)result;
+ (BOOL)hasBuiltInRankingAccessors:(QSBasicObject *)object;
+ (NSArray *)immutableCatalogStringsForObject:(QSBasicObject *)object;
@end

@interface QSBasicObject (SearchImplementation)
// Callers first verify built-in accessors; custom accessors use the legacy path.
- (NSArray *)qs_rankingStrings;
- (id)qs_backgroundRankingSnapshot;
- (void)qs_invalidateRankingSnapshot;
@end

@interface QSRankedObject (SearchImplementation)
- (QSRankedObject *)qs_rankingCopy;
@end

@interface QSMnemonics (SearchImplementation)
- (NSDictionary *)rankingSnapshot;
@end

@interface QSLibrarian (SearchImplementation)
- (void)scheduleCatalogSearchIndex;
@end
