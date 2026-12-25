
/* Match BusyBox: prefer the FAT32 root label over stale BPB text. */
int cmu150_label(void);
int cmu150_label(void)
{
	fat_itr *it = malloc_cache_aligned(sizeof(*it));
	fsdata fs;
	boot_sector bs;
	volume_info vi;
	int bits;
	dir_entry *d;
	int match = 0, left = 65536;

	if (!it || fat_itr_root(it, &fs)) {
		free(it);
		return -1;
	}
	if (fs.fatsize == 32) {
		match = -1;
		while (left-- && (d = next_dent(it))) {
			/* BusyBox masks directory/LFN bits; archive is legal here. */
			if ((u8)d->nameext.name[0] == 0xe5 ||
			    (d->attr & 0x3f) == ATTR_VFAT ||
			    (d->attr & (ATTR_VOLUME | ATTR_DIR)) != ATTR_VOLUME ||
			    d->start || d->starthi)
				continue;
			if (!memcmp(&d->nameext, "NO NAME    ", 11))
				break;
			printf("CMU150: FAT32 root label='%.11s' attr=%02x\n",
			       (const char *)&d->nameext, d->attr);
			match = !memcmp(&d->nameext, "CMU150OS   ", 11);
			break;
		}
		if (match < 0 && (it->dent || it->last_cluster) &&
		    !read_bootsectandvi(&bs, &vi, &bits)) {
			printf("CMU150: FAT32 BPB label='%.11s'\n", vi.volume_label);
			match = !memcmp(vi.volume_label, "CMU150OS   ", 11);
		}
	} else {
		printf("CMU150: skip FAT%d\n", fs.fatsize);
	}
	free(fs.fatbuf);
	free(it);
	return left < 0 ? -1 : match;
}
