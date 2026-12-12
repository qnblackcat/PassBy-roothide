#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import <dlfcn.h>
#import <notify.h>
#import <objc/runtime.h>
#include "crypto.h"
#include <roothide.h>


static BOOL isTweakEnabled;
static BOOL savePasscode;
static BOOL use24hFormat;
static BOOL showLastUnlock;
static BOOL showUnlockToast;

static BOOL useGracePeriod;
static BOOL useGracePeriodOnWiFi;
static BOOL useGracePeriodOnBT;
static BOOL allowBTGPWhileLocked;
static BOOL allowWiFiGPWhileLocked;
static BOOL headphonesAutoUnlock;
static BOOL watchAutoUnlock;

static BOOL useMagicPasscode;

static BOOL useGuestPasscode;
static int  guestTimeout;


static BOOL disableInSOSMode;
static BOOL disableDuringTime;
static BOOL disableBioDuringTime;
static BOOL keepDisabledAfterTime;
static BOOL disableAlert;

static BOOL unlockedWithTimeout;
static BOOL wasUsingHeadphones;
static BOOL isInSOSMode;
static BOOL isKeptDisabled;
static BOOL isManuallyDisabled;
static BOOL isDisabledUntilNext;
static BOOL lastLockedState;
static BOOL guestLockout;
static CFAbsoluteTime guestUnlockTime;

static int  gracePeriod;
static int  gracePeriodOnWiFi;
static int  gracePeriodOnBT;
static int  passcodeLength;
static int  digitsGracePeriod;
static int  timeShift;

#include "PassByDigitsHelper.h"
static struct Digits first, second, last;
static struct Time disableFromTime, disableToTime;

static NSDate   *   disableFromDate     = nil;
static NSDate   *   disableToDate       = nil;

static NSDate   *   gracePeriodEnds     = nil;
static NSDate   *   gracePeriodWiFiEnds = nil;
static NSDate   *   gracePeriodBTEnds   = nil;
static NSTimer  *   graceTimeoutTimer   = nil;

static NSArray  *   allowedSSIDs        = nil;
static NSArray  *   allowedBTs          = nil;


static NSString *   truePasscode        = nil;
static NSString *   guestPasscodeHash   = nil;
static NSData   *   UUID                = nil;

static NSDate   *   currentDay          = nil;
static NSDate   *   lastUnlock          = nil;

static NSObject *   WiFiGracePeriodSyncObj;
static NSObject *   BTGracePeriodSyncObj;
static NSObject *   ManuallyDisabledSyncObj;
static NSObject *   DisabledTimeSyncObj;
static NSObject *   PasscodeSyncObj;

#define PLIST_PATH      jbroot("/var/mobile/Library/Preferences/com.giorgioiavicoli.passby.plist")
#define WIFI_PLIST_PATH jbroot("/var/mobile/Library/Preferences/com.giorgioiavicoli.passbynets.plist")
#define BT_PLIST_PATH   jbroot("/var/mobile/Library/Preferences/com.giorgioiavicoli.passbybt.plist")
#define GP_PLIST_PATH   jbroot("/var/mobile/Library/Preferences/com.giorgioiavicoli.passbygp.plist")

#if DEBUG
#   define PBLog(...) NSLog(@"*g* %s:%d: %@", __FILE__, __LINE__, [NSString stringWithFormat:__VA_ARGS__])
#else
#   define PBLog(...)
#endif

#define LOCKSTATE_NEEDSAUTH_MASK    0x02

static const unsigned long PASSBY_AUTOUNLOCK_DELAY_MILLISECONDS = 10;

static BOOL isUsingWiFi();
static BOOL isUsingBT();
static BOOL isUsingHeadphones();
static BOOL isUsingWatch();

#include "PassByGracePeriodHelper.h"
#include "PassByToastHelper.h"

// Last WiFi/BT reason a toast was shown for; cleared once that condition no longer holds
static PBUnlockReason lastToastReason = PBUnlockReasonNone;

static void resetToastReasonIfLeft()
{
    if ((lastToastReason == PBUnlockReasonWiFi && !isUsingWiFi())
    ||  (lastToastReason == PBUnlockReasonBT   && !isUsingBT())
    ) {
        lastToastReason = PBUnlockReasonNone;
    }
}

