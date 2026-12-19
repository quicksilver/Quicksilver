#import "QSObjectCell.h"

#import "QSObject.h"
#import "QSObject_Menus.h"

#import "QSAction.h"
#import "QSExecutor.h"
#import "QSCommand.h"

#import "QSObjectFormatter.h"

#import "QSResourceManager.h"
#import <QSFoundation/QSFoundation.h>
#import "QSSearchObjectView.h"
#import "QSNullObject.h"

#import "QSBadgeImage.h"

#define countBadgeTextAttributes [NSDictionary dictionaryWithObjectsAndKeys:[NSFont boldSystemFontOfSize:24] , NSFontAttributeName, [NSColor whiteColor] , NSForegroundColorAttributeName, nil]

@interface QSObjectCell() {
	BOOL stylesLoaded;
}
- (NSAttributedString *)attributedTitleForObject:(QSObject *)object withFrame:(NSRect)cellFrame inView:(NSView *)controlView;
@end

@implementation QSObjectCell


+ (NSFocusRingType) defaultFocusRingType {
	return NSFocusRingTypeNone;
}
- (NSTextView *)fieldEditorForView:(NSView *)aControlView
{
  if (!fieldEditor) {
    fieldEditor = [[NSTextView alloc] initWithFrame:NSZeroRect];
    [fieldEditor setFieldEditor:YES];
    [fieldEditor setRichText:NO];
  }
  return fieldEditor;
}
- (id)initTextCell:(NSString *)aString {

	if (self = [super initTextCell:aString]) {
        [self setTitle:@""];
        [self setTransparent:YES];
		self.showsRichText = NO;
		[self setImagePosition:NSImageLeft];
		[self setShowsFirstResponder:YES];
		[self setFont:[NSFont systemFontOfSize:12.0]];
		[self setNameFont:nil];
		[self setDetailsFont:nil];
        cellRadiusFactor = 9;
		showDetails = YES;
		autosize = YES;
		[self setHighlightsBy:NSChangeBackgroundCellMask];
		// [self setBezelStyle:NSRegularSquareBezelStyle];
		[self setBordered:NO];
		[self setBezeled:NO];
		[self setAlignment:NSLeftTextAlignment];
		[self setState:NSOffState];
		[self setImagePosition:-1];
		[self setRepresentedObject:nil];
        [self setImageScaling:NSImageScaleProportionallyUpOrDown];
		stylesLoaded = NO;
		// NSLog(@"%d pos", [self imagePosition]);
		//[self setFormatter:[[[QSObjectFormatter alloc] init] autorelease]];
		// [self setShowsBorderOnlyWhileMouseInside:YES];
	}
	return self;
}

- (void)setImagePosition:(NSCellImagePosition)aPosition {
	autosize = (aPosition > 5);
	[super setImagePosition:aPosition];
}



- (BOOL)acceptsFirstResponder {return YES;}
- (BOOL)showsFirstResponder {return YES;}

- (BOOL)isOpaque {
	return NO;
}
/*
 - (BOOL)_shouldSetHighlightToFlag:(BOOL)fp8 {
	 NSLog(@"%d", fp8);
 }
 */


- (NSRect) titleRectForBounds:(NSRect)theRect {

	NSCellImagePosition pos = [self imagePosition];
	if (autosize) {
		BOOL wideDraw = NSWidth(theRect) /NSHeight(theRect) > 2;
		if (wideDraw || [self isBezeled])
			pos = NSImageLeft;
		else
			pos = NSImageAbove;
	}

	switch (pos) {
		case NSNoImage:
			return NSZeroRect;
		case NSImageOnly:
		case NSImageOverlaps:
			return theRect;
		case NSImageLeft:

			theRect.origin.x += NSHeight(theRect) * 18/16 + 4;
			// theRect.origin.y++;
			theRect.size.width -= theRect.size.height* 18/16 + 4;
			theRect = NSInsetRect(theRect, NSHeight(theRect) /16, 0);
			break;
		case NSImageRight:
			theRect.origin.x += theRect.size.width-theRect.size.height;
			theRect.size.width = theRect.size.height;
			break;
		case NSImageBelow:
			theRect.origin.y += theRect.size.height-16;
			theRect.size.height = 16;
			break;
		case NSImageAbove:
			theRect.size.height = 16;
			break;
		default:
			break;
	}

	// logRect(theRect);
	return theRect;
}




