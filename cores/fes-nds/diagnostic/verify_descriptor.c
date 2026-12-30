// SPDX-License-Identifier: GPL-3.0-or-later
#include <bearssl.h>
#include <string.h>

// The modulus is a trusted build input, never a field read from the NAND.
extern unsigned char stage2_modulus[128];

int verify_descriptor(const unsigned char sector[512], const unsigned char flash[40])
{
    unsigned char exponent[] = {1, 0, 1};
    br_rsa_public_key key = {stage2_modulus, 128, exponent, sizeof exponent};
    unsigned char block[128], digest[20];
    br_sha1_context hash;
    memcpy(block, sector + 0x100, sizeof block);
    if (!br_rsa_i15_public(block, sizeof block, &key))
        return 0;
    // The DSi type-1 encoded block carries a fixed 116-byte signed message.
    static const unsigned char prefix[] = {0,1,255,255,255,255,255,255,255,255,255,0};
    if (memcmp(block, prefix, sizeof prefix))
        return 0;
    const unsigned char *message = block + sizeof prefix;
    br_sha1_init(&hash);
    br_sha1_update(&hash, message, 0x60);
    br_sha1_out(&hash, digest);
    if (memcmp(digest, message + 0x60, sizeof digest))
        return 0;
    br_sha1_init(&hash);
    br_sha1_update(&hash, flash, 40);
    br_sha1_update(&hash, sector, 0x100);
    br_sha1_update(&hash, sector + 0x180, 0x80);
    br_sha1_out(&hash, digest);
    return memcmp(digest, message + 0x10, sizeof digest) == 0;
}
