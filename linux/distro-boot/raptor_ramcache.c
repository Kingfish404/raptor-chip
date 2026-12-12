#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

enum {
  DefaultTotalMb = 512,
  DefaultPinMb = 64,
  MaxPinFileBytes = 16 * 1024 * 1024,
  MaxWarmFileBytes = 64 * 1024 * 1024,
  ReadChunkBytes = 128 * 1024,
  PaceBytes = 256 * 1024,
  PaceStats = 16,
  DefaultPinPaceMs = 4,
  DefaultWarmPaceMs = 25,
  BackoffSleepUs = 200000,
  MaxBackoffSteps = 10,
  SeenSlots = 32768,
  MaxStatEntries = 12288,
  MaxWalkDepth = 6
};

struct seen_key {
  uint64_t dev;
  uint64_t ino;
  bool used;
};

static struct seen_key seen_table[SeenSlots];
static uint8_t io_buf[ReadChunkBytes];
static uint64_t max_total_bytes;
static uint64_t max_pin_bytes;
static uint64_t pinned_bytes;
static uint64_t warmed_bytes;
static uint64_t files_pinned;
static uint64_t files_warmed;
static uint64_t dentries_stat;
static uint64_t backoffs;
static uint64_t since_yield_bytes;
static uint64_t since_yield_stats;
static uint64_t start_time_ms;
static uint64_t last_status_bytes;
static uint64_t last_status_dentries;
static uint64_t pin_pace_us = DefaultPinPaceMs * 1000ULL;
static uint64_t warm_pace_us = DefaultWarmPaceMs * 1000ULL;
static unsigned max_load_x100 = 100;
static bool load_backoff_enabled = true;
static bool in_warming_phase = false;

static bool system_busy_for_warming(void)
{
  if (!in_warming_phase || !load_backoff_enabled)
    return false;
  FILE *fp = fopen("/proc/loadavg", "r");
  if (!fp)
    return false;
  char line[128];
  bool busy = false;
  if (fgets(line, sizeof(line), fp)) {
    unsigned ld_int = 0, ld_frac = 0, running = 0, total = 0;
    double l5 = 0.0, l15 = 0.0;
    if (sscanf(line, "%u.%u %lf %lf %u/%u", &ld_int, &ld_frac, &l5, &l15,
               &running, &total) == 6) {
      unsigned ld_x100 = ld_int * 100U + ld_frac;
      if (running > 1U || (max_load_x100 > 0U && ld_x100 > max_load_x100))
        busy = true;
    }
  }
  fclose(fp);
  return busy;
}

static void maybe_backoff_cpu(void)
{
  for (int step = 0; step < MaxBackoffSteps && system_busy_for_warming(); step++) {
    backoffs++;
    usleep(BackoffSleepUs);
  }
}

static void pace_io(uint64_t bytes)
{
  since_yield_bytes += bytes;
  if (since_yield_bytes >= PaceBytes) {
    since_yield_bytes = 0;
    uint64_t delay_us = in_warming_phase ? warm_pace_us : pin_pace_us;
    if (delay_us > 0)
      usleep((useconds_t)delay_us);
    maybe_backoff_cpu();
  }
}

static void pace_stat(void)
{
  since_yield_stats++;
  if (since_yield_stats >= PaceStats) {
    since_yield_stats = 0;
    uint64_t delay_us = in_warming_phase ? warm_pace_us : pin_pace_us;
    if (delay_us > 0)
      usleep((useconds_t)delay_us);
    maybe_backoff_cpu();
  }
}

