//
// QSCatalogEntry.m
// Quicksilver
//
// Created by Alcor on 2/8/05.
// Copyright 2005 Blacktree. All rights reserved.
//

#import <QSFoundation/QSFoundation.h>
#import "QSCatalogEntry.h"
#import "QSCatalogEntry_Private.h"
#import "QSRegistry.h"
#import "QSLibrarian.h"
#import "QSResourceManager.h"
#import "QSObjectSource.h"
#import "QSNotifications.h"
#import "QSApp.h"
#import "QSTaskController.h"
#import "QSObject_PropertyList.h"
#import "QSTask.h"

#define kUseNSArchiveForIndexes NO;

NSString *const QSCatalogEntryChangedNotification = @"QSCatalogEntryChanged";
NSString *const QSCatalogEntryIsIndexingNotification = @"QSCatalogEntryIsIndexing";
NSString *const QSCatalogEntryIndexedNotification = @"QSCatalogEntryIndexed";
NSString *const QSCatalogEntryInvalidatedNotification = @"QSCatalogEntryInvalidated";

@interface QSCatalogEntry () {
    NSString *_name;
    NSArray *_contents;
    NSImage *_icon;
    QSObjectSource *_source;

	NSMutableArray *_children;
    dispatch_queue_t scanQueue;
    NSUInteger dirtyGeneration;
    NSUInteger settingsGeneration;
    NSDictionary *_scanSettingsSnapshot;
    NSUInteger activeScanGeneration; // Accessed only on scanQueue.
    BOOL preserveFailedScan;
    BOOL watcherScanScheduled;
    BOOL genericScanPending;
    NSMutableDictionary<NSUUID *, void (^)(BOOL)> *scanRequests;
}

@property (getter=isScanning) BOOL scanning;
@property (retain) NSArray *contents;
@property (retain) NSMutableArray *children;

- (NSString *)indexLocation;

@end

static void QSPerformEntryScanSync(dispatch_queue_t queue, QSCatalogEntry *entry, dispatch_block_t operation) {
    if (dispatch_get_specific(kQueueCatalogEntry) == (__bridge void *)entry) operation();
    else dispatch_sync(queue, operation);
}

@implementation QSCatalogEntry

+ (BOOL)accessInstanceVariablesDirectly {return YES;}

+ (QSCatalogEntry *)entriesWithArray:(NSArray *)array { return nil; }

// KVO
+ (NSSet *)keyPathsForValuesAffectingValueForKey:(NSString *)key {
    NSSet *keyPaths = [super keyPathsForValuesAffectingValueForKey:key];

    if ([key isEqualToString:@"deepObjectCount"]) {
        NSSet *affectingKeys = [NSSet setWithObjects:@"contents", @"enabled",nil];
        keyPaths = [keyPaths setByAddingObjectsFromSet:affectingKeys];
    } else if ([key isEqualToString:@"currentEntry"]) {
        keyPaths = [keyPaths setByAddingObject:@"selection"];
    } else if ([key isEqualToString:@"self"] ) {
        keyPaths = [keyPaths setByAddingObject:@"count"];
    }
    return keyPaths;
}


+ (instancetype)entryWithDictionary:(NSDictionary *)dict {
	return [[QSCatalogEntry alloc] initWithDictionary:dict];
}

- (NSString *)description {
	return [NSString stringWithFormat:@"[%@] ", self.name];
}

- (instancetype)init {
    self = [super init];
    if (!self) {
        return nil;
    }

    _scanSettingsSnapshot = @{};
    scanRequests = [NSMutableDictionary dictionary];
    scanQueue = dispatch_queue_create("com.blacktree.Quicksilver.entry.scan", NULL);
    dispatch_queue_set_specific(scanQueue, kQueueCatalogEntry, (__bridge void *)self, NULL);
    _children = [NSMutableArray array];
    _info = [NSMutableDictionary dictionary];
    _info[kItemID] = [NSString uniqueString];

    return self;
}