static BOOL isDeviceLocked();
static void startRelockTimer(NSTimeInterval seconds);

static void unlockedWithGuest()
{
    // The unlock may complete asynchronously; confirm with the real lock state
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
        dispatch_get_main_queue(),
        ^{
            if (isDeviceLocked())
                return;

            unlockedWithTimeout = YES;
            if (guestTimeout > 0)
                startRelockTimer(guestTimeout * 60);
            if (showUnlockToast)
                showToast(@"person.fill", @"PassBy: Guest");
        }
    );
}

static void showUnlockToastIfNeeded(PBUnlockReason reason)
{
    if (!showUnlockToast || reason == lastToastReason)
        return;

    if (reason == PBUnlockReasonWiFi) {
        showToast(@"wifi", @"PassBy: Trusted WiFi");
    } else if (reason == PBUnlockReasonBT) {
        showToast(@"antenna.radiowaves.left.and.right", @"PassBy: Trusted Bluetooth");
    } else {
        return;
    }
    lastToastReason = reason;
}

static BOOL ensureUUID();

// truePasscode is read and written from several threads: never touch the
// ivar directly. The getter returns a retained+autoreleased snapshot, so
// callers keep a valid string even if it is replaced meanwhile.
static NSString * getTruePasscode()
{
    @synchronized(PasscodeSyncObj) {
        return [[truePasscode retain] autorelease];
    }
}

static void setTruePasscode(NSString * passcode)
{
    @synchronized(PasscodeSyncObj) {
        if (passcode == truePasscode)
            return;
        [truePasscode release];
        truePasscode = [passcode copy];
    }
}

static void savePasscodeToFile()
{
    NSString * passcode = getTruePasscode();
    if (!passcode || !ensureUUID())
        return;

    NSMutableDictionary * passByDict =
        [   [NSMutableDictionary alloc]
            initWithContentsOfFile:@(PLIST_PATH)
        ]?: [NSMutableDictionary new];

    NSData * passcodeData =
        AES128Encrypt(
            [passcode
                dataUsingEncoding:NSUTF8StringEncoding
            ], UUID
        );

    if (passcodeData) {
        [passByDict
            setObject:passcodeData
            forKey:@"passcode"
        ];
        [passByDict writeToFile:@(PLIST_PATH) atomically:YES];
    }
    [passByDict release];
}


@interface SpringBoard : UIApplication
+ (id)  sharedApplication;
- (void)_simulateLockButtonPress;
@end

static void unlockedWithPrimary(NSString * passcode)
{
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
        ^{
            isInSOSMode = NO;
            NSString * current = getTruePasscode();
            if (!current || ![current isEqualToString:passcode]) {
                setTruePasscode(passcode);
                if (savePasscode) {
                    savePasscodeToFile();
                }
                if (!disableAlert) {
                    dispatch_async(dispatch_get_main_queue(),
                        ^{
                            UIAlertController* alert = [UIAlertController
                                alertControllerWithTitle:@"PassBy Enabled"
                                message:@"PassBy is now enabled"
                                preferredStyle:UIAlertControllerStyleAlert];
                            
                            UIAlertAction* defaultAction = [UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault
                            handler:^(UIAlertAction * action) {}];
                            
                            [alert addAction:defaultAction];
                            [[[SpringBoard sharedApplication] keyWindow].rootViewController
                                presentViewController:alert animated:YES completion:nil];
                        }
                    );
                }
            }
        }
    );
}


static void startRelockTimer(NSTimeInterval seconds)
{
    dispatch_async(dispatch_get_main_queue(),
        ^{
            if (graceTimeoutTimer) {
                [graceTimeoutTimer invalidate];
                [graceTimeoutTimer release];
            }
            graceTimeoutTimer = [
                [NSTimer
                    scheduledTimerWithTimeInterval:seconds
                    repeats:NO
                    block:^(NSTimer * timer)
                    {
                        // Main queue only; ignore a timer that was already replaced
                        if (timer == graceTimeoutTimer) {
                            [graceTimeoutTimer release];
                            graceTimeoutTimer = nil;
                        }
                        [[SpringBoard sharedApplication] _simulateLockButtonPress];
                    }
                ] retain
            ];
        }
    );
}

