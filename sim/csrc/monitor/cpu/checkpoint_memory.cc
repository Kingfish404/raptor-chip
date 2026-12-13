/* Sparse memory region I/O and cache/SQ/AXI memory overlay for checkpoints. */
#include "checkpoint_internal.h"
#include <errno.h>
#include <memory.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits>
#include <vector>
#ifdef RAPT_LARGE_PMEM
#include <sys/mman.h>
#include <unistd.h>
#endif

extern NPCState npc;

/* ---------------------------------------------------------------------------
 * Memory regions to dump/restore
 * ------------------------------------------------------------------------ */
typedef struct
{
  const char *fname;
  paddr_t base;
  size_t size;
  int skip_if_zero; /* skip emitting file if region is all-zero */
} ckpt_region_t;

static const ckpt_region_t kRegions[] = {
    {"mem_pmem.bin", MBASE, MSIZE, 0},
    {"mem_mrom.bin", MROM_BASE, MROM_SIZE, 0},
#ifndef RAPT_LARGE_PMEM
    {"mem_sdram.bin", SDRAM_BASE, SDRAM_SIZE, 1},
#endif
    {"mem_sram.bin", SRAM_BASE, SRAM_SIZE, 1},
    {"mem_flash.bin", FLASH_BASE, FLASH_SIZE, 1},
};
#define NR_REGIONS (sizeof(kRegions) / sizeof(kRegions[0]))

static int region_all_zero(const uint8_t *p, size_t n)
{
  /* Cheap word-wise scan. */
  const uint64_t *q = (const uint64_t *)p;
  size_t words = n / 8;
  for (size_t i = 0; i < words; i++)
    if (q[i] != 0)
      return 0;
  for (size_t i = words * 8; i < n; i++)
    if (p[i] != 0)
      return 0;
  return 1;
}

/* ---------------------------------------------------------------------------
 * Sparse region format
 *
 * Each non-empty region produces TWO files:
 *   - <region>.meta : plain-text manifest. Header keys, then chunk records.
 *       version=1
 *       size=<region_size_hex>
 *       chunk_size=<chunk_size_hex>
 *       chunks=<count_dec>
 *       chunk=<offset_hex>          (one line per non-zero chunk, in order)
 *   - <region>.bin  : binary, concatenation of non-zero chunks (each
 *                     chunk_size bytes), in the same order as the meta file.
 *
 * Backward compat on load: if `.meta` is missing but a full-size `.bin`
 * exists, treat it as a flat dump (legacy format).
 * ------------------------------------------------------------------------ */
#define CKPT_CHUNK_SIZE 4096u /* 4 KiB pages */

