// Keep the immutable catalog text contiguous so a keypress does not have to
// lock every object, convert every name, or allocate every matching row.
#import "QSCatalogSearchIndex.h"
#import "QSLibrarian.h"
#import "QSMnemonics.h"
#import "QSObjectRanker.h"
#import "QSRankedObject.h"
#import <QSFoundation/QSSense.h>

typedef struct {
    uint32_t offset;
    uint16_t lengths[3]; // Name, label, additional context, in that order.
    uint32_t nameOrder;
    uint64_t characters;
} QSCatalogText;

typedef struct {
    double score;
    uint32_t row;
    uint32_t inputOrder;
    uint32_t specialResult; // Index plus one, zero for compact ASCII matches.
    uint8_t field;
} QSCatalogMatch;

@interface QSCatalogSearchIndex () {
    NSData *_text;
    NSData *_rows;
    NSArray *_strings;
    NSSet *_specialIDs;
    NSUInteger _incrementalChanges;
}
@end

// AppKit requests only the visible rows. Cache each wrapper on first access so
// its identity and any caller changes persist exactly as with a regular array.
@interface QSIndexedResults : NSArray {
@public
    NSArray *objects;
    NSData *entries;
    NSArray *specialResults;
    NSArray *strings;
    NSMutableDictionary *wrappers;
}
@end
@implementation QSIndexedResults
- (NSUInteger)count { return entries.length / sizeof(QSCatalogMatch); }
- (id)objectAtIndex:(NSUInteger)position {
    if (position >= self.count) [NSException raise:NSRangeException format:@"Catalog result index %lu out of bounds", (unsigned long)position];
    const QSCatalogMatch *match = (const QSCatalogMatch *)entries.bytes + position;
    if (match->specialResult) return specialResults[match->specialResult - 1];
    @synchronized(self) {
        NSNumber *key = @(position);
        QSRankedObject *wrapper = wrappers[key];
        if (!wrapper) {
            wrapper = [[QSRankedObject alloc] initWithObject:objects[match->row]
                matchString:strings[match->row][match->field] order:NSNotFound score:match->score];
            wrappers[key] = wrapper;
        }
        return wrapper;
    }
}
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

// Most callers only read the mutable results. Preserve the existing mutation
// contract (including sorting in the results window) with copy-on-write.
@interface QSMutableCatalogResults : NSMutableArray
@property (strong) QSIndexedResults *indexed;
@end
@implementation QSMutableCatalogResults {
    NSMutableArray *_edited;
}
- (NSUInteger)count { return _edited ? _edited.count : _indexed.count; }
- (id)objectAtIndex:(NSUInteger)i { return _edited ? _edited[i] : _indexed[i]; }
- (NSMutableArray *)editableResults {
    if (!_edited) {
        _edited = [NSMutableArray arrayWithArray:_indexed];
        _indexed = nil;
    }
    return _edited;
}
- (void)insertObject:(id)obj atIndex:(NSUInteger)i { [[self editableResults] insertObject:obj atIndex:i]; }
- (void)removeObjectAtIndex:(NSUInteger)i { [[self editableResults] removeObjectAtIndex:i]; }
- (void)replaceObjectAtIndex:(NSUInteger)i withObject:(id)obj { [[self editableResults] replaceObjectAtIndex:i withObject:obj]; }
- (void)addObject:(id)obj { [[self editableResults] addObject:obj]; }
- (void)removeLastObject { [[self editableResults] removeLastObject]; }
- (id)copyWithZone:(NSZone *)zone { return _edited ? [_edited copy] : _indexed; }
@end

// This is only a necessary-character filter. Collisions allow extra scoring
// but never discard a match. The exact scorer decides membership and score.
static uint64_t QSCharacterBit(unsigned char byte) {
    if (byte >= 'A' && byte <= 'Z') byte += 'a' - 'A';
    return UINT64_C(1) << (byte & 63);
}

static BOOL QSAppendSearchableText(NSArray *fields, NSMutableData *text, QSCatalogText *row) {
    if (!fields || fields[0] == NSNull.null || ![fields[0] length]) return NO;
    NSUInteger start = text.length;
    if (start > UINT32_MAX) return NO;
    row->offset = (uint32_t)start;
    for (NSUInteger f = 0; f < 3; f++) {
        NSString *s = fields[f];
        if (s == (id)NSNull.null || !s.length) continue;
        NSUInteger n = s.length;
        if (n > UINT16_MAX || text.length + n > UINT32_MAX) return NO;
        NSUInteger offset = text.length;
        [text increaseLengthBy:n];
        unsigned char *dest = (unsigned char *)text.mutableBytes + offset;
        NSUInteger used;
        if (![s getBytes:dest maxLength:n usedLength:&used encoding:NSASCIIStringEncoding options:0
                   range:NSMakeRange(0, n) remainingRange:NULL] || used != n) return NO;
        for (NSUInteger i = 0; i < n; i++) {
            if (dest[i] < 32 || dest[i] > 126) return NO;
            row->characters |= QSCharacterBit(dest[i]);
        }
        row->lengths[f] = (uint16_t)n;
    }
    return YES;
}