// Main queue only (shares unlockedWithTimeout with lockstateChanged)
static void unlockedWithSecondary()
{
    if (first.isGracePeriod
    || second.isGracePeriod
    || (passcodeLength == 6 && last.isGracePeriod)
    ) {
        unlockedWithTimeout = YES;
        if (digitsGracePeriod)
            startRelockTimer(digitsGracePeriod);
    }
}

static void unlockedWithMagic()
{
    // The unlock may complete asynchronously; confirm with the real lock state
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
        dispatch_get_main_queue(),
        ^{
            if (isDeviceLocked())
                return;

            unlockedWithSecondary();
            if (showUnlockToast)
                showToast(@"wand.and.stars", @"PassBy: Magic passcode");
        }
    );
}

@interface SBLockStateAggregator : NSObject
+ (id)sharedInstance;
- (unsigned long long)lockState;
@end

static BOOL isDeviceLocked()
{
    return
        [   [SBLockStateAggregator
                sharedInstance
            ] lockState
        ] & LOCKSTATE_NEEDSAUTH_MASK;
}


static BOOL passcodeChecksOut(NSString * passcode)
{
    return first.eval(&first, [passcode characterAtIndex:0], [passcode characterAtIndex:1])
        && second.eval(&second, [passcode characterAtIndex:2], [passcode characterAtIndex:3])
        &&  (passcodeLength == 4
            || last.eval(&last, [passcode characterAtIndex:4], [passcode characterAtIndex:5])
            );
}

static BOOL checkAttemptedUnlock(NSString * passcode)
{
    NSString * current = getTruePasscode();
    @synchronized(ManuallyDisabledSyncObj) {
        return useMagicPasscode
        && current
        && [current length]
        && [passcode length] == passcodeLength
        && ![passcode isEqualToString:current]
        && !isInSOSMode
        && !isManuallyDisabled
        && !isDisabledUntilNext
        && !isTemporaryDisabled()
        && passcodeChecksOut(passcode);
    }
}

static BOOL checkGuestUnlock(NSString * passcode)
{
    NSString * current = getTruePasscode();
    @synchronized(ManuallyDisabledSyncObj) {
        return useGuestPasscode
        && guestPasscodeHash
        && current
        && [current length]
        && ![passcode isEqualToString:current]
        && !isInSOSMode
        && !isManuallyDisabled
        && !isTemporaryDisabled()
        && [hashGuestPasscode(passcode) isEqualToString:guestPasscodeHash];
    }
}

@interface SBLockScreenManager : NSObject
@property(readonly) BOOL isUILocked;
+ (id)  sharedInstance;

- (BOOL)_attemptUnlockWithPasscode:(NSString *)passcode finishUIUnlock:(BOOL)arg2;
- (BOOL)_attemptUnlockWithPasscode:(NSString *)passcode mesa:(BOOL)arg2 finishUIUnlock:(BOOL)arg3 completion:(/*^block*/id)arg4 ;
@end

static BOOL unlockDevice()
{
    return
    [   [SBLockScreenManager sharedInstance]
        _attemptUnlockWithPasscode:getTruePasscode()
        finishUIUnlock: NO
    ];
}

%hook SBLockScreenManager
- (BOOL)_attemptUnlockWithPasscode  :(NSString *)passcode
                            mesa    :(BOOL)arg2
                    finishUIUnlock  :(BOOL)arg3
                        completion  :(/*^block*/id)arg4
{
    if (!isTweakEnabled || !passcode) {
        return %orig;
    }

    SBLockScreenManager * SBLSManager = [SBLockScreenManager sharedInstance];

    if (checkGuestUnlock(passcode)) {
        // Lock out auto-unlock before the device actually unlocks, so the
        // lockstate handler can tell this unlock apart from a real one
        guestLockout    = YES;
        guestUnlockTime = CFAbsoluteTimeGetCurrent();

        // Never forward the guest code itself: it would count as a failed attempt
        BOOL result = %orig(getTruePasscode(), arg2, arg3, arg4);
        unlockedWithGuest();
        return result;
    }

    if (checkAttemptedUnlock(passcode)) {
        // Never forward the magic code itself: it would count as a failed attempt
        BOOL result = %orig(getTruePasscode(), arg2, arg3, arg4);
        unlockedWithMagic();
        return result;
    }

    if (%orig && ![SBLSManager isUILocked]) {
        unlockedWithPrimary(passcode);
        return YES;
    }

    return NO;
}
%end