static void write_region(const char *dir, const ckpt_region_t *r)
{
  uint8_t *host = guest_to_host(r->base);
  if (host == NULL)
    return;
  if (r->skip_if_zero && region_all_zero(host, r->size))
  {
    Log("checkpoint: skip empty region %s (%zu bytes all-zero)", r->fname, r->size);
    return;
  }

  char meta_path[2048], bin_path[2048];
  snprintf(meta_path, sizeof(meta_path), "%s/%s.meta", dir, r->fname);
  snprintf(bin_path, sizeof(bin_path), "%s/%s", dir, r->fname);

  FILE *fmeta = fopen(meta_path, "w");
  FILE *fbin = fopen(bin_path, "wb");
  if (!fmeta || !fbin)
  {
    Error("checkpoint: cannot open %s/%s for write: %s",
          meta_path, bin_path, strerror(errno));
    if (fmeta)
      fclose(fmeta);
    if (fbin)
      fclose(fbin);
    return;
  }

  const size_t chunk = CKPT_CHUNK_SIZE;
  const size_t total = r->size;
#ifdef RAPT_LARGE_PMEM
  long page_size = 0;
  std::vector<unsigned char> resident;
  if (r->base == MBASE)
  {
    page_size = sysconf(_SC_PAGESIZE);
    if (page_size > 0)
    {
      resident.resize((total + (size_t)page_size - 1) / (size_t)page_size);
      if (mincore(host, total, resident.data()) != 0)
        resident.clear();
    }
  }
#endif
  size_t nz_chunks = 0;
  size_t bin_bytes = 0;

  /* Two-pass would be cleaner, but we can stream: write data chunks to .bin
   * during the scan, accumulate offsets, emit meta header + offsets at end. */
  size_t *offsets = NULL;
  size_t offsets_cap = 0;

  for (size_t off = 0; off < total; off += chunk)
  {
    size_t this_chunk = (off + chunk <= total) ? chunk : (total - off);
#ifdef RAPT_LARGE_PMEM
    if (!resident.empty())
    {
      bool any_resident = false;
      for (size_t page = off / (size_t)page_size;
           page <= (off + this_chunk - 1) / (size_t)page_size; ++page)
        any_resident |= (resident[page] & 1u) != 0;
      if (!any_resident)
        continue;
    }
#endif
    if (region_all_zero(host + off, this_chunk))
      continue;

    if (nz_chunks == offsets_cap)
    {
      offsets_cap = offsets_cap ? offsets_cap * 2 : 64;
      offsets = (size_t *)realloc(offsets, offsets_cap * sizeof(size_t));
    }
    offsets[nz_chunks++] = off;
    /* Always write CHUNK_SIZE bytes (zero-pad the tail chunk if any). */
    if (fwrite(host + off, 1, this_chunk, fbin) != this_chunk)
      Error("checkpoint: short write to %s: %s", bin_path, strerror(errno));
    if (this_chunk < chunk)
    {
      static const uint8_t zeros[CKPT_CHUNK_SIZE] = {0};
      if (fwrite(zeros, 1, chunk - this_chunk, fbin) != chunk - this_chunk)
        Error("checkpoint: short write to %s: %s", bin_path, strerror(errno));
    }
    bin_bytes += chunk;
  }

  fprintf(fmeta, "# raptor-chip sim checkpoint region manifest\n");
  fprintf(fmeta, "version=1\n");
  fprintf(fmeta, "size=0x%zx\n", total);
  fprintf(fmeta, "chunk_size=0x%zx\n", chunk);
  fprintf(fmeta, "chunks=%zu\n", nz_chunks);
  for (size_t k = 0; k < nz_chunks; k++)
    fprintf(fmeta, "chunk=0x%zx\n", offsets[k]);
  free(offsets);

  fclose(fmeta);
  fclose(fbin);

  size_t total_chunks = (total + chunk - 1) / chunk;
  Log("checkpoint: wrote %s (%zu/%zu chunks non-zero, %zu bytes, %.1f%% sparse)",
      r->fname, nz_chunks, total_chunks, bin_bytes,
      100.0 * (1.0 - (double)bin_bytes / (double)total));
}

static void load_region(const char *dir, const ckpt_region_t *r)
{
  char meta_path[2048], bin_path[2048];
  snprintf(meta_path, sizeof(meta_path), "%s/%s.meta", dir, r->fname);
  snprintf(bin_path, sizeof(bin_path), "%s/%s", dir, r->fname);

  uint8_t *host = guest_to_host(r->base);
  if (host == NULL)
    return; /* region not backed in this build config */

  FILE *fmeta = fopen(meta_path, "r");
  if (!fmeta)
  {
    /* Legacy fallback: full-size flat dump, or missing entirely (= all-zero). */
    FILE *fp = fopen(bin_path, "rb");
    if (!fp)
      return;
    size_t got = fread(host, 1, r->size, fp);
    fclose(fp);
    Log("checkpoint: loaded %s (legacy flat, %zu bytes)", bin_path, got);
    return;
  }

  /* Parse manifest. */
  size_t total = 0, chunk = 0, nchunks = 0;
  size_t *offsets = NULL;
  size_t offsets_cap = 0, offsets_n = 0;

  char line[128];
  while (fgets(line, sizeof(line), fmeta))
  {
    if (line[0] == '#' || line[0] == '\n')
      continue;
    if (strncmp(line, "size=", 5) == 0)
      total = (size_t)strtoull(line + 5, NULL, 0);
    else if (strncmp(line, "chunk_size=", 11) == 0)
      chunk = (size_t)strtoull(line + 11, NULL, 0);
    else if (strncmp(line, "chunks=", 7) == 0)
      nchunks = (size_t)strtoull(line + 7, NULL, 10);
    else if (strncmp(line, "chunk=", 6) == 0)
    {
      if (offsets_n == offsets_cap)
      {
        offsets_cap = offsets_cap ? offsets_cap * 2 : 64;
        offsets = (size_t *)realloc(offsets, offsets_cap * sizeof(size_t));
      }
      offsets[offsets_n++] = (size_t)strtoull(line + 6, NULL, 0);
    }
  }
  fclose(fmeta);

  if (chunk == 0 || total == 0 || total != r->size)
  {
    Error("checkpoint: %s has bad/mismatched header (size=0x%zx region=0x%zx)",
          meta_path, total, r->size);
    free(offsets);
    return;
  }
  if (offsets_n != nchunks)
  {
    Log("checkpoint: %s chunks=%zu but found %zu offset records (using actual)",
        meta_path, nchunks, offsets_n);
  }

  /* Zero region first; sparse load only writes the listed chunks. */
#ifdef RAPT_LARGE_PMEM
  if (r->base != MBASE || madvise(host, r->size, MADV_DONTNEED) != 0)
#endif
    memset(host, 0, r->size);

  FILE *fbin = fopen(bin_path, "rb");
  if (!fbin)
  {
    Error("checkpoint: meta found but %s missing", bin_path);
    free(offsets);
    return;
  }
  uint8_t *buf = (uint8_t *)malloc(chunk);
  size_t bytes = 0;
  for (size_t k = 0; k < offsets_n; k++)
  {
    if (fread(buf, 1, chunk, fbin) != chunk)
    {
      Error("checkpoint: short read at chunk %zu of %s", k, bin_path);
      break;
    }
    size_t off = offsets[k];
    if (off >= r->size)
      continue;
    size_t this_chunk = (off + chunk <= r->size) ? chunk : (r->size - off);
    memcpy(host + off, buf, this_chunk);
    bytes += this_chunk;
  }
  free(buf);
  free(offsets);
  fclose(fbin);
  Log("checkpoint: loaded %s (sparse: %zu chunks, %zu bytes -> %zu region bytes)",
      r->fname, offsets_n, offsets_n * chunk, bytes);
}