- (instancetype)initWithDictionary:(NSDictionary *)dict {
    self = [self init];
	if (!self) {
        return nil;
    }

    _info = [dict mutableCopy];
    NSDictionary *settings = _info[kItemSettings];
    if (settings)
        _info[kItemSettings] = settings.mutableCopy;
    [self captureScanSettings];

    NSArray *childDicts = dict[kItemChildren];
    if (childDicts) {
        NSMutableArray *newChildren = [NSMutableArray arrayWithCapacity:childDicts.count];
        for (NSDictionary *child in childDicts) {
            [newChildren addObject:[QSCatalogEntry entryWithDictionary:child]];
        }
        self.children = newChildren;
    }


	return self;
}

- (void)enable {
    /* This is a bit of a misnomer.
     * It doesn't actually "enable" the entry (as in add the entry to the catalog)
     * but actually means "your object source can start listening for whatever it needs to listen to"
     * Currently this is only used by the "watch" option to the FSObjectSource, but this *is* the
     * dawn of an answer to the asynchronous loading of catalog entries.
     * Called by -[QSLibrarian enableEntries]
     */
	if ([self.source respondsToSelector:@selector(enableEntry:)]) {
		[self.source enableEntry:self];
    }
}

- (void)dealloc {
	if ([self.source respondsToSelector:@selector(disableEntry:)]) {
		[self.source disableEntry:self];
    }
}

- (NSDictionary *)dictionaryRepresentation {
    NSMutableDictionary *dict = self.info.mutableCopy;
	if (self.children) {
		dict[kItemChildren] = [self.children valueForKey:@"dictionaryRepresentation"];
    }
	return dict;
}

- (QSCatalogEntry *)childWithID:(NSString *)theID {
	for (QSCatalogEntry *child in self.children) {
		if ([child.identifier isEqualToString:theID]) {
			return child;
        }
	}
	return nil;
}

- (QSCatalogEntry *)childWithPath:(NSString *)path {
	if (path.length == 0) {
		return self;
    }

	QSCatalogEntry *object = self;
	for (NSString *s in path.pathComponents) {
		object = [object childWithID:s];
	}
	return object;
}

- (BOOL)isSuppressed {
	NSString *path = self.info[@"requiresPath"];
	if (path && ![NSFileManager.defaultManager fileExistsAtPath:path.stringByResolvingWildcardsInPath]) {
		return YES;
    }
	if ([self.info[@"requiresSettingsPath"] boolValue]) {
		path = self.info[kItemSettings][kItemPath];
		if (path && ![NSFileManager.defaultManager fileExistsAtPath:path.stringByResolvingWildcardsInPath]) {
			return YES;
        }
	}
	NSString *requiredBundle = self.info[@"requiresBundle"];
	if (requiredBundle && ![NSWorkspace.sharedWorkspace absolutePathForAppBundleWithIdentifier:requiredBundle]) {
		return YES;
    }
	return NO;
}

- (NSDate *)lastScanDate {
	return self.indexationDate;
}

- (NSDate *)indexationDate {
	if (self.isGroup) {
		// It's a group entry. Loop through the child catalog entries to find the one with the latest scan date
		NSDate *latestIndexDate = nil;
		for (QSCatalogEntry *child in [self children]) {
			NSDate *childIndexDate = [child indexationDate];
            if (childIndexDate && ([childIndexDate compare:latestIndexDate] == NSOrderedDescending || latestIndexDate == nil)) {
				latestIndexDate = childIndexDate;
			}
		}
		return latestIndexDate;
	}
	return [[NSFileManager.defaultManager attributesOfItemAtPath:self.indexLocation error:NULL] objectForKey:NSFileModificationDate];
}