@interface SBUIPasscodeLockViewWithKeypad
- (UILabel *)statusTitleView;
@end

%hook SBUIPasscodeLockViewWithKeypad
- (UILabel *)statusTitleView
{
    if (isTweakEnabled) {
        UILabel * label = MSHookIvar<UILabel *>(self, "_statusTitleView");

        NSString * current = getTruePasscode();
        if (!current || ![current length]) {
            label.text = @"PassBy requires passcode";
        } else if (showLastUnlock && lastUnlock) {
            NSMutableString * str = [NSMutableString stringWithString:@"Last unlock was at "];
            [str appendString:stringFromDateAndFormat(lastUnlock, use24hFormat ? @"H:mm:ss" : @"h:mm:ss a")];
            label.text = str;
        }

        return label;
    }
    return %orig;
}
%end


@interface SBSOSLockGestureObserver
- (void)pressSequenceRecognizerDidCompleteSequence:(id)arg1 ;
@end

%hook SBSOSLockGestureObserver
- (void)pressSequenceRecognizerDidCompleteSequence:(id)arg1
{
    %orig;
    isInSOSMode = disableInSOSMode;
}
%end

@interface SBLockScreenBiometricAuthenticationCoordinator
- (BOOL)isUnlockingDisabled;
@end

%hook SBLockScreenBiometricAuthenticationCoordinator
- (BOOL)isUnlockingDisabled
{
    // if (!truePasscode || ![truePassocde length]) return true;  // Disallow biometrics when truePasscode is absent
    return isTweakEnabled && disableBioDuringTime
        ? (isTemporaryDisabled() || %orig)
        : %orig;
}
%end




@interface SBWiFiManager : NSObject
+ (id)sharedInstance;
- (id)currentNetworkName;
@end

static BOOL isUsingWiFi()
{
    if (!useGracePeriodOnWiFi)
        return NO;

    SBWiFiManager * SBWFM = [SBWiFiManager sharedInstance];
    if (!SBWFM)
        return NO;

    NSString * SSID = [SBWFM currentNetworkName];
    return SSID
        && [SSID length]
        && allowedSSIDs
        && [allowedSSIDs containsObject:SHA1(SSID)];
}

typedef struct __WiFiDeviceClient*  WiFiDeviceClientRef;
typedef void (*WiFiLinkCallback_t)          (WiFiDeviceClientRef device, const void *object);
typedef void (*WiFiRegisterLinkCallback_t)  (WiFiDeviceClientRef, WiFiLinkCallback_t,const void *);
//ToDo Is this being erroneously called upon respring..?
//Otherwise why is it no ptreserving the grace period?
static void _WiFiLinkDidChange(WiFiDeviceClientRef, void const *)
{
    if (allowWiFiGPWhileLocked)
        updateWiFiGracePeriod();
    resetToastReasonIfLeft();
}



@interface BluetoothDevice : NSObject
- (NSString *)name;
- (NSString *)address;
@end

@interface BluetoothManager : NSObject
+ (id)  sharedInstance;
- (id)  connectedDevices;
- (void)_connectedStatusChanged;
@end

static BOOL isUsingBT()
{
    if (useGracePeriodOnBT && allowedBTs) {
        NSArray * connectedDevices = [[BluetoothManager sharedInstance] connectedDevices];
        for (BluetoothDevice * bluetoothDevice in connectedDevices) {
            NSString * deviceAddress = [bluetoothDevice address];
            if (deviceAddress && [deviceAddress length] && [allowedBTs containsObject:SHA1(deviceAddress)]) {
                return YES;
            }
        }
    }
    return NO;
}

%hook BluetoothManager
- (void)_connectedStatusChanged
{
    %orig;
    if (allowBTGPWhileLocked)
        updateBTGracePeriod();
    resetToastReasonIfLeft();
}
%end