void checkpoint_write_all_regions(const char *dir)
{
  for (size_t i = 0; i < NR_REGIONS; i++)
    write_region(dir, &kRegions[i]);
}

void checkpoint_load_all_regions(const char *dir)
{
  for (size_t i = 0; i < NR_REGIONS; i++)
    load_region(dir, &kRegions[i]);
}

/* ---------------------------------------------------------------------------
 * Pending AXI / dirty cache / committed SQ overlay
 * ------------------------------------------------------------------------ */
struct SqOverlayByte
{
  uint8_t *host;
  uint8_t original;
};

static size_t overlay_pending_axi(SqOverlayByte *bytes)
{
  size_t count = 0;
  for (unsigned entry = 0; entry < 2; ++entry)
  {
    word_t addr, data;
    uint8_t strb;
    if (!cpu_read_axi_write_snapshot(entry != 0, &addr, &data, &strb))
      continue;
    // AXI data/strobes are already lane-shifted, including narrow writes
    // whose AWADDR is unaligned. Only cacheable main memory is relevant.
    word_t base = addr & ~(word_t)(sizeof(word_t) - 1);
    if (base < MBASE || base - MBASE >= MSIZE)
      continue;
    for (unsigned lane = 0; lane < sizeof(word_t); ++lane)
    {
      if (!(strb & (1u << lane)))
        continue;
      uint8_t *host = guest_to_host(base + lane);
      bytes[count++] = {host, *host};
      *host = uint8_t(data >> (lane * 8));
    }
  }
  return count;
}