- (NSDate *)modificationDate {
	id modDate = self.info[kItemModificationDate];
	if (!modDate) return nil;
	return [NSDate dateWithTimeIntervalSinceReferenceDate:[(NSNumber *)modDate doubleValue]];
}

- (BOOL)canBeDeleted {
	if (self.isPreset || [self.name isEqualToString:@"QSCATALOGROOT"]) {
        return NO;
    }

	return ![self.info[@"permanent"] boolValue];
}

- (BOOL)isEditable {
    if ([self.source respondsToSelector:@selector(usesGlobalSettings)]
        && [self.source performSelector:@selector(usesGlobalSettings)]) {
        return YES;
    }

    return !self.isPreset;
}

- (NSString *)localizedType {
	NSString *theID = NSStringFromClass([self.source class]);
	NSString *title = [[NSBundle bundleForClass:[self.source class]] safeLocalizedStringForKey:theID value:theID table:@"QSObjectSource.name"];
	if ([title isEqualToString:theID]) {
		return [[NSBundle mainBundle] safeLocalizedStringForKey:theID value:theID table:@"QSObjectSource.name"];
	} else {
		return title;
    }
}

- (BOOL)isCatalog { return self == [[QSLibrarian sharedInstance] catalog]; }
- (BOOL)isPreset { return [self.identifier hasPrefix:@"QSPreset"]; }
- (BOOL)isSeparator { return [self.identifier hasPrefix:@"QSSeparator"]; }
- (BOOL)isGroup { return [self.info[kItemSource] isEqualToString:@"QSGroupObjectSource"]; }
- (BOOL)isLeaf { return !self.isGroup; }

- (NSInteger)state {
	BOOL enabled = self.isEnabled;
	if (!enabled) return 0;
	if (self.isGroup) {
		for (QSCatalogEntry *child in [self deepChildrenWithGroups:NO leaves:YES disabled:YES]) {
			if (!child.isEnabled) {
                return -1*enabled;
            }
		}
	}
	return enabled;
}

- (BOOL)hasEnabledChildren {
	if (self.isGroup) {
		BOOL hasEnabledChildren = NO;
		for (QSCatalogEntry *child in self.children)
			hasEnabledChildren |= child.isEnabled;
		return hasEnabledChildren;
	}

    return YES;
}

- (BOOL)shouldIndex {
	return self.isEnabled;
}

- (BOOL)isEnabled {
	if (self.isPreset) {
		/* Check our enabled state, defaulting to YES if not defined yet. */
		NSNumber *value = [[QSLibrarian sharedInstance] presetIsEnabled:self];
		return (value != nil ? value.boolValue : YES);
	}

	NSNumber *value = self.info[kItemEnabled];
	return (value != nil ? value.boolValue : YES);
}

- (void)setEnabled:(BOOL)enabled {
    @synchronized (self) { settingsGeneration++; }
	if (self.isPreset) {
		[[QSLibrarian sharedInstance] setPreset:self isEnabled:enabled];
	} else {
		self.info[kItemEnabled] = @(enabled);
		if (enabled && self.contents.count == 0) {
            [self invalidateIndex:nil];
        }
	}
    [[NSNotificationCenter defaultCenter] postNotificationName:QSCatalogEntryChangedNotification object:self];
	if (enabled && [self.source respondsToSelector:@selector(enableEntry:)]) {
		[self.source enableEntry:self];
    } else if (!enabled && [self.source respondsToSelector:@selector(disableEntry:)]) {
		[self.source disableEntry:self];
	}
	if (!enabled && [self.contents count]) {
		// remove self from all the object's meta keys
		[self.contents enumerateObjectsWithOptions:NSEnumerationConcurrent usingBlock:^(QSObject *item, NSUInteger idx, BOOL * _Nonnull stop) {
			if ([item objectForMeta:kCatalogSource] == self) {
				[item setObject:nil forMeta:kCatalogSource];
			}
		}];
	}
}