@interface VolumeControl
+ (id)  sharedVolumeControl;
- (BOOL)headphonesPresent;
@end

static BOOL isUsingHeadphones()
{
    return [[%c(VolumeControl) sharedVolumeControl] headphonesPresent];
}


@interface BCBatteryDeviceController : NSObject
+ (id)sharedInstance;
- (NSArray *)connectedDevices;
@end

@interface BCBatteryDevice : NSObject
@property(nonatomic) unsigned long long accessoryCategory;
@end

static BOOL isUsingWatch()
{
    BCBatteryDeviceController *batteryDeviceController = [BCBatteryDeviceController sharedInstance];
    if (!batteryDeviceController) {
        return false;
    }

    for (BCBatteryDevice *device in [batteryDeviceController connectedDevices]) {
        if ([device accessoryCategory] == 3) {
            return true;
        }
    }

    return false;
}





static uint64_t getState(char const * const name)
{
    int token;
    notify_register_check(name, &token);
    uint64_t state;
    notify_get_state(token, &state);
    notify_cancel(token);
    return state;
}

static void displayStatusChanged(
    CFNotificationCenterRef center, void * observer,
    CFStringRef name, void const * object, CFDictionaryRef userInfo)
{
    if (isTweakEnabled && !isInSOSMode) {
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, PASSBY_AUTOUNLOCK_DELAY_MILLISECONDS * 1000 * 1000),
            dispatch_get_main_queue(),
            ^(void)
            {
                resetToastReasonIfLeft();

                if (!getState("com.apple.iokit.hid.displayStatus")
                || !isDeviceLocked()
                || ![getTruePasscode() length]
                )
                    return;

                PBUnlockReason reason = graceReason();
                if (reason == PBUnlockReasonNone)
                    return;

                unlockDevice();

                // The return value is unreliable on newer iOS (auth may complete
                // asynchronously), so check the real lock state shortly after
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                    dispatch_get_main_queue(),
                    ^{
                        if (!isDeviceLocked())
                            showUnlockToastIfNeeded(reason);
                    }
                );
            }
        );
    }
}

static void lockstateChanged(
    CFNotificationCenterRef center, void * observer,
    CFStringRef name, void const * object, CFDictionaryRef userInfo)
{
    if (isTweakEnabled) {
        // Main queue: serialises handlers and owns graceTimeoutTimer
        dispatch_async(dispatch_get_main_queue(),
            ^{
                BOOL lockedState = isDeviceLocked();

                if (lockedState) {
                    if (!lastLockedState) {
                        if (graceTimeoutTimer) {
                            [graceTimeoutTimer invalidate];
                            [graceTimeoutTimer release];
                            graceTimeoutTimer = nil;
                        } else if (unlockedWithTimeout) {
                            invalidateAllGracePeriods();
                        } else {
                            updateAllGracePeriods();
                        }

                        if (savePasscode)
                            saveAllGracePeriods();

                        unlockedWithTimeout = NO;
                    }
                } else if (lastLockedState) {
                    [lastUnlock release];
                    lastUnlock = [NSDate new];

                    isDisabledUntilNext = NO;

                    // Any unlock other than the guest one just attempted is the owner's
                    if (guestLockout && CFAbsoluteTimeGetCurrent() - guestUnlockTime > 5)
                        guestLockout = NO;

                    if (isKeptDisabled
                    && [disableToDate compare:[NSDate date]] == NSOrderedAscending
                    ) {
                        isKeptDisabled = NO;
                    }
                }

                lastLockedState = lockedState;
            }
        );
    }
    PBLog(@"*g* done setting lockedState: ", lastLockedState);
}