- (BOOL)hasBadge {
	return [[self representedObject] primaryCount] >1;
}

- (NSRect) imageRectForBounds:(NSRect)theRect {
	// NSLog(@"-------");
	// logRect(theRect);
	NSCellImagePosition pos = [self imagePosition];
	if (autosize) {
		BOOL wideDraw = NSWidth(theRect) /NSHeight(theRect) > 2;
		if (wideDraw || [self isBezeled])
			pos = NSImageLeft;
		else
			pos = NSImageAbove;
		//	 if ([self isBezeled]) m
		//		 theRect = NSMakeRect(12, 1, 16, 16);
	}

	switch (pos) {
		case NSNoImage:
			return NSZeroRect;
		case NSImageOnly:
		case NSImageOverlaps:
			return theRect;
		case NSImageLeft:
			theRect.size.width = theRect.size.height;
			break;
		case NSImageRight:
			theRect.origin.x += theRect.size.width-theRect.size.height;
			theRect.size.width = theRect.size.height;
			break;
		case NSImageBelow:
			theRect.size.height -= 16;
			break;
		case NSImageAbove:
			theRect.size.height -= 16;
			theRect.origin.y += 16;
			break;
		default:
			break;
	}
	if ([self isBezeled] && NSHeight(theRect) <= 20) {
		theRect.origin.y += 1 + ((NSHeight(theRect)-16) / 2);
		theRect.size.height = 15;

	}
	if (!NSEqualSizes(iconSize, NSZeroSize) ) {
		theRect = NSIntersectionRect(centerRectInRect(rectFromSize(iconSize), theRect), theRect);

		//logRect(theRect);
	}
	return theRect;
}

- (NSRect) badgeRectForBounds:(NSRect)theRect badgeImage:(NSImage *)image {

	BOOL wideDraw = NSWidth(theRect) /NSHeight(theRect) > 2;
	NSRect countImageRect = rectFromSize([image size]);
	if ([self isBezeled]) {
		theRect = NSInsetRect(theRect, 6, 0);
		NSRect imageRect = sizeRectInRect(rectFromSize([image size]), theRect, NO);
		imageRect = NSOffsetRect(imageRect, NSMaxX(theRect) -NSMaxX(imageRect), NSMaxY(theRect)-NSMaxY(imageRect));
		return imageRect;

	} else if (wideDraw) {
		// theRect = NSInsetRect(theRect, 6, 0);
		NSRect imageRect = sizeRectInRect(rectFromSize([image size]), NSMakeRect(0, 0, 22, 22), NO);
		imageRect = NSOffsetRect(imageRect, NSMaxX(theRect) -NSMaxX(imageRect), NSMaxY(theRect)-NSMaxY(imageRect));
		return imageRect;
	} else {
		NSRect imageRect = [self imageRectForBounds:theRect];
		return alignRectInRect(countImageRect, imageRect, 3);
	}
	return theRect;
}

- (NSRect) countBadgeRectForBadgeBounds:(NSRect)theRect {

	return theRect;
}


- (NSRect) drawingRectForBounds:(NSRect)theRect {
	NSRect superRect = [super drawingRectForBounds:theRect];
	if ([self isBezeled]) {
		return NSInsetRect(theRect, NSHeight(theRect) /2, NSHeight(superRect)/18);
	}
	// return theRect;
	return NSInsetRect(superRect, NSHeight(superRect) /18, NSHeight(superRect)/18);
}

- (void)calcDrawInfo:(NSRect)aRect {
	[super calcDrawInfo:aRect];
}



