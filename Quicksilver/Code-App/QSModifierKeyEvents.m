//
//  QSModifierKeyEvents.m
//  Quicksilver
//
//  Created by Alcor on 8/16/04.
//  Copyright 2004 Blacktree. All rights reserved.
//

#import "QSModifierKeyEvents.h"
#import "QSController.h"
#import "QSHotKeyEvent.h"
#import <unistd.h>


#define NSNumlockKeyCode 10
#define NSCommandKeyCode 55
#define NSShiftKeyCode 56
#define NSAlphaShiftCode 57
#define NSAlternateKeyCode 58
#define NSControlKeyCode 59
#define NSFunctionKeyCode 63

NSInteger NSAllModifierKeysMask = NSEventModifierFlagShift | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand | NSEventModifierFlagFunction;


NSMutableDictionary *modifierKeyEvents = nil;
NSUInteger lastModifiers;
BOOL modifierEventsEnabled = YES;
BOOL capsLockIsOn = NO;

// How often to look for another key while a modifier is held (see -startKeyPolling)
static const NSTimeInterval QSModifierKeyPollInterval = 0.005;

// YES if any non-modifier key is physically down right now.
// Unlike the key-down event counter, the HID key state is always current. macOS only reports it to
// apps with Input Monitoring access; without that this always returns NO and nothing changes.
static BOOL QSAnyNonModifierKeyIsDown(void) {
    for (CGKeyCode keyCode = 0; keyCode < 128; keyCode++) {
        // 54-63 are the modifier keys themselves (Command, Shift, Caps Lock, Option, Control, Fn)
        if (keyCode >= 54 && keyCode <= 63) continue;
        if (CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, keyCode)) return YES;
    }
    return NO;
}

@implementation QSModifierKeyEvent

@synthesize timesKeysPressed, target, action, identifier, modifierActivationCount;

+ (void)enableModifierEvents {
    modifierEventsEnabled = YES;
	capsLockIsOn = ([NSEvent modifierFlags] & NSEventModifierFlagCapsLock) == NSEventModifierFlagCapsLock;
}

+ (void)disableModifierEvents {modifierEventsEnabled = NO;}


+ (void)checkForModifierEvent:(NSEvent *)theEvent {
	if (!modifierEventsEnabled) return;
	if (!modifierKeyEvents) return;

	NSUInteger mods = [theEvent modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;

	BOOL capsLockIsNowOn = (mods & NSEventModifierFlagCapsLock) == NSEventModifierFlagCapsLock;
	if (capsLockIsNowOn != capsLockIsOn) {
		mods |= NSEventModifierFlagCapsLock;
	} else {
		mods &= ~NSEventModifierFlagCapsLock;
	}
	capsLockIsOn = capsLockIsNowOn;

	QSModifierKeyEvent *match = [modifierKeyEvents objectForKey:(mods ? @(mods) : @(lastModifiers))];

	[modifierKeyEvents enumerateKeysAndObjectsUsingBlock:^(id key, QSModifierKeyEvent *ev, BOOL *stop) {
		if (match != ev) {
			// reset the modifier state for any non-matching modifier key events (Issue #1950)
			[ev resetTimesKeysPressed:self];
		}
	}];

	BOOL modsAdded = mods > lastModifiers;

	lastModifiers = mods & ~NSEventModifierFlagCapsLock;
	[match checkForModifierTap:modsAdded];
}

+ (void)regisiterForGlobalModifiers {
    // global monitor for when QS isn't active
	[NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged handler:^(NSEvent *theEvent) {
        [self checkForModifierEvent:theEvent];
    }];
    // local monitor for flags changed events when QS is active
	[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged handler:^NSEvent *(NSEvent *theEvent) {
        [self checkForModifierEvent:theEvent];
        // return the event as is, incase anywhere else wants to use it (e.g. QSSearchObjectView.m:flagsChanged - to show alternate actions)
        return theEvent;
    }];
}

+ (void)initialize {
	capsLockIsOn = ([NSEvent modifierFlags] & NSEventModifierFlagCapsLock) == NSEventModifierFlagCapsLock;

	[self regisiterForGlobalModifiers];
}

+ (NSMutableDictionary *)modifierKeyEvents {
	if (!modifierKeyEvents) modifierKeyEvents = [[NSMutableDictionary alloc] init];
	return modifierKeyEvents;
}

+ (QSModifierKeyEvent *)eventWithIdentifier:(NSString *)identifier {
	for(QSModifierKeyEvent * event in [modifierKeyEvents allValues]) {
		if ([[event identifier] isEqualToString:identifier]) return event;
	}
	return nil;
}

- (void)enable {
	[[QSModifierKeyEvent modifierKeyEvents] setObject:self forKey:@(self.modifierActivationMask)];
}

- (void)disable {
	[[QSModifierKeyEvent modifierKeyEvents] objectForKey:@(self.modifierActivationMask)];
	[[QSModifierKeyEvent modifierKeyEvents] removeObjectForKey:@(self.modifierActivationMask)];
}

- (NSUInteger)modifierActivationMask {
    return _modifierActivationMask;
}

- (void)setModifierActivationMask:(NSUInteger)value {
	_modifierActivationMask = 1 << value;

    self.timesKeysPressed = 0;
}


- (void)sendAction {
    SuppressPerformSelectorLeakWarning(
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(resetTimesKeysPressed:) object:nil];
        [self resetTimesKeysPressed:nil];
        [self.target performSelector:self.action withObject:nil];
    );
}