- (void)setDeepEnabled:(BOOL)enabled {
	self.enabled = enabled;
	if (self.isGroup) {
		NSArray *deepChildren = [self deepChildrenWithGroups:YES leaves:YES disabled:YES];
		for (QSCatalogEntry *child in deepChildren) {
			child.enabled = enabled;
        }
	}
}

- (void)pruneInvalidChildren {
    /* Do a "manual" reverse enumeration because we'd be mutating-while-enumerating
     * and we don't want our index to move around. */
    NSIndexSet *prunedChildren = [self.children indexesOfObjectsPassingTest:^BOOL(QSCatalogEntry *child, NSUInteger idx, BOOL *stop) {
        if (!child.isPreset) {
            /* Prune presets only */
            return NO;
        }

        if (child.isSuppressed && ![NSUserDefaults.standardUserDefaults boolForKey:@"Show All Catalog Entries"]) {
#ifdef DEBUG
			if (DEBUG_CATALOG) NSLog(@"Suppressing Preset:%@", child.identifier);
#endif
            return TRUE;
        } else if (child.isGroup) {
            [child pruneInvalidChildren];
            return child.children.count == 0;
        }
        return NO;
    }];
    [self.children removeObjectsAtIndexes:prunedChildren];
}

- (NSArray *)leafIDs {
	if (!self.isEnabled) {
        return @[];
    }

	if (self.isGroup) {
		NSMutableArray *childObjects = [NSMutableArray arrayWithCapacity:1];
		for (QSCatalogEntry *child in self.children) {
			[childObjects addObjectsFromArray:[child leafIDs]];
		}
		return childObjects;
    }

    return @[self.identifier];
}

- (NSArray *)leafEntries {
	return [self deepChildrenWithGroups:NO leaves:YES disabled:NO];
}

- (NSArray *)deepChildrenWithGroups:(BOOL)groups leaves:(BOOL)leaves disabled:(BOOL)disabled {
	if (!self.isEnabled && !disabled) {
        return @[];
    }

	if (self.isGroup) {
		NSMutableArray *childObjects = [NSMutableArray arrayWithCapacity:1];
		if (groups)
			[childObjects addObject:self];

		for (QSCatalogEntry *child in self.children) {
			[childObjects addObjectsFromArray:[child deepChildrenWithGroups:groups leaves:leaves disabled:disabled]];
		}
		return childObjects;
	}

    if (!leaves) {
        return @[];
	}

    return @[self];
}

- (NSString *)identifier {
    @synchronized (self) {
        NSString *ID = self.info[kItemID];
        if (!ID) {
            ID = [NSString uniqueString];
            self.info[kItemID] = ID;
        }
        return ID;
    }
}

- (NSArray *)ancestors {
	QSCatalogEntry *catalog = [QSLibrarian.sharedInstance catalog];
	NSArray *groups = [catalog deepChildrenWithGroups:YES leaves:NO disabled:YES];
	NSMutableArray *entryChain = [NSMutableArray arrayWithCapacity:0];
	QSCatalogEntry *thisItem = self;
	QSCatalogEntry *theGroup = nil;
	NSUInteger i;

	[entryChain addObject:self];
	while (thisItem != catalog) {
		for (i = 0; i < groups.count; i++) {
			theGroup = groups[i];
			if ([theGroup.children containsObject:thisItem]) {
				[entryChain insertObject:theGroup atIndex:0];
				thisItem = theGroup;
				break;
			} else if (i == groups.count - 1) {
				NSLog(@"couldn't find parent of %@", thisItem);
				return nil;
			}
		}
	}
	return entryChain;
}

- (NSComparisonResult) compare:(QSCatalogEntry *)other {
    if (other.name != nil) {
        return [self.name compare:other.name];
    }
    // other.name is nil, so make the receiver higher in the list
    return NSOrderedAscending;
}