static uint64_t monotonic_ms(void)
{
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static bool mark_seen(dev_t dev, ino_t ino)
{
  uint64_t h = ((uint64_t)dev * 11400714819323198485ULL) ^
               ((uint64_t)ino * 14029467366897019727ULL);
  size_t idx = (size_t)(h >> 49) & (SeenSlots - 1);
  for (size_t probe = 0; probe < SeenSlots; probe++) {
    struct seen_key *slot = &seen_table[(idx + probe) & (SeenSlots - 1)];
    if (!slot->used) {
      slot->dev = (uint64_t)dev;
      slot->ino = (uint64_t)ino;
      slot->used = true;
      return true;
    }
    if (slot->dev == (uint64_t)dev && slot->ino == (uint64_t)ino)
      return false;
  }
  return false;
}

static uint64_t read_mem_total_bytes(void)
{
  FILE *fp = fopen("/proc/meminfo", "r");
  if (!fp)
    return 0;
  char line[128];
  uint64_t kb = 0;
  while (fgets(line, sizeof(line), fp)) {
    unsigned long long val = 0;
    if (sscanf(line, "MemTotal: %llu kB", &val) == 1) {
      kb = (uint64_t)val;
      break;
    }
  }
  fclose(fp);
  return kb * 1024ULL;
}

static void write_status(const char *state, uint64_t start_ms)
{
  const char *tmp = "/run/raptor-ramcache.status.tmp";
  const char *dst = "/run/raptor-ramcache.status";
  FILE *fp = fopen(tmp, "w");
  if (!fp)
    return;
  uint64_t elapsed = monotonic_ms() - start_ms;
  fprintf(fp,
          "state=%s\npinned_bytes=%llu\nwarmed_bytes=%llu\n"
          "total_cached_bytes=%llu\nbudget_bytes=%llu\npin_budget_bytes=%llu\n"
          "files_pinned=%llu\nfiles_warmed=%llu\ndentries_stat=%llu\n"
          "backoffs=%llu\nelapsed_ms=%llu\n",
          state, (unsigned long long)pinned_bytes,
          (unsigned long long)warmed_bytes,
          (unsigned long long)(pinned_bytes + warmed_bytes),
          (unsigned long long)max_total_bytes,
          (unsigned long long)max_pin_bytes,
          (unsigned long long)files_pinned,
          (unsigned long long)files_warmed,
          (unsigned long long)dentries_stat,
          (unsigned long long)backoffs,
          (unsigned long long)elapsed);
  fclose(fp);
  rename(tmp, dst);
}

static bool has_suffix(const char *name, const char *sfx)
{
  size_t nlen = strlen(name);
  size_t slen = strlen(sfx);
  return nlen >= slen && strcmp(name + nlen - slen, sfx) == 0;
}

static void pin_file(const char *path)
{
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0)
    return;
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 ||
      st.st_size > MaxPinFileBytes) {
    close(fd);
    return;
  }
  uint64_t sz = (uint64_t)st.st_size;
  if (pinned_bytes + sz > max_pin_bytes || !mark_seen(st.st_dev, st.st_ino)) {
    close(fd);
    return;
  }
  (void)posix_fadvise(fd, 0, 0, POSIX_FADV_SEQUENTIAL);
  (void)posix_fadvise(fd, 0, 0, POSIX_FADV_WILLNEED);
  for (;;) {
    ssize_t n = read(fd, io_buf, sizeof(io_buf));
    if (n <= 0)
      break;
    pace_io((uint64_t)n);
  }
  void *map = mmap(NULL, (size_t)sz, PROT_READ, MAP_SHARED, fd, 0);
  close(fd);
  if (map == MAP_FAILED)
    return;
  if (mlock(map, (size_t)sz) == 0) {
    pinned_bytes += sz;
    files_pinned++;
  } else {
    munmap(map, (size_t)sz);
  }
}

static void warm_fd_data(int fd, const struct stat *st)
{
  uint64_t sz = (uint64_t)st->st_size;
  if (sz == 0 || sz > MaxWarmFileBytes)
    return;
  if (pinned_bytes + warmed_bytes + sz > max_total_bytes)
    return;
  if (!mark_seen(st->st_dev, st->st_ino))
    return;
  (void)posix_fadvise(fd, 0, 0, POSIX_FADV_SEQUENTIAL);
  (void)posix_fadvise(fd, 0, 0, POSIX_FADV_WILLNEED);
  uint64_t total_read = 0;
  for (;;) {
    ssize_t n = read(fd, io_buf, sizeof(io_buf));
    if (n <= 0)
      break;
    total_read += (uint64_t)n;
    pace_io((uint64_t)n);
  }
  warmed_bytes += total_read;
  files_warmed++;
}

static void pin_dir_flat(const char *dirpath, const char * const *prefixes)
{
  DIR *dir = opendir(dirpath);
  if (!dir)
    return;
  int dfd = dirfd(dir);
  struct dirent *de;
  while ((de = readdir(dir)) != NULL) {
    if (de->d_name[0] == '.')
      continue;
    if (has_suffix(de->d_name, ".a"))
      continue;
    if (prefixes) {
      bool match = false;
      for (size_t i = 0; prefixes[i]; i++) {
        if (strncmp(de->d_name, prefixes[i], strlen(prefixes[i])) == 0) {
          match = true;
          break;
        }
      }
      if (!match)
        continue;
    }
    char full[1024];
    int n = snprintf(full, sizeof(full), "%s/%s", dirpath, de->d_name);
    if (n <= 0 || (size_t)n >= sizeof(full))
      continue;
    struct stat st;
    if (fstatat(dfd, de->d_name, &st, 0) == 0 && S_ISREG(st.st_mode))
      pin_file(full);
  }
  closedir(dir);
}

