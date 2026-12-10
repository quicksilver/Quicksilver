//
// QSense.m
// QSqSense
//
// Created by Alcor on 11/22/04.
// Copyright 2004 Blacktree. All rights reserved.
//

#import "QSSense.h"

#define MIN_ABBR_OPTIMIZE 0
#define IGNORED_SCORE 0.9
#define SKIPPED_SCORE 0.2

enum { QSASCIIQueryCapacity = 256, QSASCIIStringCapacity = 1024 };

@interface QSPreparedAbbreviation : NSObject {
@public
    CFStringRef _abbreviation;
    CFLocaleRef _locale;
    CFIndex _length;
    BOOL _englishASCII;
    unsigned char _foldedASCII[QSASCIIQueryCapacity];
}
@end

@implementation QSPreparedAbbreviation
- (void)dealloc {
    if (_abbreviation) CFRelease(_abbreviation);
    if (_locale) CFRelease(_locale);
}
@end

static inline unsigned char QSASCIIFold(unsigned char character) {
    return character >= 'A' && character <= 'Z' ? character + ('a' - 'A') : character;
}

static BOOL QSPrintableASCII(CFStringRef string, CFIndex length, char *buffer, CFIndex capacity, const unsigned char **characters) {
    const char *bytes = CFStringGetCStringPtr(string, kCFStringEncodingASCII);
    if (!bytes) {
        if (length >= capacity || !CFStringGetCString(string, buffer, capacity, kCFStringEncodingASCII)) return NO;
        bytes = buffer;
    }
    for (CFIndex index = 0; index < length; index++) {
        if ((unsigned char)bytes[index] < 0x20 || (unsigned char)bytes[index] > 0x7e) return NO;
    }
    *characters = (const unsigned char *)bytes;
    return YES;
}

QSPreparedAbbreviation *QSPrepareAbbreviation(CFStringRef abbreviation) {
    QSPreparedAbbreviation *prepared = [[QSPreparedAbbreviation alloc] init];
    prepared->_abbreviation = CFStringCreateCopy(kCFAllocatorDefault, abbreviation);
    prepared->_locale = CFLocaleCopyCurrent();
    prepared->_length = CFStringGetLength(abbreviation);
    CFStringRef language = CFLocaleGetValue(prepared->_locale, kCFLocaleLanguageCode);
    if (language && CFEqual(language, CFSTR("en")) && prepared->_length < QSASCIIQueryCapacity) {
        char buffer[QSASCIIQueryCapacity];
        const unsigned char *characters;
        if (QSPrintableASCII(abbreviation, prepared->_length, buffer, sizeof(buffer), &characters)) {
            prepared->_englishASCII = YES;
            for (CFIndex index = 0; index < prepared->_length; index++) prepared->_foldedASCII[index] = QSASCIIFold(characters[index]);
        }
    }
    return prepared;
}

// This is the same longest-prefix-first search, first-occurrence choice and
// arithmetic as the CF scorer below. Printable ASCII in an English locale has
// one-code-unit, case-folded matches, so the CF substring/locale allocations are
// unnecessary. All other input continues through the original CF operations.
static CGFloat QSScoreASCII(const unsigned char *string, const unsigned char *abbreviation, id mask,
                            CFIndex stringStart, CFIndex stringLength, CFIndex abbreviationStart, CFIndex abbreviationLength) {
    if (!abbreviationLength) return IGNORED_SCORE;
    if (abbreviationLength > stringLength) return 0.0;
    CFIndex lastStart = stringStart + stringLength - abbreviationLength;
    for (CFIndex length = abbreviationLength; length > 0; length--) {
        CFIndex found = -1;
        for (CFIndex start = stringStart; start <= lastStart; start++) {
            CFIndex index = 0;
            while (index < length && QSASCIIFold(string[start + index]) == abbreviation[abbreviationStart + index]) index++;
            if (index == length) { found = start; break; }
        }
        if (found < 0) continue;
        CFIndex remainingStart = found + length;
        CFIndex remainingLength = stringStart + stringLength - remainingStart;
        CGFloat remainingScore = QSScoreASCII(string, abbreviation, mask, remainingStart, remainingLength,
                                             abbreviationStart + length, abbreviationLength - length);
        if (!remainingScore) continue;
        CGFloat score = remainingStart - stringStart;
        if (found > stringStart) {
            unsigned char previous = string[found - 1], character = string[found];
            if (previous == ' ' || previous == '.') {
                for (CFIndex index = found - 2; index >= stringStart; index--) {
                    if (string[index] == ' ' || string[index] == '.') score--;
                    else score -= SKIPPED_SCORE;
                }
            } else if (character >= 'A' && character <= 'Z') {
                for (CFIndex index = found - 1; index >= stringStart; index--) {
                    if (string[index] >= 'A' && string[index] <= 'Z') score--;
                    else score -= SKIPPED_SCORE;
                }
            } else score -= (found - stringStart) / 1.4;
        }
        score += remainingScore * remainingLength;
        score /= stringLength;
        if (mask) [mask addIndexesInRange:NSMakeRange(found, length)];
        return score;
    }
    return 0;
}