- (NSString *)name {
    @synchronized (self) {
        if (self.isSeparator) {
            return @"";
        }

		if (_name) return _name;

		/* FIXME: this is tampering with localization
		 * A better way would be to have separate keys for plugin-provided names
		 * vs user-customized ones
		 */

		// The default list of bundles to check
		NSSet *bundles = [NSSet setWithObjects:
						  [NSBundle bundleForClass:[self.source class]],
						  [NSBundle bundleWithIdentifier:@"com.blacktree.Quicksilver.QSCorePlugIn"],
						  [NSBundle mainBundle],
						  nil];
		if (self.isPreset) {
			for (NSBundle *bundle in bundles) {
				_name = [bundle safeLocalizedStringForKey:self.identifier value:nil table:@"QSCatalogPreset.name"];
				if (_name) break;
			}
			if (!_name) {
#ifdef DEBUG
				if (DEBUG_LOCALIZATION)
					NSLog(@"Missing localized name for preset entry %@", self.identifier);
#endif
				_name = self.info[kItemName];
			}
		} else {
			NSString *sourceString = NSStringFromClass([self.source class]);
			for (NSBundle *bundle in bundles) {
				_name = [bundle safeLocalizedStringForKey:sourceString value:nil table:@"QSObjectSource.name"];
				if (_name) break;
			}

			if (self.info[kItemName]) {
				// This is (supposedly) a user-customized name
				_name = self.info[kItemName];
			}

		}

        return [_name copy];
    }
}

- (void)setName:(NSString *)newName {
    @synchronized (self) {
        _name = [newName copy];
        self.info[kItemName] = _name;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:QSCatalogEntryChangedNotification object:self];
}

- (id)imageAndText { return self; }

- (void)setImageAndText:(id)object { self.name = object; }

- (NSImage *)image { return self.icon; }

- (NSString *)text { return self.name; }

- (NSImage *)icon {
    @synchronized (self) {
        _icon = [QSResourceManager imageNamed:self.info[kItemIcon]];
        if (!_icon) {
            _icon = [self.source iconForEntry:self];
        }

        if (!_icon)
            _icon = [QSResourceManager imageNamed:@"Catalog"];

		/* FIXME: tiennou: must check that this actually works */
        NSData *iconData = self.info[@"iconData"];
        if (!_icon && iconData) {
            _icon = [[NSImage alloc] initWithData:iconData];
        }

        return _icon;
    }
}

- (void)setIcon:(NSImage *)icon {
    @synchronized (self) {
        if (icon) {
            if (_icon.name) {
                self.info[kItemIcon] = icon.name;
            } else {
                self.info[@"iconData"] = [icon TIFFRepresentationUsingCompression:NSTIFFCompressionLZW factor:0];
            }
        }
        _icon = icon;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:QSCatalogEntryChangedNotification object:self];
}

- (NSString *)getCount {
	NSInteger num;
	if((num = [self count]))
		return [NSString stringWithFormat:@"%ld", (long)num];
	else
		return nil;
}

- (NSUInteger)count {
	return self.deepObjectCount;
}

- (NSUInteger)deepObjectCount {
	NSArray *leaves = [self deepChildrenWithGroups:NO leaves:YES disabled:NO];
	NSUInteger i, count = 0;

	for (i = 0; i < leaves.count; i++) {
		QSCatalogEntry *leaf = leaves[i];
		count += leaf.enabledContents.count;
	}

	return count;
}

- (NSString *)indexLocation {
	return [[[pIndexLocation stringByStandardizingPath] stringByAppendingPathComponent:self.identifier] stringByAppendingPathExtension:@"qsindex"];
}

- (BOOL)loadIndex {
	if (self.isEnabled) {
		NSMutableArray *dictionaryArray = nil;
		@try {
			dictionaryArray = [QSObject objectsWithDictionaryArray:[NSMutableArray arrayWithContentsOfFile:self.indexLocation]];
        }
        @catch (NSException *e) {
            NSLog(@"Error loading index of %@: %@", self.name , e);
        }

        if (!dictionaryArray) {
            return NO;
        }

        [self setContents:dictionaryArray];
        [NSNotificationCenter.defaultCenter postNotificationName:QSCatalogEntryIndexedNotification object:self];
	}
	return YES;
}