static int QSCompareNames(const QSCatalogText *a, const QSCatalogText *b, const unsigned char *text) {
    NSUInteger n = MIN(a->lengths[0], b->lengths[0]);
    for (NSUInteger i = 0; i < n; i++) {
        unsigned char x = text[a->offset + i], y = text[b->offset + i];
        if (x >= 'A' && x <= 'Z') x += 'a' - 'A';
        if (y >= 'A' && y <= 'Z') y += 'a' - 'A';
        if (x != y) return x < y ? -1 : 1;
    }
    return (int)a->lengths[0] - (int)b->lengths[0];
}

static NSMutableSet *QSMnemonicIdentifiers(void) {
    NSDictionary *mnemonics = [QSMnemonics.sharedInstance rankingSnapshot];
    NSMutableSet *identifiers = [NSMutableSet setWithArray:[mnemonics[@"implied"] allKeys]];
    for (NSArray *ids in [mnemonics[@"abbreviation"] allValues]) [identifiers addObjectsFromArray:ids];
    return identifiers;
}

@implementation QSCatalogSearchIndex
- (BOOL)coversCurrentMnemonics {
    return [QSMnemonicIdentifiers() isSubsetOfSet:_specialIDs];
}

// A newly registered object can use the ordinary scorer alongside compact
// rows. A small membership edit need not rebuild every name and sort key.
- (QSCatalogSearchIndex *)indexByApplyingChanges:(NSArray<NSArray *> *)changes {
    if (_incrementalChanges + changes.count > 64) return nil;
    NSMutableArray *objects = [_objects mutableCopy];
    NSMutableArray *fields = [_strings mutableCopy];
    NSMutableData *data = [_rows mutableCopy];
    for (NSArray *change in changes) {
        id old = change[0], new = change[1];
        NSUInteger i = old == NSNull.null ? NSNotFound : [objects indexOfObjectIdenticalTo:old];
        if (old != NSNull.null && i == NSNotFound) return nil;
        if (new == NSNull.null) {
            NSUInteger last = objects.count - 1;
            objects[i] = objects[last];
            fields[i] = fields[last];
            QSCatalogText *rows = data.mutableBytes;
            rows[i] = rows[last];
            [objects removeLastObject];
            [fields removeLastObject];
            data.length = last * sizeof(*rows);
        } else {
            if (![QSDefaultObjectRanker canIndexRankingClassOfObject:new]) return nil;
            if (i == NSNotFound) {
                i = objects.count;
                if (i == UINT32_MAX) return nil;
                [objects addObject:new];
                [fields addObject:NSNull.null];
                [data increaseLengthBy:sizeof(QSCatalogText)];
            } else {
                objects[i] = new;
                fields[i] = NSNull.null;
                ((QSCatalogText *)data.mutableBytes)[i] = (QSCatalogText){0};
            }
        }
    }
    QSCatalogSearchIndex *result = [QSCatalogSearchIndex new];
    result->_objects = objects;
    result->_strings = fields;
    result->_rows = data;
    result->_text = _text;
    result->_specialIDs = _specialIDs;
    result->_incrementalChanges = _incrementalChanges + changes.count;
    return result;
}
- (instancetype)initWithObjects:(NSArray *)objects omitted:(NSSet *)omitted cancellation:(BOOL (^)(void))cancelled {
    if (!(self = [super init]) || objects.count > UINT32_MAX) return nil;
    _objects = [objects copy];
    NSMutableSet *specialIDs = QSMnemonicIdentifiers();
    [specialIDs unionSet:omitted];
    _specialIDs = specialIDs;

    NSMutableArray *strings = [NSMutableArray arrayWithCapacity:objects.count];
    NSMutableData *text = [NSMutableData data];
    NSMutableData *rows = [NSMutableData dataWithLength:objects.count * sizeof(QSCatalogText)];
    NSMutableData *orderData = [NSMutableData dataWithLength:objects.count * sizeof(uint32_t)];
    QSCatalogText *records = rows.mutableBytes;
    uint32_t *order = orderData.mutableBytes;
    NSUInteger indexed = 0;
    NSMutableDictionary *classes = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < objects.count; i++) {
        if (!(i % 256) && cancelled()) return nil;
        @autoreleasepool {
            id object = objects[i];
            Class cls = [object class];
            NSNumber *builtIn = classes[(id<NSCopying>)cls];
            if (!builtIn) {
                // Unknown scoring or comparison code can inspect the entire
                // candidate collection. Keep that catalog on the general path.
                if (![QSDefaultObjectRanker canIndexRankingClassOfObject:object]) return nil;
                builtIn = @([QSDefaultObjectRanker hasBuiltInRankingAccessors:object]);
                classes[(id<NSCopying>)cls] = builtIn;
            }
            NSArray *fields = builtIn.boolValue ? [QSDefaultObjectRanker immutableCatalogStringsForObject:object] : nil;
            NSUInteger start = text.length;
            if (fields && ![specialIDs containsObject:fields[3]] && QSAppendSearchableText(fields, text, &records[i])) {
                [strings addObject:fields];
                order[indexed++] = (uint32_t)i;
            } else {
                [strings addObject:NSNull.null];
                text.length = start;
                records[i] = (QSCatalogText){0};
            }
        }
    }
    if (cancelled() || !indexed) return nil;
    const unsigned char *bytes = text.bytes;
    qsort_b(order, indexed, sizeof(*order), ^int(const void *lhs, const void *rhs) {
        return QSCompareNames(&records[*(const uint32_t *)lhs], &records[*(const uint32_t *)rhs], bytes);
    });
    uint32_t nameOrder = 0;
    for (NSUInteger i = 0; i < indexed; i++) {
        if (i && QSCompareNames(&records[order[i-1]], &records[order[i]], bytes)) nameOrder++;
        records[order[i]].nameOrder = nameOrder;
    }
    _strings = strings;
    _text = text;
    _rows = rows;
    return self;
}