- (void)drawWithFrame:(NSRect)cellFrame inView:(NSView *)controlView {
	BOOL isFirstResponder = [[controlView window] firstResponder] == controlView && ![controlView isKindOfClass:[NSTableView class]];
	// BOOL isKey = [[controlView window] isKeyWindow];


	NSColor *fillColor;
	NSColor *strokeColor;


	//logRect(drawingRect);
	BOOL dropTarget = ([self isHighlighted] && ([self highlightsBy] & NSChangeBackgroundCellMask) && ![self isBezeled]);

	if (isFirstResponder) {
		fillColor = [self highlightColor];
		//if (![self isHighlighted]) fillColor = [fillColor colorWithAlphaComponent:(isKey?1.0:0.5)];
	} else {
		fillColor = [[self textColor] colorWithAlphaComponent:0.075];
	}

		if (dropTarget) {

			fillColor = [fillColor blendedColorWithFraction:0.1 ofColor:[self textColor] ?[self textColor] :[NSColor textColor]];
		}
	strokeColor = [[self textColor] colorWithAlphaComponent:dropTarget?0.4:0.2];

	[fillColor setFill];
	[strokeColor setStroke];

	NSBezierPath *roundRect = [NSBezierPath bezierPath];
	if ([self isBezeled]) {
		//NSLog(@"%d", [self highlightsBy]);
		if ([self highlightsBy] || isFirstResponder) {
			QSObject *drawObject = [self representedObject];
			BOOL action = [drawObject respondsToSelector:@selector(argumentCount)];
			NSInteger argCount = (action ? [(QSAction *)drawObject argumentCount] : 0);
			//BOOL indentRight = (indentLeft && [drawObject argumentCount] >1);
			NSRect borderRect = NSInsetRect(cellFrame, 2.25, 2.25);
			[roundRect setLineWidth:1.5];
			[roundRect appendBezierPathWithRoundedRectangle:borderRect withRadius:NSHeight(borderRect) /2 indent:argCount];
			[roundRect fill];
			[roundRect stroke];
		}
	} else if ([self highlightsBy] && (isFirstResponder || [self state]) ) {
		[roundRect appendBezierPathWithRoundedRectangle:cellFrame withRadius:NSHeight(cellFrame)/cellRadiusFactor];
		[roundRect fill];
		//[roundRect setFlatness:0.0];
		//[roundRect setLineWidth:3.25];
		//[roundRect stroke];

	}
	[self drawInteriorWithFrame:NSIntegralRect([self drawingRectForBounds:cellFrame]) inView:controlView];
}

- (NSImage *)image {
    if ([[self representedObject] respondsToSelector:@selector(icon)]) {
        return [[self representedObject] icon];
    }
	return nil;
}

- (NSSize) iconSize { return iconSize;  }
- (void)setIconSize:(NSSize)anIconSize {
	iconSize = anIconSize;
}


- (NSSize) cellSize {
	NSSize size = NSZeroSize;
	size.height = 18;
	if ([self representedObject]) {
		size.width = [[[self representedObject] displayName] sizeWithAttributes:[NSDictionary dictionaryWithObjectsAndKeys:[self font] , NSFontAttributeName, nil]].width+48;
		if ([self isBezeled] && [self hasBadge])
			size.width += 16;
		// ***warning  *this should change based on the badge
	} else {
		size.width = 128;
    }

	return size;

}

- (void)highlightRect:(NSRect) highlightRect inView:(NSView *)controlView {
	highlightRect = NSInsetRect(highlightRect, -highlightRect.size.height/16, -highlightRect.size.height/16);
	[[[NSColor blackColor] colorWithAlphaComponent:0.25] set];
	NSBezierPath *roundRect = [NSBezierPath bezierPath];
	[roundRect appendBezierPathWithRoundedRectangle:highlightRect withRadius:MAX(NSHeight(highlightRect) /16, 2)];
	[roundRect fill];
}

- (void)drawSearchPlaceholderWithFrame:(NSRect)cellFrame inView:(NSView *)controlView {
	NSString *defaultText = NSLocalizedStringWithDefaultValue(@"Type to search", nil, [NSBundle mainBundle], @"Type to search", @"Hint that appears in the first pane of the QS interface when it's empty.");
	NSSize textSize = [defaultText sizeWithAttributes:detailsAttributes];
	NSRect textRect = centerRectInRect(rectFromSize(textSize), cellFrame);
	  BOOL isFirstResponder = [[controlView window] firstResponder] == controlView && ![controlView isKindOfClass:[NSTableView class]];

	  if (isFirstResponder && [controlView isKindOfClass:[QSSearchObjectView class]]) {
		  NSImage *find = [QSResourceManager imageNamed:@"Find"];
		  [find setSize:QSSizeMax];
		  NSRect findImageRect = fitRectInRect(rectFromSize([find size]), cellFrame, 0);

		  if (NSHeight(findImageRect) >= 64) {
			  [find drawInRect:findImageRect fromRect:rectFromSize([find size]) operation:NSCompositingOperationSourceOver fraction:0.25];
          }
		  [defaultText drawInRect:textRect withAttributes:detailsAttributes];
	  }
}
- (id)objectValue {
	return [self representedObject];
}