- (void)saveContents:(NSArray *)contents generation:(NSUInteger)generation {
    NSString *destination = self.indexLocation;
    NSString *temporary = [destination stringByAppendingPathExtension:NSUUID.UUID.UUIDString];
    @try {
        NSArray *objects = [contents arrayByPerformingSelector:@selector(dictionaryRepresentation)];
        if (![objects writeToFile:temporary atomically:NO]) return;
        // Serialization can take seconds. Only the final rename races settings changes.
        @synchronized (self) {
            if (generation == settingsGeneration && rename(temporary.fileSystemRepresentation, destination.fileSystemRepresentation) != 0) {
                NSLog(@"Could not replace catalog index at %@: %s", destination, strerror(errno));
            }
        }
    } @catch (NSException *exception) {
        NSLog(@"Exception whilst saving catalog entry %@: %@", self.name, exception);
    } @finally {
        if (temporary) [NSFileManager.defaultManager removeItemAtPath:temporary error:nil];
    }
}

- (void)saveIndex {
    QSPerformEntryScanSync(scanQueue, self, ^{
        NSUInteger generation;
        NSArray *contents;
        @synchronized (self) {
            generation = self.isScanning ? self->activeScanGeneration : self->settingsGeneration;
            contents = self.contents;
        }
        [self saveContents:contents generation:generation];
    });
}

- (void)invalidateIndex:(NSNotification *)notif {
#ifdef DEBUG
	if (VERBOSE)
		NSLog(@"Catalog Entry Invalidated: %@ (%@) %@", self, [notif object] , [notif name]);
#endif
    if (self.isGroup) {
        for (QSCatalogEntry *child in self.children) [child invalidateIndex:notif];
    } else {
        [self requestScanForToken:nil completion:nil];
    }
}

- (void)cancelScanRequestForToken:(NSUUID *)token {
    @synchronized (self) {
        if (scanRequests[token]) {
            [scanRequests removeObjectForKey:token];
            settingsGeneration++;
        }
    }
}

- (void)requestScanForToken:(NSUUID *)token completion:(void (^)(BOOL))completion {
    @synchronized (self) {
        dirtyGeneration++;
        if (!token) genericScanPending = YES;
        if (token && completion) scanRequests[token] = [completion copy];
        if (watcherScanScheduled) return;
        watcherScanScheduled = YES;
    }
    [self enqueuePendingWatchScan];
}

// Private scheduling seam: tests can supply a controlled clock per entry.
- (void)scheduleCoalescedWatchScan:(dispatch_block_t)operation {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), operation);
}

- (void)enqueuePendingWatchScan {
    // Fixed from the first event, so continuous traffic cannot postpone it forever.
    [self scheduleCoalescedWatchScan:^{
        dispatch_async(self->scanQueue, ^{
            NSUInteger generation;
            @synchronized (self) {
                if (!self->genericScanPending && !self->scanRequests.count) {
                    self->watcherScanScheduled = NO;
                    return;
                }
                self->genericScanPending = NO;
                generation = self->dirtyGeneration;
            }
            BOOL success = self.isEnabled && !self.isSeparator && [self scanAndCache] != nil;
            NSArray *completions = nil;
            BOOL again;
            @synchronized (self) {
                again = generation != self->dirtyGeneration && (self->genericScanPending || self->scanRequests.count);
                self->watcherScanScheduled = again;
                if (!again) {
                    completions = self->scanRequests.allValues;
                    [self->scanRequests removeAllObjects];
                }
            }
            for (void (^callback)(BOOL) in completions) callback(success);
            if (again) [self enqueuePendingWatchScan];
        });
    }];
}