static CGFloat QSScoreWithRangesAndLocale(CFStringRef str, CFStringRef abbr, id mask, CFRange strRange, CFRange abbrRange, CFLocaleRef locale);
CGFloat QSScoreForAbbreviationWithRanges(CFStringRef str, CFStringRef abbr, id mask, CFRange strRange, CFRange abbrRange);

CGFloat QSScoreForAbbreviation(CFStringRef str, CFStringRef abbr, id mask) {
	return QSScoreForAbbreviationOrTransliteration(str, abbr, mask);
}

CGFloat QSScoreForAbbreviationOrTransliteration(CFStringRef str, CFStringRef abbr, id mask) {
    return QSScoreForPreparedAbbreviation(str, QSPrepareAbbreviation(abbr), mask);
}

const unsigned char *QSPreparedASCIIBytes(QSPreparedAbbreviation *query, NSUInteger *length) {
    *length = query->_length;
    return query->_englishASCII ? query->_foldedASCII : NULL;
}

CGFloat QSScorePrintableASCII(const unsigned char *string, NSUInteger length,
                              const unsigned char *foldedQuery, NSUInteger queryLength) {
    if (queryLength > length) return 0;
    if (queryLength > 1) {
        NSUInteger matched = 0;
        for (NSUInteger i = 0; i < length && matched < queryLength; i++) {
            if (QSASCIIFold(string[i]) == foldedQuery[matched]) matched++;
        }
        if (matched != queryLength) return 0;
    }
    return QSScoreASCII(string, foldedQuery, nil, 0, length, 0, queryLength);
}

CGFloat QSScoreForPreparedAbbreviation(CFStringRef str, QSPreparedAbbreviation * __unsafe_unretained prepared, id mask) {
    CFIndex length = CFStringGetLength(str);
    char buffer[QSASCIIStringCapacity];
    const unsigned char *characters;
    BOOL printableASCII = QSPrintableASCII(str, length, buffer, sizeof(buffer), &characters);
    if (prepared->_englishASCII && printableASCII) {
        if (!mask) return QSScorePrintableASCII(characters, length, prepared->_foldedASCII, prepared->_length);
        return QSScoreASCII(characters, prepared->_foldedASCII, mask, 0, length, 0, prepared->_length);
    }
    CFStringRef abbr = prepared->_abbreviation;
	CGFloat score = QSScoreWithRangesAndLocale(str, abbr, mask, CFRangeMake(0, length), CFRangeMake(0, prepared->_length), prepared->_locale);
	if (score == 0) {
        // ToLatin leaves printable ASCII unchanged, in every locale.
        if (printableASCII) return score;
		CFMutableStringRef mutableString = CFStringCreateMutableCopy(kCFAllocatorDefault, 0, str);
		CFStringTransform(mutableString, nil, kCFStringTransformToLatin, false);
		
		if (CFStringCompare(str, mutableString, 0) != kCFCompareEqualTo) {
			// only do this if the two strings are not equal (otherwise it's a wasted compute)
			score = QSScoreWithRangesAndLocale(mutableString, abbr, nil, CFRangeMake(0, CFStringGetLength(mutableString)), CFRangeMake(0, prepared->_length), prepared->_locale);
		}
		if (mutableString) {
			CFRelease(mutableString);
		}
		return score;
	}

	return score;
}

