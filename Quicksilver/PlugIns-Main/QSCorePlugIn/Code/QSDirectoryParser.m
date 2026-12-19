//
// QSDirectoryParser.m
// Quicksilver
//
// Created by Alcor on 4/6/05.
// Copyright 2005 Blacktree. All rights reserved.
//

#import "QSDirectoryParser.h"

#import "NDAlias+AliasFile.h"


@implementation QSDirectoryParser
- (BOOL)validParserForPath:(NSString *)path {
	BOOL isDirectory;
	[[NSFileManager defaultManager] fileExistsAtPath:[path stringByStandardizingPath] isDirectory:&isDirectory];
    
	return isDirectory;
}

- (NSArray *)objectsFromPath:(NSString *)path withSettings:(NSDictionary *)settings {
    return [self objectsFromPath:path withSettings:settings watchDependencies:nil];
}

- (NSArray *)objectsFromPath:(NSString *)path withSettings:(NSDictionary *)settings watchDependencies:(NSMutableDictionary *)dependencies {
	NSNumber *depth = [settings objectForKey:kItemFolderDepth];
	NSInteger depthValue = (depth?[depth integerValue] : 1);
    BOOL descendIntoBundles = [[settings objectForKey:kItemDescendIntoBundles] boolValue];

	NSMutableArray *types = [NSMutableArray array];
	for (NSString *type in [settings objectForKey:kItemFolderTypes]) {
        [types addObject:QSUTIForAnyTypeString(type)];
	}
    
    NSMutableArray *excludedTypes = [NSMutableArray array];
    for (NSString *excludedType in [settings objectForKey:kItemExcludeFiletypes]) {
        [excludedTypes addObject:QSUTIForAnyTypeString(excludedType)];
    }
    NSArray *objects = [self objectsFromPath:path depth:depthValue types:types excludeTypes:excludedTypes descend:descendIntoBundles dependencies:dependencies ancestors:[NSSet set]];
    return objects ? [[NSSet setWithArray:objects] allObjects] : nil;
}

- (NSArray *)objectsFromPath:(NSString *)path depth:(NSInteger)depth types:(NSArray *)types excludeTypes:(NSArray *)excludedTypes descend:(BOOL)descendIntoBundles {
    return [self objectsFromPath:path depth:depth types:types excludeTypes:excludedTypes descend:descendIntoBundles dependencies:nil ancestors:[NSSet set]];
}

