#import "QSFileSystemObjectSource.h"
#import "QSCatalogEntry_Private.h"
#import "QSParser.h"
#import "QSObject.h"
#import "QSObjectCell.h"

#import "QSLibrarian.h"
#import "QSRegistry.h"
#import "QSLocalization.h"

#import "QSNotifications.h"
#import "QSVoyeur.h"

#import "QSObject_FileHandling.h"
#import "QSDirectoryParser.h"

#import "QSUTI.h"

#import "NSBundle_BLTRExtensions.h"

#import <objc/runtime.h>

// Sessions own their cleanup records. The legacy global watcher still has first-wins
// shared-path ownership; this record does not imply exclusive ownership.
static dispatch_queue_t QSWatchPreparationQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.blacktree.Quicksilver.watchPreparation", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static NSString *QSWatchRoot(NSDictionary *settings) {
    NSString *path = [settings[kItemPath] stringByResolvingWildcardsInPath];
    if (!path.length) return nil;
    if (!path.isAbsolutePath) {
        NSString *bundle = [[QSReg bundleWithIdentifier:settings[kItemBaseBundle]] bundlePath] ?: NSBundle.mainBundle.bundlePath;
        path = [bundle stringByAppendingPathComponent:path];
    }
    return path;
}

// NSString deliberately abbreviates /private/var on macOS; FSEvents uses realpath.
static NSString *QSCanonicalWatchPath(NSString *path) {
    char *resolved = realpath(path.fileSystemRepresentation, NULL);
    if (resolved) {
        NSString *canonical = [NSFileManager.defaultManager stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
        free(resolved);
        return canonical;
    }
    NSString *parent = path.stringByDeletingLastPathComponent;
    if ([parent isEqual:path] || !parent.length) return path;
    return [QSCanonicalWatchPath(parent) stringByAppendingPathComponent:path.lastPathComponent];
}

static NSArray *QSWatchPaths(NSDictionary *settings) {
    NSString *root = QSWatchRoot(settings);
    if (!root) return @[];
    NSInteger depth = settings[kItemFolderDepth] ? [settings[kItemFolderDepth] integerValue] : 1;
    NSMutableOrderedSet *paths = [NSMutableOrderedSet orderedSetWithObject:root];
    if (depth != 0 && depth != 1) {
        NSArray *folders = [[QSDirectoryParser new] objectsFromPath:root depth:depth types:@[@"public.folder"] excludeTypes:nil descend:[settings[kItemDescendIntoBundles] boolValue]];
        for (QSObject *folder in folders) if (folder.singleFilePath) [paths addObject:folder.singleFilePath];
    }
    return paths.array;
}

// Private, instance-scoped seams keep tests away from production queues and singletons.
@interface QSCatalogEntry (QSFileWatchDependencies)
- (dispatch_queue_t)fileWatchPreparationQueue;
- (NSArray *)fileWatchPathsForSettings:(NSDictionary *)settings;
- (QSVoyeur *)fileWatchRegistrationService;
@end

static const void *QSFileWatchSessionKey = &QSFileWatchSessionKey;

@interface QSFileWatchSession : NSObject
@property (nonatomic, weak) QSCatalogEntry *entry;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) QSVoyeur *registrar;
@property (nonatomic, copy) NSDictionary *settings;
@property (nonatomic) BOOL retryScheduled;
@property (nonatomic, strong) id scanObserver;
@property (nonatomic) BOOL recursive;
@property (nonatomic) NSUInteger rootsRevision;
@property (nonatomic, copy) NSDictionary *roots;
@property (nonatomic, copy) NSArray<NSProgress *> *subscriptions;
@property (nonatomic) BOOL cancelled;
@property (nonatomic) BOOL trusted;
@property (nonatomic) BOOL covered;
@property (nonatomic) NSUInteger dirty;
@property (nonatomic, strong) NSUUID *generation;
@property (nonatomic, copy) NSArray *registered;
@property (nonatomic, copy) NSSet *primary;
@property (nonatomic, copy) NSSet *extra;
@property (nonatomic, strong) NSProgress *coverage;
@property (nonatomic, strong) id observer;
@property (nonatomic, strong) id settingsObserver;
- (void)start;
- (void)cancel;
- (void)reconcile;
- (void)updateDependencies:(NSDictionary *)dependencies;
- (void)retryReconciliation;
@end

