#ifndef PASSBYGRACEPERIODHELPER_H
#define PASSBYGRACEPERIODHELPER_H

static void updateGracePeriod()
{
    [gracePeriodEnds release];

    gracePeriodEnds =
        useGracePeriod
            ? (gracePeriod
                ? [[NSDate dateWithTimeIntervalSinceNow:gracePeriod] retain]
                : [[NSDate distantFuture] copy]
            ) : nil;
}

static void updateWiFiGracePeriod()
{
    @synchronized(WiFiGracePeriodSyncObj) {
        [gracePeriodWiFiEnds release];
        gracePeriodWiFiEnds =
            useGracePeriodOnWiFi && isUsingWiFi()
                ? (gracePeriodOnWiFi
                    ? [[NSDate dateWithTimeIntervalSinceNow:gracePeriodOnWiFi] retain]
                    : [[NSDate distantFuture] copy]
                ) : nil;
    }
}

static void updateBTGracePeriod()
{
    @synchronized(BTGracePeriodSyncObj) {
        [gracePeriodBTEnds release];
        gracePeriodBTEnds =
            useGracePeriodOnBT && isUsingBT()
                ? (gracePeriodOnBT
                    ? [[NSDate dateWithTimeIntervalSinceNow:gracePeriodOnBT] retain]
                    : [[NSDate distantFuture] copy]
                ) : nil;
    }
}

static void updateAllGracePeriods()
{
    updateGracePeriod();
    updateWiFiGracePeriod();
    updateBTGracePeriod();
    wasUsingHeadphones = isUsingHeadphones();
}

static void invalidateAllGracePeriods()
{
    [gracePeriodEnds release];
    gracePeriodEnds = nil;

    @synchronized(WiFiGracePeriodSyncObj) {
        [gracePeriodWiFiEnds release];
        gracePeriodWiFiEnds = nil;
    }

    @synchronized(BTGracePeriodSyncObj) {
        [gracePeriodBTEnds release];
        gracePeriodBTEnds = nil;
    }

    wasUsingHeadphones = NO;
}

static void saveAllGracePeriods()
{
    NSMutableDictionary * gracePeriods =
        [   [NSMutableDictionary alloc]
            initWithContentsOfFile:@(GP_PLIST_PATH)
        ] ?:[NSMutableDictionary new];

    if (useGracePeriod && gracePeriodEnds) {
        NSData * GPData =
            AES128Encrypt(
                [stringFromDateAndFormat(gracePeriodEnds, @"ddMMyyyyHHmmss")
                    dataUsingEncoding:NSUTF8StringEncoding
                ], UUID
            );
        if (GPData)
            [gracePeriods setObject:GPData forKey:@"gp"];
    }

    @synchronized(WiFiGracePeriodSyncObj) {
        if (useGracePeriodOnWiFi && gracePeriodWiFiEnds) {
            NSData * WiFiGPData =
                AES128Encrypt(
                    [stringFromDateAndFormat(gracePeriodWiFiEnds, @"ddMMyyyyHHmmss")
                        dataUsingEncoding:NSUTF8StringEncoding
                    ], UUID
                );
            if (WiFiGPData)
                [gracePeriods setObject:WiFiGPData forKey:@"gpwifi"];
        }
    }

    @synchronized(BTGracePeriodSyncObj) {
        if (useGracePeriodOnBT && gracePeriodBTEnds) {
            NSData * BTGPData =
                AES128Encrypt(
                    [stringFromDateAndFormat(gracePeriodBTEnds, @"ddMMyyyyHHmmss")
                        dataUsingEncoding:NSUTF8StringEncoding
                    ], UUID
                );
            if (BTGPData)
                [gracePeriods setObject:BTGPData forKey:@"gpbt"];
        }
    }

    [gracePeriods writeToFile:@(GP_PLIST_PATH) atomically:YES];
    [gracePeriods release];
}