static void passBySettingsChanged(
    CFNotificationCenterRef center, void * observer,
    CFStringRef name, void const * object, CFDictionaryRef userInfo)
{
    NSDictionary * passByDict =
        [   [NSDictionary alloc]
            initWithContentsOfFile:@(PLIST_PATH)
        ]?: [NSDictionary new];

    isTweakEnabled          =   [[passByDict valueForKey:@"isEnabled"]              ?:@NO   boolValue];
    savePasscode            =   [[passByDict valueForKey:@"savePasscode"]           ?:@NO   boolValue];
    showLastUnlock          =   [[passByDict valueForKey:@"showLastUnlock"]         ?:@NO   boolValue];
    showUnlockToast         =   [[passByDict valueForKey:@"showUnlockToast"]        ?:@YES  boolValue];
    use24hFormat            =   [[passByDict valueForKey:@"use24hFormat"]           ?:@YES  boolValue];


    useGracePeriod          =   [[passByDict valueForKey:@"useGracePeriod"]         ?:@NO   boolValue];
    gracePeriod             =   [[passByDict valueForKey:@"gracePeriod"]            ?:@(0)  intValue];
    gracePeriod            *=   [[passByDict valueForKey:@"gracePeriodUnit"]        ?:@(1)  intValue];

    useGracePeriodOnWiFi    =   [[passByDict valueForKey:@"useGracePeriodOnWiFi"]   ?:@NO   boolValue];
    gracePeriodOnWiFi       =   [[passByDict valueForKey:@"gracePeriodOnWiFi"]      ?:@(0)  intValue];
    gracePeriodOnWiFi      *=   [[passByDict valueForKey:@"gracePeriodUnitOnWiFi"]  ?:@(1)  intValue];
    allowWiFiGPWhileLocked  =   [[passByDict valueForKey:@"allowWiFiGPWhileLocked"] ?:@NO   boolValue];

    useGracePeriodOnBT      =   [[passByDict valueForKey:@"useGracePeriodOnBT"]     ?:@NO   boolValue];
    gracePeriodOnBT         =   [[passByDict valueForKey:@"gracePeriodOnBT"]        ?:@(0)  intValue];
    gracePeriodOnBT        *=   [[passByDict valueForKey:@"gracePeriodUnitOnBT"]    ?:@(1)  intValue];
    allowBTGPWhileLocked    =   [[passByDict valueForKey:@"allowBTGPWhileLocked"]   ?:@NO   boolValue];


    headphonesAutoUnlock    =   [[passByDict valueForKey:@"headphonesAutoUnlock"]   ?:@NO   boolValue];
    watchAutoUnlock         =   [[passByDict valueForKey:@"watchAutoUnlock"]        ?:@NO   boolValue];


    useMagicPasscode        =   [[passByDict valueForKey:@"useMagicPasscode"]       ?:@NO   boolValue];

    useGuestPasscode        =   [[passByDict valueForKey:@"useGuestPasscode"]       ?:@NO   boolValue];
    guestTimeout            =   [[passByDict valueForKey:@"guestTimeout"]           ?:@(5)  intValue];
    [guestPasscodeHash release];
    guestPasscodeHash       =   [[passByDict valueForKey:@"guestPasscodeHash"] copy];
    passcodeLength          =   [[passByDict valueForKey:@"passcodeLength"]         ?:@(6)  intValue];
    timeShift               =   [[passByDict valueForKey:@"timeShift"]              ?:@(0)  intValue];

    disableInSOSMode        =   [[passByDict valueForKey:@"disableInSOSMode"]       ?:@YES  boolValue];
    disableDuringTime       =   [[passByDict valueForKey:@"disableDuringTime"]      ?:@NO   boolValue];
    disableBioDuringTime    =   [[passByDict valueForKey:@"disableBioDuringTime"]   ?:@NO   boolValue];
    keepDisabledAfterTime   =   [[passByDict valueForKey:@"keepDisabledAfterTime"]  ?:@NO   boolValue];
    disableAlert            =   [[passByDict valueForKey:@"disableAlert"]           ?:@NO   boolValue];

    disableDuringTime =
        disableDuringTime
        && parseTime(&disableFromTime, [passByDict valueForKey:@"disableFromTime"])
        && parseTime(&disableToTime,   [passByDict valueForKey:@"disableToTime"]);

    if (disableDuringTime)
        refreshDisabledInterval();

    parseDigitsConfiguration(&first,
        [passByDict valueForKey:@"firstTwoCustomDigits"]    ?:@"00",
        [[passByDict valueForKey:@"firstTwo"]               ?:@(7)  intValue],
        [[passByDict valueForKey:@"firstTwoReversed"]       ?:@NO   boolValue]
    );
    parseDigitsConfiguration(&second,
        [passByDict valueForKey:@"secondTwoCustomDigits"]   ?:@"00",
        [[passByDict valueForKey:@"secondTwo"]              ?:@(7)  intValue],
        [[passByDict valueForKey:@"secondTwoReversed"]      ?:@NO   boolValue]
    );
    parseDigitsConfiguration(&last,
        [passByDict valueForKey:@"lastTwoCustomDigits"]     ?:@"00",
        [[passByDict valueForKey:@"lastTwo"]                ?:@(7)  intValue],
        [[passByDict valueForKey:@"lastTwoReversed"]        ?:@NO   boolValue]
    );

    if ([[passByDict valueForKey:@"timeShiftDirection"] ?:@"+" characterAtIndex:0] == '-')
        timeShift = -timeShift;

    NSData * passcodeData = [passByDict valueForKey:@"passcode"];

    ensureUUID();

    if (passcodeData && [passcodeData length]) {
        NSString * decrypted = AES128DecryptString(passcodeData, UUID);
        if (decrypted) {
            setTruePasscode(decrypted);
        }
    } else if (savePasscode
    && [getTruePasscode() length] == passcodeLength
    ) {
        savePasscodeToFile();
    }

    [passByDict release];

    [gracePeriodEnds        release];
    gracePeriodEnds         = nil;

    @synchronized(WiFiGracePeriodSyncObj) {
        [gracePeriodWiFiEnds    release];
        gracePeriodWiFiEnds     = nil;
    }

    @synchronized(BTGracePeriodSyncObj) {
        [gracePeriodBTEnds      release];
        gracePeriodBTEnds       = nil;
    }
}

