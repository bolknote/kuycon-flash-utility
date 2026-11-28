#ifndef G32X_SFDP_REPORT_H
#define G32X_SFDP_REPORT_H
#import <Foundation/Foundation.h>
#include "rtk_sfdp.h"

static NSString *hex_data(const void *bytes, size_t count) {
    const uint8_t *p = bytes;
    NSMutableString *s = [NSMutableString stringWithCapacity:count * 2];
    for (size_t i = 0; i < count; ++i) [s appendFormat:@"%02x", p[i]];
    return s;
}
static void report_sfdp(NSMutableDictionary *report, const RtkSfdpInfo *sf) {
    report[@"sfdp_supported"] = sf->supported ? @YES : @NO;
    report[@"sfdp_header_hex"] = hex_data(sf->raw_header, sizeof(sf->raw_header));
    if (sf->supported) {
        report[@"sfdp_revision"] = [NSString stringWithFormat:@"%u.%u",
                                    sf->major_rev, sf->minor_rev];
        report[@"sfdp_header_count"] = @(sf->header_count);
        report[@"sfdp_density_bytes"] = @(sf->density_bytes);
        report[@"sfdp_4k_opcode_20_confirmed"] = sf->erase_4k_20_confirmed ? @YES : @NO;
        if (sf->raw_bfpt_len > 0)
            report[@"sfdp_bfpt_hex"] = hex_data(sf->raw_bfpt, sf->raw_bfpt_len);
        NSMutableArray *erasers = [NSMutableArray new];
        for (size_t i = 0; i < sf->erase_type_count; ++i) {
            [erasers addObject:@{
                @"opcode": [NSString stringWithFormat:@"0x%02x", sf->erase_types[i].opcode],
                @"size_bytes": @(sf->erase_types[i].size_bytes)
            }];
        }
        report[@"sfdp_erase_types"] = erasers;
        NSMutableArray *tables = [NSMutableArray new];
        for (size_t i = 0; i < sf->table_count; ++i) {
            const RtkSfdpTable *t = &sf->tables[i];
            [tables addObject:@{
                @"index": @(i),
                @"id": [NSString stringWithFormat:@"0x%02x", t->id_lsb],
                @"id_msb": [NSString stringWithFormat:@"0x%02x", t->id_msb],
                @"revision": [NSString stringWithFormat:@"%u.%u", t->major_rev, t->minor_rev],
                @"dwords": @(t->dwords),
                @"offset": @(t->offset),
                @"offset_hex": [NSString stringWithFormat:@"0x%06x", t->offset],
                @"header_hex": hex_data(t->raw_header, sizeof(t->raw_header)),
                @"data_hex": hex_data(t->raw_data, t->raw_data_len)
            }];
        }
        report[@"sfdp_tables"] = tables;
    }
}

#endif