- (void)checkForModifierTap:(BOOL)modsAdded {
    if (modsAdded) {
        pressedKeyDownCount = CGEventSourceCounterForEventType(
                                                               kCGEventSourceStateHIDSystemState,
                                                               kCGEventKeyDown
                                                               );

        self.timesKeysPressed += 1;

        // Time window within which all taps (and the final release) must occur. Overridable with
        // `defaults write com.blacktree.Quicksilver QSModifierActivationWindow -float <seconds>`
        double window = [[NSUserDefaults standardUserDefaults] doubleForKey:@"QSModifierActivationWindow"];
        if (window <= 0) window = 0.3;
        [self performSelector:@selector(resetTimesKeysPressed:) withObject:nil afterDelay:window extend:YES];

        // The key-down counter above is only updated every 500 ms on macOS 27, so on its own it
        // lets a quick Cmd+C through as a tap. Watch the live key state for as long as the tap is
        // still possible.
        [self startKeyPolling];

        // Workaround: CapsLock does not generate keyUp events -> simulate keyUp right after keyDown.
		if (self.modifierActivationMask & NSEventModifierFlagCapsLock) {
        	modsAdded = NO;
        }
    }

    if (!modsAdded) {
        // a key that is still held when the modifier is released means this was a key combination, not a tap
        [self cancelTapIfKeyIsDown];
        [self stopKeyPolling];

        uint32_t newPressedKeyDownCount = CGEventSourceCounterForEventType (
                                                                            kCGEventSourceStateHIDSystemState,
                                                                            kCGEventKeyDown
                                                                            );

        if (newPressedKeyDownCount == pressedKeyDownCount && self.timesKeysPressed == self.modifierActivationCount) {
            [self sendAction];
        }
    }
}

-(void)resetTimesKeysPressed:(id)sender {
    self.timesKeysPressed = 0;
    [self stopKeyPolling];
}

- (void)startKeyPolling {
    [self stopKeyPolling];
    [self cancelTapIfKeyIsDown];
    if (self.timesKeysPressed == 0) return;

    __weak QSModifierKeyEvent *weakSelf = self;
    keyPollTimer = [NSTimer timerWithTimeInterval:QSModifierKeyPollInterval repeats:YES block:^(NSTimer *timer) {
        [weakSelf cancelTapIfKeyIsDown];
    }];
    // common modes, so the check keeps running while a menu or a drag is tracking
    [[NSRunLoop mainRunLoop] addTimer:keyPollTimer forMode:NSRunLoopCommonModes];
}

- (void)stopKeyPolling {
    [keyPollTimer invalidate];
    keyPollTimer = nil;
}

// Resetting the tap count is what stops the pending tap from activating (and stops the polling)
- (void)cancelTapIfKeyIsDown {
    if (QSAnyNonModifierKeyIsDown()) {
        [self resetTimesKeysPressed:nil];
    }
}

+ (void)resetModifierState
{
    lastModifiers = 0;
}
@end
