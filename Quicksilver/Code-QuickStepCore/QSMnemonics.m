#import "QSMnemonics.h"
#import "QSRankingPrivate.h"

@interface QSMnemonics () {
	dispatch_queue_t write_queue;
	BOOL shouldWrite;
}
@end

@implementation QSMnemonics

+ (id)sharedInstance {
	static QSMnemonics *_sharedInstance = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		_sharedInstance = [[[self class] allocWithZone:nil] init];
	});
	return _sharedInstance;
}

- (id)init {
	if (!(self = [super init]) ) return nil;
	
	shouldWrite = NO;
	write_queue = dispatch_queue_create("quicksilver.mnemonics.write", DISPATCH_QUEUE_SERIAL);
	recentMnemonics = [NSMutableDictionary dictionary];
	mnemonics = [[NSMutableDictionary alloc] initWithContentsOfFile:[pMnemonicStorage stringByStandardizingPath]];
	[mnemonics removeObjectsForKeys:[NSArray arrayWithObjects:@"defined", nil]];

	if (!mnemonics) {
		mnemonics = [[NSMutableDictionary alloc] initWithContentsOfFile: [[NSBundle mainBundle] pathForResource:@"DefaultMnemonics" ofType:@"plist"]];
	}

	if (!mnemonics) {
		mnemonics = [[NSMutableDictionary alloc] initWithCapacity:1];
	}
	
	// 'implied' mnemonics are stored all the time, for any object
	// these are stored as {object: {mnemonic: count}}
	// 
	if (!(objectMnemonics = [mnemonics objectForKey:@"implied"]) ) {
		objectMnemonics = [NSMutableDictionary dictionaryWithCapacity:1];
		[mnemonics setObject:objectMnemonics forKey:@"implied"];
	}
	
	// 'abbreviation' mnemonics are only stored when the user explicitly assigns them
	// these are stored as: {mnemonic: [object1, object2, ...]} - the ranking of the objects is important
	if (!(abbrevMnemonics = [mnemonics objectForKey:@"abbreviation"]) ) {
		abbrevMnemonics = [NSMutableDictionary dictionaryWithCapacity:1];
		[mnemonics setObject:abbrevMnemonics forKey:@"abbreviation"];
	}

#ifdef DEBUG
	if (DEBUG_STARTUP)
		NSLog(@"Loaded %ld implied and %ld defined mnemonics", (long)[objectMnemonics count], (long)[abbrevMnemonics count]);
#endif
	return self;
}

- (NSDictionary *)objectMnemonics {
	return objectMnemonics;
}

- (NSDictionary *)rankingSnapshot {
    @synchronized(self) {
        return @{@"implied": [[NSDictionary alloc] initWithDictionary:objectMnemonics copyItems:YES],
                 @"abbreviation": [[NSDictionary alloc] initWithDictionary:abbrevMnemonics copyItems:YES]};
    }
}

- (NSDictionary *)objectMnemonicsForID:(NSString *)key {
	return [objectMnemonics objectForKey:key];
}

- (NSArray *)abbrevMnemonicsForString:(NSString *)key {
	return [abbrevMnemonics objectForKey:key];
}

- (void)removeAbbrevMnemonic:(NSString *)mnem forID:(NSString *)key {
	if (!mnem) return;
    @synchronized(self) {
	[[abbrevMnemonics objectForKey:mnem] removeObject:key];
    QSAdvanceMnemonicRevision();
	[self writeItems:self];
    }
}

- (BOOL)addAbbrevMnemonic:(NSString *)mnem forObject:(QSObject *)object {
	return [self addAbbrevMnemonic:mnem forObject:object relativeToID:nil immediately:NO];
}

- (BOOL)addAbbrevMnemonic:(NSString *)mnem forObject:(QSObject *)object immediately:(BOOL)immediately {
	return [self addAbbrevMnemonic:mnem forObject:object relativeToID:nil immediately:immediately];
}

