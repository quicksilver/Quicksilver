//
//  QSense.h
//  QSqSense
//
//  Created by Alcor on 11/22/04.
//  Copyright 2004 Blacktree. All rights reserved.
//

#import <Cocoa/Cocoa.h>


CGFloat QSScoreForAbbreviation(CFStringRef string, CFStringRef abbr, id hitMask);
CGFloat QSScoreForAbbreviationOrTransliteration(CFStringRef str, CFStringRef abbr, id mask);
CGFloat QSScoreForAbbreviationWithRanges(CFStringRef str, CFStringRef abbr, id mask, CFRange strRange, CFRange abbrRange);

// Immutable, thread-safe query preparation. Retain one instance for the whole
// candidate set; unsupported strings/locales keep the Core Foundation scorer.
@class QSPreparedAbbreviation;
QSPreparedAbbreviation *QSPrepareAbbreviation(CFStringRef abbreviation);
CGFloat QSScoreForPreparedAbbreviation(CFStringRef string, QSPreparedAbbreviation *abbreviation, id hitMask);

// The prepared query owns these folded bytes. NULL selects the locale-aware path.
const unsigned char *QSPreparedASCIIBytes(QSPreparedAbbreviation *query, NSUInteger *length);
CGFloat QSScorePrintableASCII(const unsigned char *string, NSUInteger length,
                              const unsigned char *foldedQuery, NSUInteger queryLength);