- (void)setObjectValue:(id)value {
	[self setRepresentedObject:value];
}

- (void)drawInteriorWithFrame:(NSRect)cellFrame inView:(NSView *)controlView {
	QSObject *drawObject = [self representedObject];
    
	if (!stylesLoaded) {
		[self buildStylesForFrame:cellFrame inView:controlView];
	}

    if (!drawObject || [drawObject isKindOfClass:QSNullObject.class]) {
        NSString *query = [controlView isKindOfClass:QSSearchObjectView.class]
            ? [(QSSearchObjectView *)controlView pendingSearchDisplayString] : nil;
        if (query.length) {
            NSRect line = cellFrame;
            line.size.height = MIN(NSHeight(cellFrame), ceil([query sizeWithAttributes:nameAttributes].height));
            [query drawInRect:centerRectInRect(line, cellFrame) withAttributes:nameAttributes];
        } else if (!drawObject) {
            [self drawSearchPlaceholderWithFrame:cellFrame inView:controlView];
        }
        return;
    }

	[self drawIconForObject:drawObject withFrame:cellFrame inView:controlView];
	[self drawTextForObject:drawObject withFrame:cellFrame inView:controlView];
}

- (void)drawIconForObject:(QSObject *)object withFrame:(NSRect)cellFrame inView:(NSView *)controlView {
	NSRect drawingRect = NSIntegralRect(fitRectInRect(NSMakeRect(0, 0, 1, 1), [self imageRectForBounds:cellFrame] , NO) );
	[self drawObjectImage:object inRect:drawingRect cellFrame:cellFrame controlView:controlView flipped:[controlView isFlipped] opacity:1.0];
}

- (void)buildStylesForFrame:(NSRect)cellFrame inView:(NSView *)controlView {
	NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
	[style setLineBreakMode:NSLineBreakByTruncatingMiddle];
	[style setFirstLineHeadIndent:1.0];
	[style setAlignment:[self alignment]];
	
	[style setHeadIndent:1.0];
	if ([NSApplication isYosemite] && ![[NSUserDefaults standardUserDefaults] boolForKey:kQSTextAllowTightening]) {
		[style setTighteningFactorForTruncation:0.0];
	}

	//
	/// NSLog(@"%d %d", [self isHighlighted] , [self state]);

	//  NSView *controlView = [self controlView];
	BOOL useAlternateColor = [controlView isKindOfClass:[NSTableView class]] && [(NSTableView *)controlView isRowSelected:[(NSTableView *)controlView rowAtPoint:cellFrame.origin]];
	NSColor *mainColor = (textColor ? textColor: (useAlternateColor ? [NSColor alternateSelectedControlTextColor] : [NSColor controlTextColor]));
	NSColor *fadedColor = [mainColor colorWithAlphaComponent:0.80];
	
	if(!nameFont)
	{
		[self setNameFont:[NSFont fontWithName:[[self font] fontName] size:MIN([[self font] pointSize], NSHeight(cellFrame) *1.125*2/3)]];
	}
	if(!detailsFont)
	{
		[self setDetailsFont:[NSFont fontWithName:[[self font] fontName] size:[[self font] pointSize] *5/6]];
	}
	
	nameAttributes = [[NSDictionary alloc] initWithObjectsAndKeys:
		nameFont, NSFontAttributeName,
		mainColor, NSForegroundColorAttributeName,
		style, NSParagraphStyleAttributeName,
		nil];

	detailsAttributes = [[NSDictionary alloc] initWithObjectsAndKeys:
		detailsFont, NSFontAttributeName,
		fadedColor, NSForegroundColorAttributeName,
		style, NSParagraphStyleAttributeName,
		nil];
    rankedNameAttributes = [[NSDictionary alloc] initWithObjectsAndKeys:
                         detailsFont, NSFontAttributeName,
                         [fadedColor colorWithAlphaComponent:0.8], NSForegroundColorAttributeName,
                         style, NSParagraphStyleAttributeName,
                         nil];
	stylesLoaded = YES;
}