@implementation QSFileWatchSession
- (void)start {
    __weak QSFileWatchSession *weakSession = self;
    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    self.observer = [center addObserverForName:nil object:nil queue:nil usingBlock:^(NSNotification *note) {
        QSFileWatchSession *session = weakSession;
        BOOL match;
        @synchronized (session) {
            BOOL structural = [@[QSVoyeurWriteNotification, QSVoyeurDeleteNotification, QSVoyeurRenameNotification] containsObject:note.name];
            // Equality deliberately replaces the legacy per-path observer's pointer matching.
            match = !session.cancelled && ([session.primary containsObject:note.object] || (structural && [session.extra containsObject:note.object]));
            match = match && (structural || [note.name isEqual:QSVoyeurAttributeChangeNotification]);
            if (match) { session.trusted = NO; session.dirty++; }
        }
        if (match) [session reconcile];
    }];
    self.settingsObserver = [NSNotificationCenter.defaultCenter addObserverForName:QSCatalogEntryChangedNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        QSFileWatchSession *session = weakSession;
        QSCatalogEntry *entry = session.entry;
        if (entry && note.object == entry) {
            @synchronized (entry) {
                if (session == objc_getAssociatedObject(entry, QSFileWatchSessionKey) && ![session.settings isEqual:entry.scanSettingsSnapshot]) {
                    if (entry.watchTarget) [entry enableWatching];
                    else [entry disableWatching];
                }
            }
        }
    }];
    self.scanObserver = [NSNotificationCenter.defaultCenter addObserverForName:QSCatalogEntryIndexedNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        QSFileWatchSession *session = weakSession;
        if (note.object == session.entry && [note.userInfo[@"success"] isEqual:@NO]) [session retryReconciliation];
    }];
    dispatch_async(self.queue, ^{
        @synchronized (self) { if (self.cancelled) return; }
        if (self.recursive) { [self updateDependencies:@{}]; return; }
        // The legacy parser cannot interrupt a walk; cancellation prevents its registration.
        NSArray *primary = [self.entry fileWatchPathsForSettings:self.settings];
        NSArray *extra = self.settings[kQSWatchPaths] ?: @[];
        NSMutableOrderedSet *all = [NSMutableOrderedSet orderedSetWithArray:primary];
        [all addObjectsFromArray:extra];
        @synchronized (self) {
            if (self.cancelled) return;
            self.primary = [NSSet setWithArray:primary];
            self.extra = [NSSet setWithArray:extra];
            self.registered = all.array;
        }
        QSVoyeur *watcher = self.registrar;
        [watcher addPaths:primary notifyingAbout:QSVoyeurEventWrite | QSVoyeurEventDelete | QSVoyeurEventRename coverage:nil];
        self.coverage = [watcher addPaths:extra notifyingAbout:QSVoyeurEventAll coverage:nil];
        self.coverage = [watcher addPaths:all.array notifyingAbout:QSVoyeurEventAll coverage:^(BOOL covered) {
            QSFileWatchSession *session = weakSession;
            @synchronized (session) {
                if (!session || session.cancelled) return;
                session.covered = covered;
                session.trusted = NO;
            }
            if (covered) [session reconcile];
        }];
    });
}

- (BOOL)isCurrentSession {
    QSCatalogEntry *entry = self.entry;
    if (!entry) return NO;
    @synchronized (entry) {
        return self == objc_getAssociatedObject(entry, QSFileWatchSessionKey) && self.settings == entry.scanSettingsSnapshot;
    }
}