static void maybe_refresh_status(const char *state)
{
  uint64_t total = pinned_bytes + warmed_bytes;
  if (total - last_status_bytes >= 32ULL * 1024ULL * 1024ULL ||
      dentries_stat - last_status_dentries >= 2048ULL) {
    last_status_bytes = total;
    last_status_dentries = dentries_stat;
    write_status(state, start_time_ms);
  }
}

static void walk_warm_dir(const char *dirpath, int depth, bool skip_root_link)
{
  if (depth > MaxWalkDepth)
    return;
  if (pinned_bytes + warmed_bytes >= max_total_bytes &&
      dentries_stat >= MaxStatEntries)
    return;
  if (depth == 0 && skip_root_link) {
    struct stat root_st;
    if (lstat(dirpath, &root_st) != 0 || S_ISLNK(root_st.st_mode))
      return;
  }
  DIR *dir = opendir(dirpath);
  if (!dir)
    return;
  int dfd = dirfd(dir);
  struct dirent *de;
  while ((de = readdir(dir)) != NULL) {
    if (pinned_bytes + warmed_bytes >= max_total_bytes &&
        dentries_stat >= MaxStatEntries)
      break;
    if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0)
      continue;
    struct stat st;
    if (fstatat(dfd, de->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0)
      continue;
    dentries_stat++;
    pace_stat();
    maybe_refresh_status("warming");
    if (S_ISDIR(st.st_mode)) {
      char child[1024];
      int n = snprintf(child, sizeof(child), "%s/%s", dirpath, de->d_name);
      if (n > 0 && (size_t)n < sizeof(child))
        walk_warm_dir(child, depth + 1, false);
      continue;
    }
    if (!S_ISREG(st.st_mode) || has_suffix(de->d_name, ".a"))
      continue;
    if (pinned_bytes + warmed_bytes >= max_total_bytes)
      continue;
    int fd = openat(dfd, de->d_name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd >= 0) {
      warm_fd_data(fd, &st);
      close(fd);
      maybe_refresh_status("warming");
    }
  }
  closedir(dir);
}

static const char * const exact_pin_files[] = {
  "/etc/ld.so.cache", "/etc/passwd", "/etc/group", "/etc/shadow",
  "/etc/nsswitch.conf", "/etc/hosts", "/etc/resolv.conf", "/etc/os-release",
  "/usr/lib/os-release", "/etc/login.defs", "/etc/profile", "/etc/bash.bashrc",
  "/usr/sbin/sshd", "/usr/lib/openssh/sshd-session",
  "/usr/lib/openssh/sftp-server", "/usr/libexec/sshd-session",
  "/bin/sh", "/bin/bash", "/bin/dash", "/bin/busybox", "/usr/bin/bash",
  "/usr/bin/dash", "/usr/bin/login", "/usr/bin/env", "/usr/bin/id",
  "/usr/bin/uname", "/usr/bin/ls", "/usr/bin/cat", "/usr/bin/grep",
  "/usr/bin/which", "/usr/bin/dpkg", "/usr/bin/apt-cache", "/usr/bin/apt-get",
  "/usr/lib/cargo/bin/coreutils", "/usr/bin/coreutils", "/usr/bin/sed",
  "/usr/bin/awk", "/usr/bin/gawk", "/usr/bin/mawk", "/usr/bin/cut",
  "/usr/bin/tr", "/usr/bin/head", "/usr/bin/tail", "/usr/bin/wc",
  "/usr/bin/sort", "/usr/bin/find", "/usr/bin/xargs", "/usr/bin/ps",
  "/usr/bin/vmstat", "/sbin/apk", NULL
};

static const char * const pin_full_dirs[] = {
  "/etc/pam.d", "/etc/ssh", "/etc/ssh/sshd_config.d", "/etc/profile.d",
  "/etc/update-motd.d", "/etc/apt", "/etc/apt/apt.conf.d",
  "/usr/lib/riscv64-linux-gnu/security", "/lib/security", NULL
};

static const char * const hot_lib_prefixes[] = {
  "ld-linux", "ld-musl", "libc.so", "libm.so", "libcrypto.so", "libssl.so",
  "libz.so", "libzstd.so", "liblzma.so", "liblz4.so", "libbz2.so", "libpam",
  "libsystemd", "libcap", "libaudit", "libselinux", "libpcre2", "libtinfo",
  "libncurses", "libreadline", "libgcc_s", "libstdc++", "libapt-pkg",
  "libacl", "libattr", "libcrypt", "libblkid", "libmount", "libnss_", NULL
};

static const char * const lib_search_dirs[] = {
  "/lib", "/usr/lib", "/usr/lib/riscv64-linux-gnu", NULL
};