// method for drawing the text (e.g. object label, name etc.) on the interface
- (void)drawTextForObject:(QSObject *)drawObject withFrame:(NSRect)cellFrame inView:(NSView *)controlView {
    if ([self imagePosition] == NSImageOnly) return;
    NSAttributedString *title = [self attributedTitleForObject:drawObject withFrame:cellFrame inView:controlView];
    NSRect textRect = [self titleRectForBounds:cellFrame];
    NSRect line = textRect;
    line.size.height = MIN(NSHeight(textRect), title.size.height);
    [title drawInRect:centerRectInRect(line, textRect)];
}

- (NSAttributedString *)attributedTitleForObject:(QSObject *)drawObject withFrame:(NSRect)cellFrame inView:(NSView *)controlView {
	NSString *abbreviationString = nil;
	if ([controlView respondsToSelector:@selector(matchedString)]) {
		abbreviationString = [(QSSearchObjectView *)controlView matchedString];
	}
    NSString *pendingQuery = [controlView isKindOfClass:QSSearchObjectView.class]
        ? [(QSSearchObjectView *)controlView pendingSearchDisplayString].lowercaseString : nil;
	
	NSString *nameString = nil;
	NSIndexSet *hitMask = nil;
	
    id ranker = (abbreviationString || pendingQuery.length) ? [drawObject ranker] : nil;
	if (ranker && abbreviationString) {
		nameString = [ranker matchedStringForAbbreviation:abbreviationString hitmask:&hitMask inContext:nil];
	}
	
    NSString *displayName = [drawObject displayName];
    if (!nameString) nameString = displayName;
    if (ranker && pendingQuery.length && ![pendingQuery isEqualToString:abbreviationString]) {
        // Preview matches on the displayed title. Keep the last accepted
        // title and highlights when this edit needs a different result.
        NSIndexSet *pendingHits = nil;
        NSString *pendingTitle = [ranker matchedStringForAbbreviation:pendingQuery hitmask:&pendingHits inContext:nil];
        if (pendingHits.count && [pendingTitle isEqualToString:nameString]) {
            abbreviationString = pendingQuery;
            hitMask = pendingHits;
        }
    }
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	BOOL showRankedStringOnly = nameString == nil
	|| ![defaults boolForKey:kQSTextMatchedAlwaysShowName]
	|| [nameString isEqualToString:displayName];
	if (!nameString) {
		// fall back to the identifier if no reasonable name can be found
		nameString = [drawObject identifier];
	}
	if (!nameString) {
		// Couldn't find anything sensible to use for the name, fallback to avoid a crash
		nameString = @"Unknown";
	}
	BOOL useAlternateColor = [controlView isKindOfClass:[NSTableView class]] && [(NSTableView *)controlView isRowSelected:[(NSTableView *)controlView rowAtPoint:cellFrame.origin]];
	NSColor *mainColor = (textColor?textColor:(useAlternateColor?[NSColor alternateSelectedControlTextColor] :[NSColor controlTextColor]));
	NSColor *fadedColor = [mainColor colorWithAlphaComponent:0.80];
	NSMutableAttributedString *titleString;
	if (self.showsRichText && [drawObject objectForType:NSPasteboardTypeRTF]) {
		NSData *rtfData = [drawObject objectForType:NSPasteboardTypeRTF];
		titleString = [[NSMutableAttributedString alloc] initWithRTF:rtfData documentAttributes:nil];
	} else {
		titleString = [[NSMutableAttributedString alloc] initWithString:nameString];
		[titleString setAttributes:showRankedStringOnly ? nameAttributes : detailsAttributes range:NSMakeRange(0, [titleString length])];
	}
	
	
	if (abbreviationString && ![abbreviationString hasPrefix:@"QSActionMnemonic"]) {
		[titleString addAttribute:NSForegroundColorAttributeName value:showRankedStringOnly ? fadedColor : [fadedColor colorWithAlphaComponent:0.8] range:NSMakeRange(0, [titleString length])];
		
		NSMutableDictionary *attributes = [NSMutableDictionary dictionaryWithObjectsAndKeys:
										   showRankedStringOnly ? mainColor : fadedColor, NSForegroundColorAttributeName,
										   nil];
		if ([defaults boolForKey:kQSTextMatchedUnderline]) {
			[attributes setObject:showRankedStringOnly ? mainColor : fadedColor forKey:NSUnderlineColorAttributeName];
			[attributes setObject:[NSNumber numberWithFloat:2.0] forKey:NSUnderlineStyleAttributeName];
			[attributes setObject:[NSNumber numberWithFloat:1.0] forKey:NSBaselineOffsetAttributeName];
		}
		if ([defaults boolForKey:kQSTextMatchedGlow]) {
			NSShadow *glow = [[NSShadow alloc] init];
			CGFloat divisor = [[defaults objectForKey:kQSTextGlowDivisor] floatValue];
			CGFloat radius = self.nameFont.pointSize/divisor;
			[glow setShadowBlurRadius:radius];
			[glow setShadowColor:fadedColor];
			[attributes setObject:glow forKey:NSShadowAttributeName];
		}
		
        [hitMask enumerateRangesInRange:NSMakeRange(0, titleString.length) options:0 usingBlock:^(NSRange range, BOOL *stop) {
            [titleString addAttributes:attributes range:range];
        }];
	} else {
		[titleString addAttribute:NSBaselineOffsetAttributeName value:[NSNumber numberWithDouble:-1.0] range:NSMakeRange(0, [titleString length])];
	}
	
	// Ranked string and nameString aren't the same. Show 'nameString  ⟷ rankedString' in the UI
	if (!showRankedStringOnly && displayName.length) {
		[titleString addAttribute:NSFontAttributeName value:detailsFont range:NSMakeRange(0,[titleString length])];
		NSMutableAttributedString *attributedNameString = [[NSMutableAttributedString alloc] initWithString:displayName attributes:nameAttributes];
		
		[attributedNameString appendAttributedString:[[NSAttributedString alloc] initWithString:@" ⟷ " attributes:rankedNameAttributes]];
		// the replaceCharacters... method inserts the new string into the receiver at the start of the work (range.location and range.length are 0)
		[titleString replaceCharactersInRange:NSMakeRange(0,0) withAttributedString:attributedNameString];
	}
	
	if (showDetails) {
		NSString *detailsString = [drawObject details];
		if(detailsString && [detailsString length] && ![detailsString isEqualToString:nameString]) {
			
			NSRange returnRange = [detailsString rangeOfString:@"\n"];
			if (returnRange.location != NSNotFound) {
				detailsString = [detailsString substringToIndex:returnRange.location];
			}
			[titleString appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"\n%@",detailsString] attributes:detailsAttributes]];

		}
	}
	
    return titleString;
}