- (BOOL)indexIsValid {
	if (self.isScanning) {
		return YES;
	}
    __block BOOL isValid = YES;
    QSPerformEntryScanSync(scanQueue, self, ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:QSCatalogEntryIsIndexingNotification object:self];
        NSFileManager *manager = NSFileManager.defaultManager;
        NSString *indexLocation = self.indexLocation;
        if (![manager fileExistsAtPath:indexLocation isDirectory:nil]) {
            isValid = NO;
        }
        if (isValid) {
            if ([self.modificationDate compare:self.indexationDate] == NSOrderedDescending) {
                isValid = NO; //Catalog Specification is more recent than index
            }
        }
        if (isValid) {
            isValid = [self.source indexIsValidFromDate:self.indexationDate forEntry:self];
        }
    });
    return isValid;
}

- (QSObjectSource *)source {
    @synchronized (self) {
        if (!_source) {
            _source = [QSReg sourceNamed:self.info[kItemSource]];
			if (!_source) {
				// try see if the souce name can be turned into a class
				Class sourceClass = NSClassFromString(self.info[kItemSource]);
				if (sourceClass) {
					_source = [[sourceClass alloc] init];
					[[[QSRegistry sharedInstance] objectSources] setObject:_source forKey:self.info[kItemSource]];
				}
			}
#ifdef DEBUG
            if (!_source && VERBOSE)
                NSLog(@"Source not found: %@ for Entry: %@", self.info[kItemSource], self.identifier);
#endif
        }
        return _source;

    }
}

- (NSArray *)scannedObjects {
    NSArray *itemContents = nil;
    @autoreleasepool {
        @try {
            itemContents = [self.source objectsForEntry:self];
			for (QSObject *item in itemContents) {
				// set the source in the meta
				[item setObject:self forMeta:kCatalogSource];
			};
        }
        @catch (NSException *exception) {
            NSLog(@"An error occurred while scanning \"%@\": %@", self.name, exception);
            [exception printStackTrace];
        }
    }
    return itemContents;
}

- (BOOL)canBeIndexed {
    if ([self.source respondsToSelector:@selector(entryCanBeIndexed:)]) {
        return [self.source entryCanBeIndexed:self];
    }

    // Otherwise all entries can be indexed
    return YES;
}

- (void)preserveContentsOnScanFailure {
    if (dispatch_get_specific(kQueueCatalogEntry) == (__bridge void *)self && self.isScanning) {
        preserveFailedScan = YES;
    }
}

- (NSArray *)scanAndCache {
    if (self.isScanning) return nil;
    if (NSThread.isMainThread) [self captureScanSettings];
    __block NSArray *itemContents = nil;
    QSPerformEntryScanSync(scanQueue, self, ^{
        if (self.isScanning) return;
        NSUInteger generation;
        @synchronized (self) { generation = self->settingsGeneration; }
        self->activeScanGeneration = generation;
        self.scanning = YES;
        self->preserveFailedScan = NO;
        @try {
            NSArray *objects = [self scannedObjects];
            @synchronized (self) {
                if (generation != self->settingsGeneration) return;
                itemContents = objects;
                if (self.identifier && (objects || !self->preserveFailedScan)) {
                    [self willChangeValueForKey:@"self"];
                    self.contents = objects;
                    [self didChangeValueForKey:@"self"];
                }
            }
            if (objects && self.identifier && self.canBeIndexed) [self saveIndex];
        } @finally {
            self.scanning = NO;
        }
        @synchronized (self) {
            if (generation != self->settingsGeneration) { itemContents = nil; return; }
        }
        [NSNotificationCenter.defaultCenter postNotificationName:QSCatalogEntryIndexedNotification object:self
                                                        userInfo:@{@"success": @(itemContents != nil)}];
    });
    return itemContents;
}