static void passByWiFiListChanged(
    CFNotificationCenterRef center, void * observer,
    CFStringRef name, void const * object, CFDictionaryRef userInfo)
{
    NSDictionary * WiFiListDict =
        [   [NSDictionary alloc]
            initWithContentsOfFile:@(WIFI_PLIST_PATH)
        ]?: [NSDictionary new];

    NSMutableArray * WiFiListArr =
        [   [NSMutableArray alloc]
            initWithCapacity:[WiFiListDict count]
        ];

    for(NSString * key in [WiFiListDict keyEnumerator])
        if ([[WiFiListDict valueForKey:key] boolValue])
            [WiFiListArr addObject:[key copy]];

    [allowedSSIDs release];
    allowedSSIDs = [[NSArray alloc] initWithArray:WiFiListArr copyItems:YES];
    [WiFiListDict release];
    [WiFiListArr release];
}

static void passByBTListChanged(
    CFNotificationCenterRef center, void * observer,
    CFStringRef name, void const * object, CFDictionaryRef userInfo)
{
    NSDictionary * BTListDict =
        [   [NSDictionary alloc]
            initWithContentsOfFile:@(BT_PLIST_PATH)
        ]?: [NSDictionary new];

    NSMutableArray * BTListArr =
        [   [NSMutableArray alloc]
            initWithCapacity:[BTListDict count]
        ];

    for(NSString * key in [BTListDict keyEnumerator])
        if ([[BTListDict valueForKey:key] boolValue])
            [BTListArr addObject:[key copy]];

    [allowedBTs release];
    allowedBTs = [[NSArray alloc] initWithArray:BTListArr copyItems:YES];
    [BTListDict release];
    [BTListArr release];
}

static void testToast(
    CFNotificationCenterRef center, void * observer,
    CFStringRef name, void const * object, CFDictionaryRef userInfo)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        showToast(@"wifi", @"PassBy: Test toast");
    });
}

static void flipSwitchOn(
    CFNotificationCenterRef center, void * observer,
    CFStringRef name, void const * object, CFDictionaryRef userInfo)
{
    @synchronized(ManuallyDisabledSyncObj) {
        isManuallyDisabled = NO;
    }
}

static void flipSwitchOff(
    CFNotificationCenterRef center, void * observer,
    CFStringRef name, void const * object, CFDictionaryRef userInfo)
{
    @synchronized(ManuallyDisabledSyncObj) {
        isManuallyDisabled = YES;
    }
}