- (BOOL)addAbbrevMnemonic:(NSString *)mnem forObject:(QSObject *)object relativeToID:(NSString *)above immediately:(BOOL)immediately {
    
    if (![self checkForValidObject:object withMnemonic:mnem]) {
        return NO;
    }
    
    NSString *key = [object identifier];
    if (!key.length) {
        return NO;
    }
    
    
    // Abbreviations are case insensitive
    mnem = [mnem lowercaseString];
    

	NSMutableArray *objectEntry;
    @synchronized(self) {
	if (!(objectEntry = [abbrevMnemonics objectForKey:mnem]) ) {
		objectEntry = [NSMutableArray arrayWithCapacity:1];
		[abbrevMnemonics setObject:objectEntry forKey:mnem];
	}
	//NSLog(@"recent %@ %@", [recentMnemonics objectForKey:mnem] , key);
	NSInteger index = [objectEntry indexOfObject:above];

//	if (VERBOSE) NSLog(@"%@", [objectEntry description]);

	if (index != NSNotFound) {
		if (![[recentMnemonics objectForKey:mnem] isEqual:key] || immediately)
            index++; //Put after topmost unless is most recently used
		[objectEntry insertObject:key atIndex:index];
	} else {
		if ([[recentMnemonics objectForKey:mnem] isEqualToString:key] || immediately) { //Put after topmost unless is most recently used

			[objectEntry removeObject:key];
			[objectEntry insertObject:key atIndex:0];
		//	NSLog(@"MAKEDEFAULT %@", key);
		} else if (key) {
			if (![objectEntry containsObject:key]) {
				[objectEntry addObject:key];
			}
		}
	}

	//if (VERBOSE) NSLog(@"%@ %@ %@ %d\r%@", mnem, key, above, index, [objectEntry description]);

	[recentMnemonics setObject:key forKey:mnem];

    QSAdvanceMnemonicRevision();
	[self writeItems:self];
    return YES;
    }
}

- (void)removeObjectMnemonic:(NSString *)mnem forID:(NSString *)key {
	if (!mnem) mnem = @"";
	if (!key) return;
    @synchronized(self) {
	[[objectMnemonics objectForKey:key] removeObjectForKey:mnem];
    QSAdvanceMnemonicRevision();
	[self writeItems:self];
    }
}

- (BOOL)checkForValidObject:(QSObject *)object withMnemonic:(NSString *)mnem {
    if (!object || ![object identifier] || [[object identifier] isEqualToString:@""]) {
        return NO;
    }
    
    if (![QSDefaultObjectRanker rankedObjectsForAbbreviation:mnem options:@{QSRankingObjectsInSet : @[object], QSRankingIncludeOmitted : [NSNumber numberWithBool:YES]}].count) {
        // the mnemonic doesn't match the object, so don't add it
        // WARNING: we could set up a synonym?
        return NO;
    }
    return YES;
}

- (BOOL)addObjectMnemonic:(NSString *)mnem forObject:(QSObject *)object {
    
    if (![self checkForValidObject:object withMnemonic:mnem]) {
        return NO;
    }
    
    NSString *key = [object identifier];
	if (!mnem) mnem = @"";
    
    mnem = [mnem lowercaseString];

	NSMutableDictionary *objectEntry;
    @synchronized(self) {
	if (!(objectEntry = [objectMnemonics objectForKey:key]) ) {
		objectEntry = [NSMutableDictionary dictionaryWithCapacity:1];
		[objectMnemonics setObject:objectEntry forKey:key];
	}
	[objectEntry setObject:[NSNumber numberWithInteger:([[objectEntry objectForKey:mnem] integerValue]) +1] forKey:mnem];
	
    QSAdvanceMnemonicRevision();
	[self writeItems:self];
    return YES;
    }
}

- (void)writeItems:(id)sender {
    // A newly learned identifier may need to join the sparse set whose
    // results use mnemonic scoring. Warm it before the next activation.
    dispatch_async(dispatch_get_main_queue(), ^{ [QSLib scheduleCatalogSearchIndex]; });
    @synchronized(self) {
	shouldWrite = YES;
    }
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), write_queue, ^{
        NSData *snapshot;
        @synchronized(self) {
            if (!self->shouldWrite) return;
            snapshot = [NSPropertyListSerialization dataWithPropertyList:self->mnemonics format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
            self->shouldWrite = NO;
        }
		NSFileManager *manager = [NSFileManager defaultManager];
		NSString *path = [pMnemonicStorage stringByStandardizingPath];
		if (![manager fileExistsAtPath:[path stringByDeletingLastPathComponent] isDirectory:nil])
			[manager createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:NO attributes:nil error:nil];
		//NSLog(@"Mnemonics:%@", mnemonics);
		[snapshot writeToFile:path atomically:YES];
	});
}

@end