- (void)scanForced:(BOOL)force {
    if (self.isSeparator || !self.isEnabled) {
        return;
    }

    if (self.isGroup) {
        @autoreleasepool {
            for(QSCatalogEntry *child in self.children) {
                [child scanForced:force];
            }
        }
        return;
    }
	if (!force && [self indexIsValid]) {
#ifdef DEBUG
        if (DEBUG_CATALOG) NSLog(@"\tIndex is valid for source: %@", self.name);
#endif
        return;
    }

#ifdef DEBUG
    if (DEBUG_CATALOG)
        NSLog(@"Scanning source: %@%@", self.name , (force?@" (forced) ":@""));
#endif

    [self scanAndCache];
}

- (NSArray *)contents {
	return [self contentsScanIfNeeded:NO];
}

- (void)setContents:(NSArray *)newContents {
    @synchronized (self) { _contents = [newContents copy]; }
}

- (NSArray *)contentsScanIfNeeded:(BOOL)canScan {
	if (!self.isEnabled) return nil;

	if (self.isGroup) {
		NSMutableSet *childObjects = [NSMutableSet setWithCapacity:1];

		for (QSCatalogEntry *child in self.children) {
			[childObjects addObjectsFromArray:[child contentsScanIfNeeded:canScan]];
		}
		return [childObjects allObjects];
	}

    NSArray *contents;
    @synchronized (self) { contents = _contents; }
    if (!contents && canScan) return [self scanAndCache];
    return contents;
}

- (NSArray *)enabledContents
{
    NSArray *contents = self.contents;
    NSIndexSet *enabled = [contents indexesOfObjectsWithOptions:NSEnumerationConcurrent passingTest:^BOOL(QSObject *obj, NSUInteger idx, BOOL *stop) {
        return ![QSLib itemIsOmitted:obj];
    }];
    return [contents objectsAtIndexes:enabled];
}

- (void)captureScanSettings {
    NSDictionary *settings = self.sourceSettings;
    @synchronized (self) {
        if (![_scanSettingsSnapshot isEqual:settings]) {
            _scanSettingsSnapshot = CFBridgingRelease(CFPropertyListCreateDeepCopy(NULL, (__bridge CFPropertyListRef)settings, kCFPropertyListImmutable));
            settingsGeneration++;
        }
    }
}

- (NSDictionary *)scanSettingsSnapshot {
    @synchronized (self) { return _scanSettingsSnapshot; }
}

- (void)refresh:(BOOL)rescan {
    [self captureScanSettings];
    self.info[kItemModificationDate] = @([NSDate timeIntervalSinceReferenceDate]);
    [[NSNotificationCenter defaultCenter] postNotificationName:QSCatalogEntryChangedNotification object:self];
    if (rescan) [self scanAndCache];
}

- (QSCatalogEntry *)uniqueCopy {
	NSMutableDictionary *newDictionary = [self.info mutableCopy];
	if (self.isPreset) {
		newDictionary[kItemEnabled] = @(self.isEnabled);
#warning this is tampering with localization
		newDictionary[kItemName] = self.name;
	}
	newDictionary[kItemID] = [NSString uniqueString];

	QSCatalogEntry *newEntry = [[QSCatalogEntry alloc] initWithDictionary:newDictionary];
	if (self.children)
		newEntry.children = [self.children valueForKey:@"uniqueCopy"];

	return newEntry;
}

- (NSMutableDictionary *)sourceSettings {
    NSMutableDictionary *settings = self.info[kItemSettings];
    if (!settings) {
        settings = [[NSMutableDictionary alloc] init];
        self.info[kItemSettings] = settings;
    }
    return settings;
}


// Backward-compatibility
- (BOOL)deletable __attribute__((deprecated)) { return self.canBeDeleted; }

@end

@implementation QSCatalogEntry (OldStyleSourceSupport)

- (id)objectForKey:(NSString *)key {
	return self.info[key];
}

@end