static const char * const warm_tree_dirs[] = {
  "/etc", "/var/lib/dpkg", "/var/cache/apt", "/lib/apk",
  "/usr/lib/apt", "/usr/lib/openssh", "/usr/lib/systemd",
  "/usr/sbin", "/usr/bin", "/usr/lib/riscv64-linux-gnu", "/lib",
  "/opt/raptor", "/usr/lib/python3.14", "/usr/lib/python3",
  "/var/lib/apt/lists", NULL
};

int main(int argc, char **argv)
{
  uint64_t total_mb = DefaultTotalMb;
  uint64_t pin_mb = DefaultPinMb;
  bool oneshot = false;
  const char * custom_root = NULL;

  const char *env_mb = getenv("RAPTOR_RAMCACHE_MB");
  if (env_mb && *env_mb)
    total_mb = strtoull(env_mb, NULL, 10);
  const char *env_pin = getenv("RAPTOR_RAMCACHE_PIN_MB");
  if (env_pin && *env_pin)
    pin_mb = strtoull(env_pin, NULL, 10);
  const char *env_pace = getenv("RAPTOR_RAMCACHE_PACE_MS");
  if (env_pace && *env_pace)
    warm_pace_us = strtoull(env_pace, NULL, 10) * 1000ULL;
  const char *env_load = getenv("RAPTOR_RAMCACHE_MAX_LOAD");
  if (env_load && *env_load) {
    unsigned ld_i = 0, ld_f = 0;
    if (sscanf(env_load, "%u.%u", &ld_i, &ld_f) == 2)
      max_load_x100 = ld_i * 100U + (ld_f < 10U ? ld_f * 10U : ld_f);
    else if (sscanf(env_load, "%u", &ld_i) == 1)
      max_load_x100 = ld_i * 100U;
    if (max_load_x100 == 0U)
      load_backoff_enabled = false;
  }

  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--oneshot") == 0) {
      oneshot = true;
    } else if (strcmp(argv[i], "--total-mb") == 0 && i + 1 < argc) {
      total_mb = strtoull(argv[++i], NULL, 10);
    } else if (strcmp(argv[i], "--pin-mb") == 0 && i + 1 < argc) {
      pin_mb = strtoull(argv[++i], NULL, 10);
    } else if (strcmp(argv[i], "--pace-ms") == 0 && i + 1 < argc) {
      warm_pace_us = strtoull(argv[++i], NULL, 10) * 1000ULL;
    } else if (strcmp(argv[i], "--no-load-backoff") == 0) {
      load_backoff_enabled = false;
    } else if (strcmp(argv[i], "--root") == 0 && i + 1 < argc) {
      custom_root = argv[++i];
    }
  }
  if (custom_root) {
    pin_pace_us = 0;
    if (!env_pace)
      warm_pace_us = 0;
    load_backoff_enabled = false;
  }

  uint64_t mem_total = read_mem_total_bytes();
  if (mem_total > 0 && mem_total < 256ULL * 1024 * 1024 && !custom_root)
    return 0;
  max_total_bytes = total_mb * 1024ULL * 1024ULL;
  if (mem_total > 0 && max_total_bytes > (mem_total * 2ULL) / 5ULL)
    max_total_bytes = (mem_total * 2ULL) / 5ULL;
  max_pin_bytes = pin_mb * 1024ULL * 1024ULL;
  if (max_pin_bytes > max_total_bytes / 4ULL)
    max_pin_bytes = max_total_bytes / 4ULL;

  struct rlimit rl = { RLIM_INFINITY, RLIM_INFINITY };
  (void)setrlimit(RLIMIT_MEMLOCK, &rl);
  signal(SIGHUP, SIG_IGN);

  uint64_t t0 = monotonic_ms();
  start_time_ms = t0;
  if (custom_root) {
    walk_warm_dir(custom_root, 0, false);
    return 0;
  }

  write_status("pinning", t0);
  for (size_t i = 0; exact_pin_files[i]; i++)
    pin_file(exact_pin_files[i]);
  for (size_t i = 0; pin_full_dirs[i]; i++)
    pin_dir_flat(pin_full_dirs[i], NULL);
  for (size_t i = 0; lib_search_dirs[i]; i++)
    pin_dir_flat(lib_search_dirs[i], hot_lib_prefixes);

  (void)setpriority(PRIO_PROCESS, 0, 19);
  in_warming_phase = true;
  write_status("warming", t0);
  for (size_t i = 0; warm_tree_dirs[i]; i++)
    walk_warm_dir(warm_tree_dirs[i], 0, true);
  in_warming_phase = false;

  write_status("ready", t0);
  if (oneshot)
    return 0;
  for (;;)
    pause();
  return 0;
}
