#ifndef CRYPTO_H
#define CRYPTO_H

#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonCryptor.h>

static inline NSString * SHA1(NSString * str)
{
    NSMutableData * hashData = [[NSMutableData alloc] initWithLength:CC_SHA1_DIGEST_LENGTH];
    NSData * data = [str dataUsingEncoding:NSUTF8StringEncoding];

    unsigned char * hashBytes = (unsigned char *)[hashData mutableBytes];

    if (CC_SHA1([data bytes], [data length], hashBytes)) {
        NSUInteger len  = [hashData length];
        NSMutableString * hash  = [NSMutableString stringWithCapacity:(len * 2)];

        for (int i = 0; i < len; ++i)
            [hash appendString:[NSString stringWithFormat:@"%02lx", (unsigned long)hashBytes[i]]];

        return [NSString stringWithString:hash];
    }
    return nil;
}

// Guest passcode is only ever stored as this salted hash
static inline NSString * hashGuestPasscode(NSString * passcode)
{
    return SHA1([@"com.giorgioiavicoli.passby.guest:" stringByAppendingString:passcode]);
}

static inline NSData * aes(
    NSData *    data,
    NSData *    key,
    CCOperation operation,
    CCOptions   options)
{
    // AES-128 needs a 16-byte key; a missing UUID must fail cleanly, not crash
    if (!data || [key length] != kCCKeySizeAES128)
        return nil;

    uint32_t const data_length  = (uint32_t) [data length];
    uint32_t const out_capacity = (int)(data_length / kCCBlockSizeAES128 + 1) * kCCBlockSizeAES128;

    NSMutableData * output =
        [NSMutableData
            dataWithLength:out_capacity
        ];

    size_t bytes_written;

    CCCryptorStatus ccStatus = CCCrypt(
        operation, kCCAlgorithmAES128, options,
        (char const *)  [key bytes], [key length],
        [key bytes], // Initialization Vector (IV)
        (void const *)  [data bytes], data_length,
        (void *)        [output mutableBytes],
        out_capacity,
        &bytes_written
    );

    if (bytes_written < out_capacity)
        [output setLength:bytes_written];

    return ccStatus == kCCSuccess ? output : nil;
}

static inline NSData * AES128Encrypt(NSData * data, NSData * key)
{
    return aes(data, key,
               kCCEncrypt,
               kCCOptionPKCS7Padding);
}

static inline NSData * AES128Decrypt(NSData * data, NSData * key)
{
    return aes(data, key,
               kCCDecrypt,
               kCCOptionPKCS7Padding);
}

// nil-safe decrypt-to-string (NSString initWithData: must never get nil)
static inline NSString * AES128DecryptString(NSData * data, NSData * key)
{
    NSData * plain = AES128Decrypt(data, key);
    return plain
        ? [[[NSString alloc] initWithData:plain encoding:NSUTF8StringEncoding] autorelease]
        : nil;
}

#endif // CRYPTO_H