- (void)updateDependencies:(NSDictionary *)dependencies {
    if (!self.recursive || ![self isCurrentSession]) return;
    NSString *root = QSWatchRoot(self.settings);
    if (!root) return;
    NSMutableDictionary *roots = [dependencies mutableCopy];
    NSNumber *isLink;
    [[NSURL fileURLWithPath:root] getResourceValue:&isLink forKey:NSURLIsSymbolicLinkKey error:nil];
    NSString *linkParent = isLink.boolValue ? QSCanonicalWatchPath(root.stringByDeletingLastPathComponent) : nil;
    NSString *linkPath = linkParent ? [linkParent stringByAppendingPathComponent:root.lastPathComponent] : nil;
    if (linkParent) roots[linkParent] = @1; // Cover the link's own lifecycle as well as its target.
    for (NSString *extra in self.settings[kQSWatchPaths]) if (extra.length) roots[extra] = @1;
    roots[root] = self.settings[kItemFolderDepth] ?: @1;
    NSUInteger revision;
    @synchronized (self) {
        if (self.cancelled || [self.roots isEqual:roots]) return;
        self.roots = [roots copy];
        revision = ++self.rootsRevision;
        self.covered = NO;
        self.trusted = NO;
        self.dirty++;
    }
    dispatch_async(self.queue, ^{
        if (![self isCurrentSession]) return;
        @synchronized (self) { if (self.cancelled || revision != self.rootsRevision) return; }
        NSArray *old = self.subscriptions;
        NSMutableArray *tokens = [NSMutableArray array];
        NSMutableSet *pending = [NSMutableSet setWithArray:roots.allKeys];
        __weak QSFileWatchSession *weakSession = self;
        for (NSString *path in roots) {
            NSString *canonical = QSCanonicalWatchPath(path);
            NSProgress *token = [self.registrar subscribeToPath:path handler:^(NSString *eventPath, uint32_t flags) {
                QSFileWatchSession *session = weakSession;
                if ([path isEqual:linkParent] && ([eventPath isEqual:linkPath] ||
                    ([linkPath hasPrefix:[eventPath stringByAppendingString:@"/"]] &&
                     (flags & (kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped))))) {
                    QSCatalogEntry *entry = session.entry;
                    if (entry) @synchronized (entry) {
                        if (session == objc_getAssociatedObject(entry, QSFileWatchSessionKey)) [entry enableWatching];
                    }
                    return;
                }
                if ([path isEqual:linkParent] && ![session.settings[kQSWatchPaths] containsObject:linkParent]) return;
                if (![QSDirectoryParser eventAtPath:eventPath affectsRoot:canonical depth:[roots[path] integerValue] settings:session.settings flags:flags]) return;
                @synchronized (session) {
                    if (!session || session.cancelled || revision != session.rootsRevision) return;
                    session.trusted = NO;
                    session.dirty++;
                }
                [session reconcile];
            } coverage:^(BOOL covered) {
                QSFileWatchSession *session = weakSession;
                @synchronized (session) {
                    if (!session || session.cancelled || revision != session.rootsRevision) return;
                    if (!covered) { session.covered = NO; session.trusted = NO; return; }
                    [pending removeObject:path];
                    if (pending.count) return;
                    session.covered = YES;
                }
                [session reconcile];
            }];
            [tokens addObject:token];
        }
        self.subscriptions = tokens;
        for (NSProgress *token in old) [token cancel];
    });
}

- (void)reconcile {
    @synchronized (self) {
        if (self.cancelled || !self.covered) return;
    }
    __weak QSFileWatchSession *weakSession = self;
    NSUInteger dirty;
    @synchronized (self) { dirty = self.dirty; }
    [self.entry requestScanForToken:self.generation completion:^(BOOL success) {
        QSFileWatchSession *session = weakSession;
        @synchronized (session) {
            if (!session || session.cancelled) return;
            session.trusted = success && session.covered && session.dirty == dirty;
        }
        if (!success) [session retryReconciliation];
    }];
    BOOL cancelled;
    @synchronized (self) { cancelled = self.cancelled; }
    if (cancelled) [self.entry cancelScanRequestForToken:self.generation];
}

- (void)retryReconciliation {
    @synchronized (self) {
        self.trusted = NO;
        if (self.cancelled || !self.covered || self.retryScheduled) return;
        self.retryScheduled = YES;
    }
    __weak QSFileWatchSession *weakSession = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        QSFileWatchSession *session = weakSession;
        @synchronized (session) { session.retryScheduled = NO; }
        [session reconcile];
    });
}