- (NSMutableArray *)matchesForQuery:(NSString *)query subset:(NSArray *)subset
                            options:(NSDictionary *)options cancellation:(BOOL (^)(void))cancelled {
    QSIndexedResults *previous = [subset isKindOfClass:QSIndexedResults.class] ? (id)subset : nil;
    // Each index has its own row-aligned strings. Results retain those strings
    // and their objects, so a history entry does not hold the compiled index.
    if (subset && (!previous || previous->strings != _strings)) return nil;
    NSSet *omitted = options[QSRankingOmittedIdentifiers];
    if (!subset && omitted.count && ![omitted isSubsetOfSet:_specialIDs]) return nil;
    if (!query.length || [options[QSRankingMnemonicsOnly] boolValue] || QSMinScore < 0 ||
        ![QSDefaultObjectRanker usesDefaultStringRanker]) return nil;
    __attribute__((objc_precise_lifetime)) QSPreparedAbbreviation *prepared = QSPrepareAbbreviation((__bridge CFStringRef)query);
    NSUInteger length;
    const unsigned char *abbreviation = QSPreparedASCIIBytes(prepared, &length);
    if (!abbreviation) return nil;
    uint64_t required = 0;
    for (NSUInteger i = 0; i < length; i++) required |= QSCharacterBit(abbreviation[i]);

    const unsigned char *text = _text.bytes;
    const QSCatalogText *rows = _rows.bytes;
    const QSCatalogMatch *prior = previous ? previous->entries.bytes : NULL;
    NSUInteger count = previous ? previous.count : _objects.count;
    NSMutableData *storage = [NSMutableData dataWithLength:count * sizeof(QSCatalogMatch)];
    QSCatalogMatch *matches = storage.mutableBytes;
    const NSUInteger batchSize = 4096;
    NSUInteger batches = (count + batchSize - 1) / batchSize;
    NSMutableData *counts = [NSMutableData dataWithLength:batches * sizeof(NSUInteger)];
    NSUInteger *sizes = counts.mutableBytes;
    NSMutableIndexSet *specialPositions = [NSMutableIndexSet indexSet];
    CGFloat minimum = QSMinScore;
    dispatch_apply(batches, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t batch) {
        NSUInteger start = batch * batchSize, end = MIN(start + batchSize, count);
        NSUInteger written = 0;
        for (NSUInteger i = start; i < end; i++) {
            if (!(i & 255) && cancelled()) return;
            uint32_t rowIndex = prior ? prior[i].row : (uint32_t)i;
            const QSCatalogText *row = &rows[rowIndex];
            if (!row->lengths[0]) {
                @synchronized(specialPositions) { [specialPositions addIndex:i]; }
                continue;
            }
            if ((row->characters & required) != required) continue;
            const unsigned char *fieldBytes = text + row->offset;
            double score = 0;
            uint8_t winner = 0;
            for (uint8_t f = 0; f < 3; f++) {
                NSUInteger n = row->lengths[f];
                if (n >= length) {
                    double s = QSScorePrintableASCII(fieldBytes, n, abbreviation, length);
                    if (s > score) { score = s; winner = f; }
                }
                fieldBytes += n;
            }
            if (score > minimum) matches[start + written++] = (QSCatalogMatch){score, rowIndex, (uint32_t)i, 0, winner};
        }
        sizes[batch] = written;
    });
    if (cancelled()) return nil;
    NSUInteger found = 0;
    for (NSUInteger batch = 0; batch < batches; batch++) {
        memmove(matches + found, matches + batch * batchSize, sizes[batch] * sizeof(*matches));
        found += sizes[batch];
    }

    NSArray<QSRankedObject *> *special = @[];
    if (specialPositions.count) {
        NSArray *base = subset ?: _objects;
        NSMutableDictionary *specialOptions = [options mutableCopy];
        specialOptions[QSRankingObjectsInSet] = [base objectsAtIndexes:specialPositions];
        special = [QSDefaultObjectRanker rankedObjectsForAbbreviation:query options:specialOptions cancellation:cancelled];
        if (!special || cancelled()) return nil;
        // All indexed classes use the built-in object ranker, whose output
        // refers to the same source. Preserve stable ordering for equal names.
        NSMapTable *positions = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality valueOptions:NSPointerFunctionsStrongMemory];
        __block BOOL duplicate = NO;
        [specialPositions enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
            uint32_t row = prior ? prior[i].row : (uint32_t)i;
            id object = self->_objects[row];
            if ([positions objectForKey:object]) { duplicate = YES; *stop = YES; return; }
            [positions setObject:@(i) forKey:object];
        }];
        if (duplicate) return nil;
        for (NSUInteger j = 0; j < special.count; j++) {
            QSRankedObject *result = special[j];
            NSNumber *position = [positions objectForKey:result.object];
            if (!position) return nil;
            uint32_t i = position.unsignedIntValue;
            matches[found++] = (QSCatalogMatch){result.score, prior ? prior[i].row : i, i, (uint32_t)(j+1), 0};
        }
    }
    if (cancelled()) return nil;
    NSArray *fields = _strings;
    int (^compare)(const void *, const void *) = ^int(const void *lhs, const void *rhs) {
        const QSCatalogMatch *a = lhs, *b = rhs;
        if (a->specialResult || b->specialResult) {
            QSRankedObject *ar = a->specialResult ? special[a->specialResult-1] : nil;
            QSRankedObject *br = b->specialResult ? special[b->specialResult-1] : nil;
            NSInteger ao = ar ? ar->order : NSNotFound, bo = br ? br->order : NSNotFound;
            if (ao != bo) return ao < bo ? -1 : 1;
            if (a->score != b->score) return a->score > b->score ? -1 : 1;
            NSString *an = ar ? [QSDefaultObjectRanker snapshotSortName:ar] : fields[a->row][0];
            NSString *bn = br ? [QSDefaultObjectRanker snapshotSortName:br] : fields[b->row][0];
            NSComparisonResult order = [an caseInsensitiveCompare:bn];
            if (order) return (int)order;
        } else {
            if (a->score != b->score) return a->score > b->score ? -1 : 1;
            uint32_t ao = rows[a->row].nameOrder, bo = rows[b->row].nameOrder;
            if (ao != bo) return ao < bo ? -1 : 1;
        }
        return (a->inputOrder > b->inputOrder) - (a->inputOrder < b->inputOrder);
    };
    // Bound obsolete work when another edit arrives during a broad search.
    const NSUInteger run = 2048;
    dispatch_apply((found + run - 1) / run, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t b) {
        if (!cancelled()) qsort_b(matches + b * run, MIN(run, found - b * run), sizeof(*matches), compare);
    });
    if (cancelled()) return nil;
    storage.length = found * sizeof(*matches);
    NSMutableData *scratch = found > run ? [NSMutableData dataWithLength:storage.length] : nil;
    for (NSUInteger width = run; width < found; width *= 2) {
        const QSCatalogMatch *src = storage.bytes;
        QSCatalogMatch *dest = scratch.mutableBytes;
        for (NSUInteger lo = 0; lo < found; lo += width * 2) {
            NSUInteger mid = MIN(lo + width, found), hi = MIN(mid + width, found), a = lo, b = mid;
            for (NSUInteger j = lo; j < hi; j++) {
                if (!(j & 1023) && cancelled()) return nil;
                dest[j] = (b == hi || (a < mid && compare(src+a, src+b) <= 0)) ? src[a++] : src[b++];
            }
        }
        NSMutableData *swap = storage;
        storage = scratch;
        scratch = swap;
    }
    QSIndexedResults *results = [QSIndexedResults new];
    results->entries = storage;
    results->objects = _objects;
    results->strings = _strings;
    results->specialResults = special;
    results->wrappers = [NSMutableDictionary dictionary];
    QSMutableCatalogResults *mutable = [QSMutableCatalogResults new];
    mutable.indexed = results;
    return mutable;
}
@end