static void loadAllGracePeriods()
{
    NSDictionary * gracePeriods =
        [   [NSDictionary alloc]
            initWithContentsOfFile:@(GP_PLIST_PATH)
        ];

    if (gracePeriods) {
        NSData * GPData;

        if (useGracePeriod 
        && (GPData = [gracePeriods valueForKey:@"gp"])
        ) {
            NSString * GPString = [AES128DecryptString(GPData, UUID) retain];

            gracePeriodEnds =
                [   (GPString ? dateFromStringAndFormat(GPString, @"ddMMyyyyHHmmss") : nil)
                    copy
                ];

            [GPString release];
        }

        NSData * WiFiGPData;

        if (useGracePeriodOnWiFi 
        && (WiFiGPData = [gracePeriods valueForKey:@"gpwifi"])
        ) {
            NSString * WiFiGPString = [AES128DecryptString(WiFiGPData, UUID) retain];

            @synchronized(WiFiGracePeriodSyncObj) {
                gracePeriodWiFiEnds =
                    [   (WiFiGPString ? dateFromStringAndFormat(WiFiGPString, @"ddMMyyyyHHmmss") : nil)
                        copy
                    ];
            }

            [WiFiGPString release];
        }

        NSData * BTGPData;

        if (useGracePeriodOnBT
        && (BTGPData = [gracePeriods valueForKey:@"gpbt"])
        ) {
            NSString * BTPString = [AES128DecryptString(BTGPData, UUID) retain];
            @synchronized(BTGracePeriodSyncObj) {
                gracePeriodBTEnds =
                    [   (BTPString ? dateFromStringAndFormat(BTPString, @"ddMMyyyyHHmmss") : nil)
                        copy
                    ];
            }
            [BTPString release];
        }
    }

    [gracePeriods release];

}

static void refreshDisabledInterval()
{
    @synchronized(DisabledTimeSyncObj) {
        [currentDay         release];
        [disableFromDate    release];
        [disableToDate      release];

        currentDay = [NSDate new];

        // dateBySettingHour: returns autoreleased objects; retain what we keep
        disableFromDate =
            [[  [NSCalendar currentCalendar]
                dateBySettingHour:  disableFromTime.hours
                minute:             disableFromTime.minutes
                second:0
                ofDate:currentDay
                options:NSCalendarMatchFirst
            ] retain];
        disableToDate =
            [[  [NSCalendar currentCalendar]
                dateBySettingHour:  disableToTime.hours
                minute:             disableToTime.minutes
                second:0
                ofDate:currentDay
                options:NSCalendarMatchFirst
            ] retain];
    }
}

static BOOL isTemporaryDisabled()
{
    if (!disableDuringTime)
        return NO;

    @synchronized(DisabledTimeSyncObj) {
        if (keepDisabledAfterTime && isKeptDisabled)
            return YES;

        NSDate * currentDate = [NSDate date];
        if (!currentDay
        || ![   [NSCalendar currentCalendar]
                isDate:currentDate
                inSameDayAsDate:currentDay
        ]) {
            refreshDisabledInterval();
        }

        if (!disableFromDate || !disableToDate)
            return NO;

        if ([disableFromDate compare:disableToDate] == NSOrderedAscending
                ? [disableFromDate compare:currentDate] == NSOrderedAscending
                    && [currentDate compare:disableToDate] == NSOrderedAscending
                : [disableFromDate compare:currentDate] == NSOrderedAscending
                    || [currentDate compare:disableToDate] == NSOrderedAscending
        ) {
            isKeptDisabled = keepDisabledAfterTime;
            return YES;
        }
    }

    return NO;
}

typedef NS_ENUM(NSInteger, PBUnlockReason) {
    PBUnlockReasonNone = 0,
    PBUnlockReasonWatch,
    PBUnlockReasonTime,
    PBUnlockReasonWiFi,
    PBUnlockReasonBT,
    PBUnlockReasonHeadphones,
};

static PBUnlockReason graceReason()
{
    @synchronized(ManuallyDisabledSyncObj) {
        if (isManuallyDisabled || isDisabledUntilNext || guestLockout || isTemporaryDisabled())
            return PBUnlockReasonNone;
    }

    if (watchAutoUnlock && isUsingWatch())
        return PBUnlockReasonWatch;

    @synchronized(WiFiGracePeriodSyncObj) {
        if (gracePeriodWiFiEnds
        && [gracePeriodWiFiEnds compare:[NSDate date]] == NSOrderedDescending
        && isUsingWiFi()
        ) {
            return PBUnlockReasonWiFi;
        } else {
            [gracePeriodWiFiEnds release];
            gracePeriodWiFiEnds = nil;
        }
    }

    @synchronized(BTGracePeriodSyncObj) {
        if (gracePeriodBTEnds
        && [gracePeriodBTEnds compare:[NSDate date]] == NSOrderedDescending
        && isUsingBT()
        ) {
            return PBUnlockReasonBT;
        } else {
            [gracePeriodBTEnds release];
            gracePeriodBTEnds = nil;
        }
    }

    if (gracePeriodEnds
    && [gracePeriodEnds compare:[NSDate date]] == NSOrderedDescending)
        return PBUnlockReasonTime;

    if (headphonesAutoUnlock && wasUsingHeadphones && isUsingHeadphones())
        return PBUnlockReasonHeadphones;

    return PBUnlockReasonNone;
}


#else
#error "File already included"
#endif // PASSBYGRACEPERIODHELPER_H