- (void)cancel {
    @synchronized (self) { self.cancelled = YES; self.trusted = NO; }
    if (self.observer) [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self.observer];
    if (self.settingsObserver) [NSNotificationCenter.defaultCenter removeObserver:self.settingsObserver];
    if (self.scanObserver) [NSNotificationCenter.defaultCenter removeObserver:self.scanObserver];
    self.scanObserver = nil;
    self.observer = nil;
    self.settingsObserver = nil;
    [self.entry cancelScanRequestForToken:self.generation];
    dispatch_async(self.queue, ^{
        [self.coverage cancel];
        for (NSProgress *token in self.subscriptions) [token cancel];
        [self.registrar removePaths:self.registered ?: @[]];
    });
}
@end


@implementation QSFileSystemObjectSource

+ (NSMenu *)parserMenuForPath:(NSString *)path {
	NSMenu *_parserMenu = [[NSMenu alloc] initWithTitle:kQSFSParsers];

	[_parserMenu addItemWithTitle:@"None" action:nil keyEquivalent:@""];
	[_parserMenu addItem:[NSMenuItem separatorItem]];
	NSMutableDictionary *parsers = [QSReg instancesForTable:kQSFSParsers];

	NSMenuItem *item;
	for(NSString *key in parsers) {
		if (![[parsers objectForKey:key] validParserForPath:path]) continue;

		NSString *title = [[NSBundle bundleForClass:NSClassFromString(key)] safeLocalizedStringForKey:key value:key table:@"QSParser.name"];
		if ([title isEqualToString:key]) title = [[NSBundle mainBundle] safeLocalizedStringForKey:key value:key table:@"QSParser.name"];

		item = (NSMenuItem *)[_parserMenu addItemWithTitle:title action:nil keyEquivalent:@""];
		[item setRepresentedObject:key];
	}
	return _parserMenu;
}

- (id)init {
	self = [super init];
	if (self != nil) {
	}
	return self;
}

- (NSImage *)iconForEntry:(QSCatalogEntry *)entry {
	NSWorkspace *workspace = [NSWorkspace sharedWorkspace];
    NSMutableDictionary *settings = entry.sourceSettings;
	if (!settings) return [workspace iconForFile:@"/Volumes"];
	NSFileManager *manager = [NSFileManager defaultManager];
	NSString *path = entry.fullWatchPath;
	BOOL isDirectory, exists;
	exists = [manager fileExistsAtPath:path isDirectory:&isDirectory];
	NSImage *theImage = (exists?[workspace iconForFile:path] : [QSResourceManager imageNamed:@"Question"]);
	[theImage setSize:QSSize16];
	return theImage;
	// [aCell setTextColor:(exists?[NSColor blackColor] :[NSColor grayColor])];
}

- (BOOL)isVisibleSource {return YES;}
- (BOOL)usesGlobalSettings {return NO;}

- (NSString *)tokenField:(NSTokenField *)tokenField editingStringForRepresentedObject:(id)representedObject {
    NSString * type = (__bridge_transfer NSString *)UTTypeCopyPreferredTagWithClass((__bridge CFStringRef)representedObject, kUTTagClassFilenameExtension);
    if (!type) {
        return representedObject;
    }
	return type;
}

- (NSString *)UTIForString:(NSString *)editingString {
    if (QSIsUTI(editingString)) {
        // editing string is already a UTI
        return editingString;
    }
    
    NSString *type = nil;
    // Try to get the UTI from the extension/string
    if ([editingString hasPrefix:@"'"]) {
        // 'xxxx' strings are OS types
        // p_j_r WARNING When a UTI manager is created, the trimming business should be dealt with there
        NSString *OSTypeAsString = [editingString stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"'"]];
        type = (__bridge_transfer NSString *)UTTypeCreatePreferredIdentifierForTag(kUTTagClassOSType, (__bridge CFStringRef)OSTypeAsString, NULL);
        if ([type hasPrefix:@"dyn"]) {
            // some OS types are all uppercase (e.g. 'APPL' == application, 'fold' == folder), some are all lower. Be forgiving to the user
            for (NSString *caseChangedOSType in @[[OSTypeAsString uppercaseString], [OSTypeAsString lowercaseString]]) {
                NSString *testType = (__bridge_transfer NSString *)UTTypeCreatePreferredIdentifierForTag(kUTTagClassOSType, (__bridge CFStringRef)caseChangedOSType, NULL);
                if (![testType hasPrefix:@"dyn"]) {
                    type = testType;
                    break;
                }
            }
        }
    } else if ([[editingString lowercaseString] isEqualToString:@"folder"]) {
        // if the user has entered 'folder' (to exclude a folder), return its UTI
        type = (NSString *)kUTTypeFolder;
    } else {
        if ([editingString hasPrefix:@"."]) {
            editingString = [editingString substringFromIndex:1];
        }
        type = QSUTIForExtensionOrType(editingString, 0);
    }
	return type;
}

