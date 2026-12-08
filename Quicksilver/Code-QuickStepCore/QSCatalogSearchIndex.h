// Private acceleration for interactive catalog searches.
#import "QSRankingPrivate.h"

@interface QSCatalogSearchIndex : NSObject
- (instancetype)initWithObjects:(NSArray *)objects omitted:(NSSet *)omitted
                   cancellation:(BOOL (^)(void))cancelled;
@property (nonatomic, readonly) NSArray *objects;
- (QSCatalogSearchIndex *)indexByApplyingChanges:(NSArray<NSArray *> *)changes;
- (BOOL)coversCurrentMnemonics;
// nil means this request needs the ordinary ranker, or was cancelled.
- (NSMutableArray *)matchesForQuery:(NSString *)query subset:(NSArray *)subset
                            options:(NSDictionary *)options cancellation:(BOOL (^)(void))cancelled;
@end