- (NSArray *)objectsFromPath:(NSString *)path depth:(NSInteger)depth types:(NSArray *)types excludeTypes:(NSArray *)excludedTypes descend:(BOOL)descendIntoBundles dependencies:(NSMutableDictionary *)dependencies ancestors:(NSSet *)ancestors {
    NSString *canonical = [path stringByResolvingSymlinksInPath];
    if ([ancestors containsObject:canonical]) return @[];
    NSMutableSet *ancestry = [ancestors mutableCopy];
    [ancestry addObject:canonical];
    path = canonical; // Directory URL enumeration cannot enter a symbolic link itself.
#ifdef DEBUG
    NSDate *startDate = [NSDate date];
#endif
	BOOL isDirectory;
    NSFileManager *manager = [NSFileManager defaultManager];
	if (![manager fileExistsAtPath:path isDirectory:&isDirectory] || !isDirectory)
		return nil;

	if (depth > 0) depth--;
    else if (depth < 0) depth = -1;

    NSArray *properties = @[NSURLIsSymbolicLinkKey, NSURLIsAliasFileKey, NSURLIsDirectoryKey, NSURLTypeIdentifierKey, NSURLIsPackageKey];
    
    NSMutableArray *array = [NSMutableArray array];
    
    __block BOOL enumerationFailed = NO;
    NSDirectoryEnumerator *enumerator = [manager enumeratorAtURL:[NSURL fileURLWithPath:path]
                                      includingPropertiesForKeys:properties
                                                         options:NSDirectoryEnumerationSkipsHiddenFiles | NSDirectoryEnumerationSkipsPackageDescendants | NSDirectoryEnumerationSkipsSubdirectoryDescendants
                                                    errorHandler:^BOOL(NSURL *url, NSError *error) { NSLog(@"Directory enumeration failed at %@: %@", url, error); enumerationFailed = YES; return NO; }];
	if (!enumerator) return nil;

    for (NSURL *theURL in enumerator) {
        NSString *file = [theURL path];

        NSString *type = nil;

		NDAlias *aliasSource = nil; // So we can keep track of which alias was resolved
        NSString *aliasFile = nil;

        NSError *err;
        NSDictionary *resources = [theURL resourceValuesForKeys:properties error:&err];
        if (!resources) {
            // Do nothing. Still add the file to the catalog, just we will know little about it.
            // Typically, this error will only occur for sockets or fifos (since they're not actually files)
        }

        // Keep coverage for a dangling target while the link remains in the catalog.
        // Its later recreation produces no event beneath the lexical catalog root.
        if (depth && [resources[NSURLIsSymbolicLinkKey] boolValue]) {
            NSString *destination = [manager destinationOfSymbolicLinkAtPath:theURL.path error:nil];
            if (destination && !destination.isAbsolutePath) destination = [theURL.path.stringByDeletingLastPathComponent stringByAppendingPathComponent:destination];
            if (destination && ![manager fileExistsAtPath:destination]) dependencies[destination.stringByStandardizingPath] = @(depth);
        }
        isDirectory = [resources[NSURLIsDirectoryKey] boolValue];
        NSURL *targetURL = nil;

        if ([resources[NSURLIsAliasFileKey] boolValue]) {
            NSDictionary *newResources = [resources copy];
            targetURL = theURL;

            NSMutableSet *resolvedTargets = [NSMutableSet set];
            while ([newResources[NSURLIsAliasFileKey] boolValue]) {
                if ([resolvedTargets containsObject:targetURL.path]) break;
                [resolvedTargets addObject:targetURL.path];
                // NB: `NSURLIsAliasFileKey` AND `NSURLIsSymbolicLinkKey`
                // are BOTH true for symlinks (only the former for aliases,
                // or even aliases to symlinks)

                if ([newResources[NSURLIsSymbolicLinkKey] boolValue]) {
                    NSURL *newTarget = [targetURL URLByReallyResolvingSymlinksInPath];
                    if ([newTarget isEqual:targetURL])
                        break;
                    targetURL = newTarget;
                } else {
                    BOOL stale = NO;
                    NSURL *resolvedURL = [NSURL URLByResolvingBookmarkAtURL:targetURL
                                                               options:NSURLBookmarkResolutionWithoutUI | NSURLBookmarkResolutionWithoutMounting
                                                   bookmarkDataIsStale:&stale
                                                                 error:&err];

                    if (!resolvedURL) {
                        NSLog(@"Error resolving %@alias at %@: %@", (stale ? @"stale " : @""), theURL, err);
                        break;
                    }
                    targetURL = resolvedURL;
                }
                newResources = [targetURL resourceValuesForKeys:properties error:&err];
            }
        } else {
            isDirectory = [resources[NSURLIsDirectoryKey] boolValue];
        }

        if (targetURL && targetURL != theURL) {
            /* This was a symlink or an alias, grab the correct information */
            aliasSource = [NDAlias aliasWithContentsOfFile:file];
            aliasFile = file;
            file = [targetURL path];
            [manager fileExistsAtPath:file isDirectory:&isDirectory];
            [[NSURL fileURLWithPath:file] getResourceValue:&type forKey:NSURLTypeIdentifierKey error:nil];
		}
        if (!type) {
            type = resources[NSURLTypeIdentifierKey];
        }

        // Check if the type is wanted, or not
        BOOL include = NO;
        if (![types count]) {
            include = YES;
        } else {
            for (NSString *requiredType in types) {
                if (QSTypeConformsTo(type, requiredType)) {
                    include = YES;
                    break;
                }
            }
        }
        for (NSString *excludedType in excludedTypes) {
            if (QSTypeConformsTo(type, excludedType)) {
                include = NO;
            }
        }
        
        if (include) {
            QSObject *obj = [QSObject fileObjectWithFileURL:theURL];
            if (aliasSource) [obj setObject:[aliasSource data] forType:QSAliasDataType];
            if (aliasFile) [obj setObject:aliasFile forType:QSAliasFilePathType];
            if (obj) [array addObject:obj];
        }
        
        BOOL shouldDescend = YES;
        if (![[self class] mayTraverseResources:resources descendIntoBundles:descendIntoBundles])
            shouldDescend = NO;
        
        if (depth && isDirectory && shouldDescend) {
            // Retain each target's remaining depth. An ancestry set stops cycles without
            // discarding a legitimate second logical path to the same target.
            if (targetURL && ![file isEqual:theURL.path]) {
                NSNumber *previous = dependencies[file];
                if (!previous || depth < 0 || (previous.integerValue >= 0 && previous.integerValue < depth)) dependencies[file] = @(depth);
            }
            NSString *traversalPath = file; // URL directory enumeration does not follow a symlink root.
            NSArray *children = [self objectsFromPath:traversalPath depth:depth types:types excludeTypes:excludedTypes descend:descendIntoBundles dependencies:dependencies ancestors:ancestry];
            if (!children) return nil;
            [array addObjectsFromArray:children];
        }
    }
    
    // Ensure enumerator is released, freeing file descriptors
    enumerator = nil;

#ifdef DEBUG
    if (VERBOSE) {
        NSLog(@"Scanning %@ took %ld µs",path,(long)(-[startDate timeIntervalSinceNow]*1000000));
    }
#endif
	return enumerationFailed ? nil : array;
}


+ (BOOL)mayTraverseResources:(NSDictionary *)resources descendIntoBundles:(BOOL)descend {
    return descend || ![resources[NSURLIsPackageKey] boolValue];
}

+ (BOOL)eventAtPath:(NSString *)path affectsRoot:(NSString *)root depth:(NSInteger)depth settings:(NSDictionary *)settings flags:(uint32_t)flags {
    uint32_t broad = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount;
    if (flags & broad) return YES;
    if ([path isEqual:root]) return YES;
    if ([root hasPrefix:[path stringByAppendingString:@"/"]] && (flags & (kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed))) return YES;
    NSString *prefix = [root isEqual:@"/"] ? @"/" : [root stringByAppendingString:@"/"];
    if (![path hasPrefix:prefix]) return NO;
    NSArray *components = [[path substringFromIndex:prefix.length] pathComponents];
    if (depth >= 0 && components.count > MAX(depth, 1)) return NO;
    // Visibility/package transitions can make previously excluded items enter the catalog.
    uint32_t metadata = kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemFinderInfoMod | kFSEventStreamEventFlagItemXattrMod;
    if (flags & metadata) return YES;
    NSString *current = root;
    for (NSUInteger i = 0; i < components.count; i++) {
        current = [current stringByAppendingPathComponent:components[i]];
        NSDictionary *resources = [[NSURL fileURLWithPath:current] resourceValuesForKeys:@[NSURLIsHiddenKey, NSURLIsPackageKey] error:nil];
        if (!resources) return YES; // Removed or unreadable metadata is ambiguous.
        if ([resources[NSURLIsHiddenKey] boolValue]) return NO;
        if (i + 1 < components.count && ![self mayTraverseResources:resources descendIntoBundles:[settings[kItemDescendIntoBundles] boolValue]]) return NO;
    }
    return YES;
}

@end