// The represented object should always be a UTI
- (id)tokenField:(NSTokenField *)tokenField representedObjectForEditingString:(NSString *)editingString {
    return [self UTIForString:editingString];
}

- (BOOL)tokenField:(NSTokenField *)tokenField hasMenuForRepresentedObject:(id)representedObject {
    return UTTypeConformsTo((__bridge CFStringRef)representedObject, (__bridge CFStringRef)@"public.item");
}

- (NSMenu *)tokenField:(NSTokenField *)tokenField menuForRepresentedObject:(id)representedObject {
	NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem *menuItem = [NSMenuItem new];
    [menuItem setTitle:representedObject];
    [menu addItem:menuItem];
	return menu;
}

- (NSString *)tokenField:(NSTokenField *)tokenField displayStringForRepresentedObject:(id)representedObject {
    
	NSString *description = (__bridge_transfer NSString *)UTTypeCopyDescription((__bridge CFStringRef)representedObject);
	if (!description || [description isEqualToString:@"content"]) {
        // show the file extension if there's no description, or if is the unhelpful 'content' string
        NSString *fileExtension = (__bridge_transfer NSString *)UTTypeCopyPreferredTagWithClass((__bridge CFStringRef)representedObject, kUTTagClassFilenameExtension);
        if (!fileExtension && QSIsUTI(representedObject)) {
            return representedObject;
        }
        return [NSString stringWithFormat:@".%@", fileExtension ? fileExtension : representedObject];
	}
	return description;
}

- (NSView *)settingsView {
	if (![super settingsView])
		[NSBundle loadNibNamed:NSStringFromClass([self class]) owner:self];
	return [super settingsView];
}

- (BOOL)selectionIsEditable { return !self.selectedEntry.isPreset; }

- (void)populateFields {
	NSMutableDictionary *settings = self.selectedEntry.sourceSettings;

	NSString *path = [settings objectForKey:kItemPath];
	[itemLocationField setStringValue:(path ? path : @"")];
	NSString *fullPath = self.selectedEntry.fullWatchPath;

	NSString *parser = [settings objectForKey:kItemParser];

	[itemParserPopUp setMenu:[QSFileSystemObjectSource parserMenuForPath:fullPath]];

	NSInteger parserEntry = [itemParserPopUp indexOfItemWithRepresentedObject:parser];
	[itemParserPopUp selectItemAtIndex:(parserEntry == -1?0:parserEntry)];

	BOOL isDirectory, exists;
	exists = fullPath && [[NSFileManager defaultManager] fileExistsAtPath:fullPath isDirectory:&isDirectory];

	if ([[settings objectForKey:kItemParser] isEqualToString:@"QSDirectoryParser"] && (exists) ) {
		[itemOptionsView setContentView:itemFolderOptions];
		NSNumber *depth = [settings objectForKey:kItemFolderDepth];
		NSInteger depthInt = (depth?[depth integerValue] : 1);
		if (depthInt == -1 || depthInt > 8) depthInt = 8;
		[itemFolderDepthSlider setDoubleValue:9-depthInt];
	} else {
		[itemOptionsView setContentView:nil];
	}

	bool validItem = (settings != nil);

	[itemLocationShowButton setEnabled:exists];

	[itemSkipItemSwitch setState:([[settings objectForKey:kItemSkipItem] boolValue])];
	[itemSkipItemSwitch setEnabled:parserEntry >= 0];
	[itemParserPopUp setEnabled:validItem];
	[itemLocationField setEnabled:YES];
}

//Item Fields