- (void)drawObjectImage:(QSObject *)drawObject inRect:(NSRect)drawingRect cellFrame:(NSRect)cellFrame controlView:(NSView *)controlView flipped:(BOOL)flipped opacity:(CGFloat)opacity {
	[drawObject loadIcon];
	NSImage *icon = [drawObject icon];
	NSImage *cornerBadge = nil;
	// NSLog(@"icon");
	BOOL proxyDraw = [[icon name] isEqualToString:QSDirectObjectIconProxy];
	if (proxyDraw) {
        icon = [QSResourceManager imageNamed:@"defaultAction"];
		if ([controlView isKindOfClass:[QSSearchObjectView class]]) {
			cornerBadge = [[[(QSSearchObjectView *)controlView directSelector] objectValue] icon];
		}
	}
	// NSRect imageRect = rectFromSize([icon size]);


	BOOL handlerDraw = NO;
	if (NSWidth(drawingRect) >64)
		handlerDraw = [drawObject drawIconInRect:(NSRect) drawingRect flipped:flipped];
	if (!handlerDraw) {
		[[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationMedium];
		BOOL faded = ![drawObject iconLoaded];
		drawingRect = fitRectInRect(rectFromSize([icon size]), drawingRect, NO);
		[icon drawInRect:drawingRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:faded?0.5:1.0 respectFlipped:flipped hints:nil];

		if (proxyDraw && NSWidth(drawingRect) >= 32) {
			NSRect badgeRect = NSMakeRect(0, 0, NSWidth(drawingRect) /2, NSHeight(drawingRect)/2);
			NSPoint offset = rectOffset(badgeRect, drawingRect, 2);
			badgeRect = NSOffsetRect(badgeRect, offset.x, offset.y);
			[cornerBadge drawInRect:badgeRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0 respectFlipped:flipped hints:nil];
		}

		if ([drawObject primaryCount] > 1 && MIN(NSWidth(drawingRect), NSHeight(drawingRect) ) >= 64) {
			QSCountBadgeImage *countImage = [QSCountBadgeImage badgeForCount:[drawObject primaryCount]];
			if (countImage) {
				NSRect badgeRect = [self badgeRectForBounds:drawingRect badgeImage:countImage];
				[countImage drawInRect:badgeRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0 respectFlipped:flipped hints:nil];
			}
		}
	}
}

- (NSCellImagePosition)preferredImagePosition {
	return -1;
}

- (NSMenu *)menu {
	if (![[self controlView] isKindOfClass:[QSObjectView class]]) return nil;
	return [self menuForObject:[self representedObject]];
}

- (NSMenu *)menuForObject:(id)object {
  if (!object) return nil;
	NSMenu *menu = [[NSMenu alloc] initWithTitle:@"ContextMenu"];

	NSArray *actions = [QSExec validActionsForDirectObject:object indirectObject:nil];
	NSArray *nameSortedActions = [actions sortedArrayUsingDescriptors:[NSSortDescriptor descriptorArrayWithKey:@"name" ascending:YES selector:@selector(caseInsensitiveCompare:)]];

	NSMenuItem *item;
  NSDictionary *attrs = [NSDictionary dictionaryWithObjectsAndKeys:[NSFont systemFontOfSize:11],NSFontAttributeName,nil];
  
	if ([nameSortedActions count]) {
		NSMenu *actionsMenu = [[NSMenu alloc] initWithTitle:@"Actions"];

		for (QSAction *action in nameSortedActions) {
			if (action) {
				NSArray *componentArray = [[action name] componentsSeparatedByString:@"/"];
        [action loadIcon];
				NSImage *icon = [[action icon] copy];
				[icon setSize:QSSize16];

				id command = [QSCommand commandWithDirectObject:object actionObject:action indirectObject:nil];
				// NSLog(@"%@", command);
				if ([componentArray count] >1) {
					NSMenuItem *groupMenu = [menu itemWithTitle:[componentArray objectAtIndex:0]];
					if (!groupMenu) {
						groupMenu = [[NSMenuItem alloc] initWithTitle:[componentArray objectAtIndex:0] action:nil keyEquivalent:@""];
						[groupMenu setAttributedTitle:[[NSAttributedString alloc] initWithString:[groupMenu title] attributes:attrs]];
						if (icon) [groupMenu setImage:icon];
						[groupMenu setSubmenu:[[NSMenu alloc] initWithTitle:[componentArray objectAtIndex:0]]];
						[actionsMenu addItem:groupMenu];
					}
					item = (NSMenuItem *)[[groupMenu submenu] addItemWithTitle:[componentArray objectAtIndex:1] action:@selector(execute) keyEquivalent:@""];
					[item setAttributedTitle:[[NSAttributedString alloc] initWithString:[item title] attributes:attrs]];
				} else
					item = (NSMenuItem *)[actionsMenu addItemWithTitle:[action name] action:@selector(execute) keyEquivalent:@""];
					[item setAttributedTitle:[[NSAttributedString alloc] initWithString:[item title] attributes:attrs]];
				[item setTarget:command];
				[item setRepresentedObject:command];

				if (icon) [item setImage:icon];

			}
		}
		item = [[NSMenuItem alloc] initWithTitle:@"Actions" action:nil keyEquivalent:@""];
		[item setSubmenu: actionsMenu];
    [item setAttributedTitle:[[NSAttributedString alloc] initWithString:[item title] attributes:attrs]];
		[menu addItem:item];
		[menu addItem:[NSMenuItem separatorItem]];
	}
	item = [[NSMenuItem alloc] initWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@""];
	[item setAttributedTitle:[[NSAttributedString alloc] initWithString:[item title] attributes:attrs]];
	[menu addItem:item];
	if ([[self controlView] respondsToSelector:@selector(delete:)]) {
		item = [[NSMenuItem alloc] initWithTitle:@"Remove" action:@selector(delete:) keyEquivalent:@""];
		[item setTarget:[self controlView]];
		[item setAttributedTitle:[[NSAttributedString alloc] initWithString:[item title] attributes:attrs]];
		[menu addItem:item];
	}
	return menu;
}

- (void)performMenuAction:(NSMenuItem *)item {
#ifdef DEBUG
	if (VERBOSE) NSLog(@"perf");
#endif

	QSCommand* command = [item representedObject];

	[command execute];
	//int argumentCount = [(QSAction *)action argumentCount];

	/*
	 if (argumentCount == 2)
	 [[[NSApp delegate] interfaceController] executePartialCommand:[NSArray arrayWithObjects:[self representedObject] , action, nil]];
	 else
	 [action performOnDirectObject:[self representedObject] indirectObject:nil];
	 */
}


/*
 - (NSString *)abbreviationString { return [[abbreviationString retain] autorelease];  }

 - (void)setAbbreviationString:(NSString *)newAbbreviationString {
	 [abbreviationString release];
	 abbreviationString = [newAbbreviationString retain];
 }
 */

- (BOOL)showDetails { return showDetails;  }
- (void)setShowDetails:(BOOL)flag {
	showDetails = flag;
}

- (NSFont *)nameFont {
    return nameFont;
}

- (void)setNameFont:(NSFont *)newNameFont {
    nameFont = newNameFont;
    [[self controlView] setNeedsDisplay:YES];
}

- (NSFont *)detailsFont {
    return detailsFont;
}

- (void)setDetailsFont:(NSFont *)newDetailsFont {
    detailsFont = newDetailsFont;
    [[self controlView] setNeedsDisplay:YES];
}

- (CGFloat)cellRadiusFactor {
    return cellRadiusFactor;
}

- (void)setCellRadiusFactor:(CGFloat)newRadius {
    if (cellRadiusFactor == newRadius) {
        return;
    }
    cellRadiusFactor = newRadius;
    [[self controlView] setNeedsDisplay:YES];
}

- (NSColor *)textColor { return textColor;  }

- (void)setTextColor:(NSColor *)newTextColor {
    textColor = newTextColor;
    [[self controlView] setNeedsDisplay:YES];
}

- (NSColor *)highlightColor { return highlightColor;  }

- (void)setHighlightColor:(NSColor *)aHighlightColor {
	if (highlightColor != aHighlightColor) {
		highlightColor = aHighlightColor;
		[[self controlView] setNeedsDisplay:YES];
	}
}
//text attachment cell

- (NSRect) cellFrameForTextContainer:(NSTextContainer *)textContainer proposedLineFragment:(NSRect)lineFrag glyphPosition:(NSPoint)position characterIndex:(NSUInteger)charIndex {
	return lineFrag;
}
- (BOOL)wantsToTrackMouse {return NO;} ;
- (BOOL)trackMouse:(NSEvent *)theEvent inRect:(NSRect)cellFrame ofView:(NSView *)aTextView atCharacterIndex:(NSUInteger)charIndex untilMouseUp:(BOOL)flag {return NO;} ;
- (NSPoint) cellBaselineOffset {return NSZeroPoint;}
- (NSTextAttachment *)attachment { return attachment;  }
- (void)setAttachment:(NSTextAttachment *)newAttachment {attachment = newAttachment;}
- (void)highlight:(BOOL)flag withFrame:(NSRect)cellFrame inView:(NSView *)aView {return;}
- (BOOL)wantsToTrackMouseForEvent:(NSEvent *)theEvent inRect:(NSRect)cellFrame ofView:(NSView *)controlView atCharacterIndex:(NSUInteger)charIndex {return NO;}
- (void)drawWithFrame:(NSRect)cellFrame inView:(NSView *)aView characterIndex:(NSUInteger)charIndex {return;}
- (void)drawWithFrame:(NSRect)cellFrame inView:(NSView *)controlView characterIndex:(NSUInteger)charIndex layoutManager:(NSLayoutManager *)layoutManager {return;}
- (BOOL)trackMouse:(NSEvent *)theEvent inRect:(NSRect)cellFrame ofView:(NSView *)aTextView untilMouseUp:(BOOL)flag {return NO;}
@end