static bool overlay_committed_sq(SqOverlayByte *bytes, size_t *byte_count, bool skip_mmio)
{
  *byte_count = 0;
  if (npc.sq_snapshot_valid == NULL)
    return true;

  // Read functional storage, with a value conversion for the preset's width.
  // Unconsumed RTL alias assignments can be optimized away by Verilator even
  // when their backing fields remain public; those fields then stay at reset
  // and silently omit committed stores from an otherwise valid checkpoint.
  uint32_t valid, committed;
  uint8_t capacity, head;
  if (!cpu_read_sq_snapshot_control(&valid, &committed, &capacity, &head))
    return false;
  if ((valid & ~committed) != 0 || capacity == 0 || capacity > 32 || head >= capacity)
    return false;

  for (uint8_t ordinal = 0; ordinal < capacity; ordinal++)
  {
    uint8_t entry = (head + ordinal) % capacity;
    if ((valid & (1u << entry)) == 0)
      continue;
    if (skip_mmio && guest_to_host(npc.sq_snapshot_paddr[entry]) == NULL)
      continue;

    uint8_t alu = npc.sq_snapshot_alu[entry];
    size_t size = (alu == 0x01) ? 1 : (alu == 0x03) ? 2
                : (alu == 0x0f) ? 4 : (alu == 0x1f) ? 8 : 0;
    if (size == 0)
      return false;
    for (size_t offset = 0; offset < size; offset++)
    {
      uint8_t *host = guest_to_host(npc.sq_snapshot_paddr[entry] + offset);
      if (host == NULL)
        return false;
    }
  }

  for (uint8_t ordinal = 0; ordinal < capacity; ordinal++)
  {
    uint8_t entry = (head + ordinal) % capacity;
    if ((valid & (1u << entry)) == 0)
      continue;
    if (skip_mmio && guest_to_host(npc.sq_snapshot_paddr[entry]) == NULL)
      continue;
    uint8_t alu = npc.sq_snapshot_alu[entry];
    size_t size = (alu == 0x01) ? 1 : (alu == 0x03) ? 2 : (alu == 0x0f) ? 4 : 8;
    for (size_t offset = 0; offset < size; offset++)
    {
      uint8_t *host = guest_to_host(npc.sq_snapshot_paddr[entry] + offset);
      bytes[*byte_count] = {host, *host};
      *host = (uint8_t)(npc.sq_snapshot_wdata[entry] >> (offset * 8));
      (*byte_count)++;
    }
  }
  return true;
}

static void restore_sq_overlay(const SqOverlayByte *bytes, size_t byte_count)
{
  while (byte_count > 0)
  {
    byte_count--;
    *bytes[byte_count].host = bytes[byte_count].original;
  }
}

bool checkpoint_with_memory_image(const std::function<void()> &consume, bool skip_mmio)
{
  if (!cpu_cache_snapshot_ready())
    return false;

  // Host RAM < pending outer writes < L2 < L1D < committed SQ. Read real
  // cache storage only at a stable ownership boundary. Restore every byte
  // in reverse order afterward, including overlapping copies, so a save
  // which continues execution cannot make stale-memory bugs disappear.
  SqOverlayByte axi_overlay[2 * sizeof(word_t)];
  size_t axi_count = overlay_pending_axi(axi_overlay);
  std::vector<CacheSnapshotWord> cache_words;
  cpu_read_cache_snapshot(cache_words);
  std::vector<SqOverlayByte> cache_overlay;
  for (const auto &word : cache_words)
    for (unsigned lane = 0; lane < word.bytes; ++lane)
    {
      uint8_t *host = guest_to_host(word.addr + lane);
      Assert(host != NULL, "checkpoint: dirty cache address has no RAM backing");
      cache_overlay.push_back({host, *host});
      *host = uint8_t(word.data >> (lane * 8));
    }

  SqOverlayByte sq_overlay[32 * sizeof(word_t)];
  size_t sq_count = 0;
  bool ready = overlay_committed_sq(sq_overlay, &sq_count, skip_mmio);
  if (ready)
  {
    if (axi_count > 0)
      Log("checkpoint: overlaid %zu pending AXI bytes into memory image", axi_count);
    if (!cache_overlay.empty())
      Log("checkpoint: overlaid %zu dirty cache bytes into memory image", cache_overlay.size());
    if (sq_count > 0)
      Log("checkpoint: overlaid %zu committed SQ bytes into memory image", sq_count);
    consume();
  }
  restore_sq_overlay(sq_overlay, sq_count);
  restore_sq_overlay(cache_overlay.data(), cache_overlay.size());
  restore_sq_overlay(axi_overlay, axi_count);
  return ready;
}

bool cpu_read_memory_snapshot(paddr_t addr, void *data, size_t bytes)
{
  if (bytes == 0)
    return true;
  if (bytes - 1 > std::numeric_limits<paddr_t>::max() - addr)
    return false;
  uint8_t *first = guest_to_host(addr);
  uint8_t *last = guest_to_host(addr + bytes - 1);
  if (first == NULL || last == NULL || uintptr_t(last) - uintptr_t(first) != bytes - 1)
    return false;
  // MMIO has no RAM bytes to copy. A checkpoint still waits for these stores
  // to drain so its device state is consistent, but a signature ignores them.
  return checkpoint_with_memory_image([=]() { memcpy(data, first, bytes); }, true);
}