- (IBAction)setValueForSender:(id)sender {
	NSMutableDictionary *settings = self.selectedEntry.sourceSettings;

	if (sender == itemLocationField) {
        // Box showing the path to the current catalog item
		[settings setObject:[sender stringValue] forKey:kItemPath];
    }
	else if (sender == itemSkipItemSwitch) {
        // "Omit source" checkbox
		[settings setObject:[NSNumber numberWithBool:[(NSButton *)sender state]] forKey:kItemSkipItem];
    }
	else if (sender == itemFolderDepthSlider) {
        // Slider for setting depth
		NSInteger depth = (9-[itemFolderDepthSlider integerValue]);
		if (depth>7) depth = -1;
		[settings setObject:[NSNumber numberWithInteger:depth] forKey:kItemFolderDepth];
	} else if (sender == itemParserPopUp) {
        // 'Include Contents' popup menu
		NSString *parserName = [[sender selectedItem] representedObject];
		if (parserName)
			[settings setObject:[[sender selectedItem] representedObject] forKey:kItemParser];
		else
			[settings removeObjectForKey:kItemParser];
	}
    [self.selectedEntry refresh:NO];
    [self.selectedEntry invalidateIndex:nil];
	[self populateFields];
}

- (BOOL)textShouldEndEditing:(NSText *)aTextObject { return YES;  }

- (IBAction)endContainingSheet:(id)sender {
	NSWindow *win = [sender window];
	[win makeFirstResponder:win];
	[NSApp endSheet:win];
	[win orderOut:self];
}

- (void)enableEntry:(QSCatalogEntry *)entry {
	if (entry.watchTarget) {
		[entry enableWatching];
	}
}

- (void)disableEntry:(QSCatalogEntry *)entry {
	if (entry.watchTarget) {
		[entry disableWatching];
	}
}

- (NSArray *)objectsForEntry:(QSCatalogEntry *)theEntry {
    if (NSThread.isMainThread) [theEntry captureScanSettings];
    NSDictionary *settings;
    QSFileWatchSession *session;
    @synchronized (theEntry) {
        settings = theEntry.scanSettingsSnapshot;
        session = objc_getAssociatedObject(theEntry, QSFileWatchSessionKey);
    }
	NSFileManager *manager = [NSFileManager defaultManager];
	NSString *path = nil;
	NSMutableArray *containedItems = [NSMutableArray arrayWithCapacity:1];

	path = QSWatchRoot(settings);

    if (!path.length) return @[];
    NSError *error = nil;
    if (![manager attributesOfItemAtPath:path error:&error]) {
        if ([error.domain isEqual:NSCocoaErrorDomain] && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)) {
            [session updateDependencies:@{}]; // Keep the lexical root; retire targets discovered in the old tree.
            return @[];
        }
        [theEntry preserveContentsOnScanFailure];
        return nil;
    }

	NSString *parser = [settings objectForKey:kItemParser];

	if (parser) {
		id instance = [QSReg getClassInstance:parser];
        NSArray *objects;
        if ([instance isMemberOfClass:QSDirectoryParser.class]) {
            NSMutableDictionary *dependencies = session.recursive ? [NSMutableDictionary dictionary] : nil;
            objects = [instance objectsFromPath:path withSettings:settings watchDependencies:dependencies];
            if (!objects) {
                [theEntry preserveContentsOnScanFailure];
                return nil;
            }
            if (dependencies) [session updateDependencies:dependencies];
        } else {
            // Plugins can subclass the built-in parser and override this original entry point.
            objects = [instance objectsFromPath:path withSettings:settings];
        }
        if (!objects) return nil;
        [containedItems setArray:objects];
	}

	if (!parser || ![[settings objectForKey:kItemSkipItem] boolValue]) {
		QSObject *mainObject = [QSObject fileObjectWithPath:path];
		[containedItems addObject:mainObject];
	}
	return containedItems;
}

- (IBAction)showFile:(id)sender {
    NSString *filePath = self.selectedEntry.fullWatchPath;
    [[NSWorkspace sharedWorkspace] selectFile:filePath inFileViewerRootedAtPath:@""];
}

- (IBAction)chooseFile:(id)sender { [self chooseFile];  }

