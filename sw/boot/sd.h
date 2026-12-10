// Skink Max's boot loader: the card (sd.c).
#ifndef SD_H
#define SD_H

#include <stdint.h>

enum {
	SD_OK,
	SD_NO_CARD,      // nothing answered CMD0
	SD_UNUSABLE,     // a version 2 card that won't take 2.7-3.6 V
	SD_NO_INIT,      // it wouldn't finish initialising
	SD_READ_ERROR,   // a read wasn't taken, or no data came
	SD_CRC_ERROR,    // data came with the wrong CRC
};

struct sd_info {
	int v2;              // a version 2 card
	int block_addressed; // SDHC or SDXC
};

int sd_init(struct sd_info *info);
int sd_read(uint32_t lba, uint8_t *buf);   // one 512-byte block
// n blocks (1-65535) from lba on, in one command, into buf (8-aligned);
// each, if not null, is told how many have come after each one (from 0
// again if the read is tried again)
int sd_read_blocks(uint32_t lba, uint32_t n, uint8_t *buf, void (*each)(uint32_t done));

extern unsigned sd_retries;   // reads that had to be tried again

#endif