static void setDarwinNCObserver(CFNotificationCenterRef notification_center, CFNotificationCallback callback, CFStringRef name)
{
    CFNotificationCenterAddObserver(notification_center, NULL, callback, name, NULL, (CFNotificationSuspensionBehavior) NULL);
}

static BOOL ensureUUID()
{
    if (UUID)
        return YES;

    NSUUID * vendorID = [[UIDevice currentDevice] identifierForVendor];
    if (!vendorID)
        return NO;

    uuid_t bytes;
    [vendorID getUUIDBytes:bytes];
    UUID = [[NSData alloc] initWithBytes:bytes length:sizeof(bytes)];
    return YES;
}

static void registerWiFiLinkCallback(int attemptsLeft)
{
    void * wifiLibHandle = dlopen("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi", RTLD_NOW);
    if (!wifiLibHandle)
        return;

    WiFiRegisterLinkCallback_t WiFiRegisterLinkCallback_sym;
    *(void **) (&WiFiRegisterLinkCallback_sym) = dlsym(wifiLibHandle, "WiFiDeviceClientRegisterLinkCallback");
    if (!WiFiRegisterLinkCallback_sym)
        return;

    // MSHookIvar on nil dereferences address 0, so check the manager first
    SBWiFiManager * wifiManager = [SBWiFiManager sharedInstance];
    WiFiDeviceClientRef device  = wifiManager
        ? MSHookIvar<WiFiDeviceClientRef>(wifiManager, "_device")
        : NULL;

    if (device) {
        (*WiFiRegisterLinkCallback_sym)(device, _WiFiLinkDidChange, NULL);
    } else if (attemptsLeft > 0) {
        // WiFi manager may not be ready this early in SpringBoard; retry shortly
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
            dispatch_get_main_queue(),
            ^{ registerWiFiLinkCallback(attemptsLeft - 1); }
        );
    }
}

%ctor
{
    // Must be loaded before %init, or hooks on its classes are silently skipped
    dlopen("/System/Library/PrivateFrameworks/SpringBoardUIServices.framework/SpringBoardUIServices", RTLD_LAZY);

    %init;

    WiFiGracePeriodSyncObj  = [NSObject new];
    BTGracePeriodSyncObj    = [NSObject new];
    ManuallyDisabledSyncObj = [NSObject new];
    DisabledTimeSyncObj     = [NSObject new];
    PasscodeSyncObj         = [NSObject new];

    {   // Set event-listener callbacks
        CFNotificationCenterRef notification_center = CFNotificationCenterGetDarwinNotifyCenter();
        setDarwinNCObserver(notification_center, passBySettingsChanged,  CFSTR("com.giorgioiavicoli.passby/reload"));
        setDarwinNCObserver(notification_center, passByWiFiListChanged,  CFSTR("com.giorgioiavicoli.passby/wifi"));
        setDarwinNCObserver(notification_center, passByBTListChanged,    CFSTR("com.giorgioiavicoli.passby/bt"));
        setDarwinNCObserver(notification_center, testToast,              CFSTR("com.giorgioiavicoli.passby/testtoast"));
        setDarwinNCObserver(notification_center, flipSwitchOn,           CFSTR("com.giorgioiavicoli.passbyflipswitch/on"));
        setDarwinNCObserver(notification_center, flipSwitchOff,          CFSTR("com.giorgioiavicoli.passbyflipswitch/off"));

        setDarwinNCObserver(notification_center, displayStatusChanged,   CFSTR("com.apple.iokit.hid.displayStatus"));
        setDarwinNCObserver(notification_center, lockstateChanged,       CFSTR("com.apple.springboard.lockstate"));
    }
    
    ensureUUID();

    passBySettingsChanged(NULL, NULL, NULL, NULL, NULL);
    passByWiFiListChanged(NULL, NULL, NULL, NULL, NULL);
    passByBTListChanged(NULL, NULL, NULL, NULL, NULL);

    unlockedWithTimeout = NO;
    wasUsingHeadphones  = NO;
    isInSOSMode         = NO;
    isKeptDisabled      = NO;
    isManuallyDisabled  = NO;
    isDisabledUntilNext = NO;
    lastLockedState     = YES;

    if (savePasscode) {
        loadAllGracePeriods();
    }

    registerWiFiLinkCallback(6);
}