- (BOOL)chooseFile {
	NSOpenPanel *openPanel = [NSOpenPanel openPanel];
	NSString *oldFile = [[itemLocationField stringValue] stringByStandardizingPath];
	[openPanel setCanChooseDirectories:YES];
	[openPanel setDirectoryURL:oldFile ? [NSURL fileURLWithPath:[oldFile stringByDeletingLastPathComponent]] : nil];

    // open the choose file dialog box
	NSInteger result = [openPanel runModal];
    
    // user clicked cancel
	if (result == NSModalResponseCancel) {
        return NO;
    }
    
	[itemLocationField setStringValue:[[[openPanel URL] path] stringByAbbreviatingWithTildeInPath]];
	[self setValueForSender:itemLocationField];
	self.selectedEntry.name = [[openPanel URL] lastPathComponent];
    [self.selectedEntry refresh:NO];
	return YES;
}

- (BOOL)indexIsValidFromDate:(NSDate *)indexDate forEntry:(QSCatalogEntry *)theEntry {
    NSDictionary *settings = theEntry.scanSettingsSnapshot;

    if ([settings[kQSWatchTarget] boolValue]) {
        QSFileWatchSession *session;
        @synchronized (theEntry) { session = objc_getAssociatedObject(theEntry, QSFileWatchSessionKey); }
        @synchronized (session) {
            return session && !session.cancelled && session.trusted && ![[QSVoyeur sharedInstance] isDegraded];
        }
    }
    NSString *itemPath = QSWatchRoot(settings);
	if (!itemPath) return NO;

	NSFileManager *manager = [NSFileManager defaultManager];
	if (![manager fileExistsAtPath:itemPath isDirectory:nil]) return NO;

	if ([theEntry.modificationDate compare:indexDate] == NSOrderedDescending) return NO; //Catalog Specification is more recent than index

	NSNumber *depth = [settings objectForKey:kItemFolderDepth];
    NSDate *modDate = [manager path:itemPath wasModifiedAfter:indexDate depth:[depth integerValue]];
    return modDate == nil;
}

@end

@implementation QSCatalogEntry (QSFileSystemObjectSource)

- (dispatch_queue_t)fileWatchPreparationQueue { return QSWatchPreparationQueue(); }
- (NSArray *)fileWatchPathsForSettings:(NSDictionary *)settings { return QSWatchPaths(settings); }
- (QSVoyeur *)fileWatchRegistrationService { return [QSVoyeur sharedInstance]; }

- (void)setWatchTarget:(BOOL)shouldWatch {
	[self willChangeValueForKey:kQSWatchTarget];
	[self.sourceSettings setObject:[NSNumber numberWithBool:shouldWatch] forKey:kQSWatchTarget];
    [self captureScanSettings];
	[self didChangeValueForKey:kQSWatchTarget];
	if (shouldWatch) {
		[self enableWatching];
	} else {
		[self disableWatching];
	}
}

- (BOOL)watchTarget {
	return [[self.sourceSettings objectForKey:kQSWatchTarget] boolValue];
}

- (void)enableWatching {
    if (NSThread.isMainThread) [self captureScanSettings];
    @synchronized (self) {
        [self disableWatching];
        QSFileWatchSession *session = [QSFileWatchSession new];
        session.queue = [self fileWatchPreparationQueue];
        session.registrar = [self fileWatchRegistrationService];
        session.entry = self; // Established while alive; disable/dealloc never forms a weak reference.
        session.generation = NSUUID.UUID;
        session.settings = self.scanSettingsSnapshot;
        session.recursive = [session.settings[kItemParser] isEqual:@"QSDirectoryParser"];
        objc_setAssociatedObject(self, QSFileWatchSessionKey, session, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [session start];
    }
}

- (void)disableWatching {
    @synchronized (self) {
        QSFileWatchSession *session = objc_getAssociatedObject(self, QSFileWatchSessionKey);
        if (!session) return;
        [session cancel];
        objc_setAssociatedObject(self, QSFileWatchSessionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

- (NSString *)fullWatchPath { return QSWatchRoot(self.sourceSettings); }
- (NSArray *)fullWatchPaths { return QSWatchPaths(self.sourceSettings); }

@end