CGFloat QSScoreForAbbreviationWithRanges(CFStringRef str, CFStringRef abbr, id mask, CFRange strRange, CFRange abbrRange) {
    CFLocaleRef locale = CFLocaleCopyCurrent();
    CGFloat score = QSScoreWithRangesAndLocale(str, abbr, mask, strRange, abbrRange, locale);
    CFRelease(locale);
    return score;
}

static CGFloat QSScoreWithRangesAndLocale(CFStringRef str, CFStringRef abbr, id mask, CFRange strRange, CFRange abbrRange, CFLocaleRef userLoc) {
	if (!abbrRange.length)
		return IGNORED_SCORE; //deduct some points for all remaining letters

	if (abbrRange.length > strRange.length)
		return 0.0;

	static CFCharacterSetRef wordSeparator = NULL;
	static CFCharacterSetRef uppercase = NULL;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		wordSeparator = CFCharacterSetCreateMutableCopy(NULL, CFCharacterSetGetPredefined(kCFCharacterSetWhitespace));
		CFCharacterSetAddCharactersInString((CFMutableCharacterSetRef)wordSeparator, (CFStringRef)@".");

		uppercase = CFCharacterSetGetPredefined(kCFCharacterSetUppercaseLetter);
	});

	// Create an inline buffer version of str.  Will be used in loop below
	// for faster lookups.
	CFStringInlineBuffer inlineBuffer;
	CFStringInitInlineBuffer(str, &inlineBuffer, CFRangeMake(0, CFStringGetLength(str)));

	CGFloat score = 0.0, remainingScore = 0.0;
	CFIndex i, j;
	CFRange matchedRange, remainingStrRange, adjustedStrRange = strRange;

	// Search for steadily smaller portions of the abbreviation
	for (i = abbrRange.length; i > 0; i--) {
		CFStringRef curAbbr = CFStringCreateWithSubstring (NULL, abbr, CFRangeMake(abbrRange.location, i) );
		// terminality
		// axeen

		BOOL found = CFStringFindWithOptionsAndLocale(str, curAbbr,
													  CFRangeMake(adjustedStrRange.location, adjustedStrRange.length - abbrRange.length + i),
													  kCFCompareCaseInsensitive | kCFCompareDiacriticInsensitive | kCFCompareLocalized,
													  userLoc, &matchedRange);
		CFRelease(curAbbr);

		if (!found) {
			continue;
		}

		remainingStrRange.location = matchedRange.location + matchedRange.length;
		remainingStrRange.length = strRange.location + strRange.length - remainingStrRange.location;

		// Search what is left of the string with the rest of the abbreviation
		remainingScore = QSScoreWithRangesAndLocale(str, abbr, mask, remainingStrRange, CFRangeMake(abbrRange.location + i, abbrRange.length - i), userLoc);

		if (remainingScore) {
			score = (remainingStrRange.location - strRange.location);
			// ignore skipped characters if is first letter of a word
			if (matchedRange.location > strRange.location) {
				// if some letters were skipped
				UniChar previousChar = CFStringGetCharacterFromInlineBuffer(&inlineBuffer, matchedRange.location - 1);
				UniChar character = CFStringGetCharacterFromInlineBuffer(&inlineBuffer, matchedRange.location);

				if (CFCharacterSetIsCharacterMember(wordSeparator, previousChar)) {
					// We're on the first letter of a word
					for (j = matchedRange.location - 2; j >= strRange.location; j--) {
						if (CFCharacterSetIsCharacterMember(wordSeparator, CFStringGetCharacterFromInlineBuffer(&inlineBuffer, j)))
							score--;
						else
							score -= SKIPPED_SCORE;
					}
				} else if (CFCharacterSetIsCharacterMember(uppercase, character)) {
					for (j = matchedRange.location - 1; j >= strRange.location; j--) {
						if (CFCharacterSetIsCharacterMember(uppercase, CFStringGetCharacterFromInlineBuffer(&inlineBuffer, j)))
							score--;
						else
							score -= SKIPPED_SCORE;
					}
				} else {
					// reduce the score by the distance / 1.5: a larger penalty for skipping characters in the middle of a word
					score -= (matchedRange.location-strRange.location)/1.4;
				}
			}
			score += remainingScore * remainingStrRange.length;
			score /= strRange.length;
			if (mask) {
				[mask addIndexesInRange:NSMakeRange(matchedRange.location, matchedRange.length)];
			}
			return score;
		}
	}
	return 0;
}
