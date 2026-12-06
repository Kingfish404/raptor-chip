/*
 * Raptor Rich-OS System, Memory, Storage/VFS, Network & Kernel IPC Benchmark.
 * Zero external dependencies: builds as static RV64 Linux ELF or native host.
 * Emits raw metrics alongside frequency-normalized metrics (per GHz & cycles)
 * so low-clock FPGA prototypes compare fairly against high-clock ASIC SoCs.
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define RSYSIO_MAGIC 0x5253494fu
#define OP_TCP_TX    1u
#define OP_TCP_RX    2u
#define OP_TCP_RR    3u
#define OP_QUIT      9u

typedef struct {
    uint32_t magic;
    uint32_t op;
    uint64_t param1;
    uint64_t param2;
} net_req_t;

typedef struct {
    double clock_mhz;
    double link_mbps;
    const char *io_dir;
    const char *io_label;
    const char *net_host;
    const char *net_label;
    const char *suite;
    int port;
    int mem_mb;
    int io_mb;
    int io_fsync;
    int net_mb;
    int rr_iters;
    int udp_pkts;
    int server_mode;
} cfg_t;

typedef struct {
    double sum_log;
    int count;
} geo_t;

static volatile uint64_t g_sink = 0;

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *s = x;
    return x;
}

static void geo_add(geo_t *g, double ratio) {
    if (g && ratio > 0.0) {
        g->sum_log += log(ratio);
        g->count++;
    }
}

static double geo_value(const geo_t *g) {
    return (g->count > 0) ? exp(g->sum_log / (double)g->count) : 0.0;
}

static int write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t w = write(fd, p, len);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += (size_t)w;
        len -= (size_t)w;
    }
    return 0;
}

static int read_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t r = read(fd, p, len);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == 0) return -1;
        p += (size_t)r;
        len -= (size_t)r;
    }
    return 0;
}

static void emit_bw(const cfg_t *c, const char *subsys, const char *name,
                    const char *tag, double mbytes, double sec,
                    double ref_mbs_per_ghz, geo_t *geo, uint64_t cksum) {
    double ghz = c->clock_mhz / 1000.0;
    double mbs = (sec > 0.0) ? (mbytes / sec) : 0.0;
    double per_ghz = (ghz > 0.0) ? (mbs / ghz) : 0.0;
    double bpc = (ghz > 0.0) ? ((mbs * 1.048576) / (ghz * 1000.0)) : 0.0;
    double cpb = (bpc > 0.0) ? (1.0 / bpc) : 0.0;
    double idx = (ref_mbs_per_ghz > 0.0) ? (100.0 * per_ghz / ref_mbs_per_ghz) : 0.0;
    geo_add(geo, idx);
    printf("RSYSIO_RESULT subsys=%s name=%s tag=%s kind=bw unit=MiB/s "
           "value=%.3f per_ghz=%.3f per_ghz_unit=MiB/s/GHz "
           "bytes_per_cycle=%.4f cycles_per_op=%.3f norm_index=%.2f "
           "seconds=%.4f checksum=0x%016llx\n",
           subsys, name, tag, mbs, per_ghz, bpc, cpb, idx, sec,
           (unsigned long long)cksum);
}

static void emit_net_bw(const cfg_t *c, const char *name, const char *tag,
                        double bytes, double sec, double ref_mbps_per_ghz,
                        geo_t *geo, uint64_t cksum) {
    double ghz = c->clock_mhz / 1000.0;
    double mbps = (sec > 0.0) ? ((bytes * 8.0) / (sec * 1e6)) : 0.0;
    double per_ghz = (ghz > 0.0) ? (mbps / ghz) : 0.0;
    double cpb = (bytes > 0.0 && c->clock_mhz > 0.0)
                     ? ((sec * c->clock_mhz * 1e6) / bytes)
                     : 0.0;
    double link_pct = (c->link_mbps > 0.0) ? (100.0 * mbps / c->link_mbps) : 0.0;
    double idx = (ref_mbps_per_ghz > 0.0) ? (100.0 * per_ghz / ref_mbps_per_ghz) : 0.0;
    geo_add(geo, idx);
    printf("RSYSIO_RESULT subsys=net name=%s tag=%s kind=net_bw unit=Mbps "
           "value=%.3f per_ghz=%.3f per_ghz_unit=Mbps/GHz "
           "cycles_per_op=%.3f link_util_pct=%.2f norm_index=%.2f "
           "seconds=%.4f checksum=0x%016llx\n",
           name, tag, mbps, per_ghz, cpb, link_pct, idx, sec,
           (unsigned long long)cksum);
}

static void emit_rate(const cfg_t *c, const char *subsys, const char *name,
                      const char *tag, const char *unit, double ops,
                      double sec, double ref_kops_per_ghz, geo_t *geo,
                      uint64_t cksum) {
    double ghz = c->clock_mhz / 1000.0;
    double rate = (sec > 0.0) ? (ops / sec) : 0.0;
    double kops = (ghz > 0.0) ? ((rate / 1000.0) / ghz) : 0.0;
    double us_op = (ops > 0.0) ? ((sec * 1e6) / ops) : 0.0;
    double cyc_op = (ops > 0.0 && c->clock_mhz > 0.0)
                        ? ((sec * c->clock_mhz * 1e6) / ops)
                        : 0.0;
    double idx = (ref_kops_per_ghz > 0.0) ? (100.0 * kops / ref_kops_per_ghz) : 0.0;
    geo_add(geo, idx);
    printf("RSYSIO_RESULT subsys=%s name=%s tag=%s kind=rate unit=%s "
           "value=%.2f per_ghz=%.3f per_ghz_unit=k%s/GHz "
           "latency_us=%.4f cycles_per_op=%.2f norm_index=%.2f "
           "seconds=%.4f checksum=0x%016llx\n",
           subsys, name, tag, unit, rate, kops, unit, us_op, cyc_op, idx, sec,
           (unsigned long long)cksum);
}

static void emit_lat(const cfg_t *c, const char *subsys, const char *name,
                     const char *tag, double ops, double sec,
                     double ref_cycles, geo_t *geo, uint64_t cksum) {
    double ns_op = (ops > 0.0) ? ((sec * 1e9) / ops) : 0.0;
    double cyc_op = (ops > 0.0 && c->clock_mhz > 0.0)
                        ? ((sec * c->clock_mhz * 1e6) / ops)
                        : 0.0;
    double idx = (ref_cycles > 0.0 && cyc_op > 0.0)
                     ? (100.0 * ref_cycles / cyc_op)
                     : 0.0;
    geo_add(geo, idx);
    printf("RSYSIO_RESULT subsys=%s name=%s tag=%s kind=lat unit=ns "
           "value=%.3f per_ghz=%.2f per_ghz_unit=cycles/op "
           "cycles_per_op=%.2f norm_index=%.2f seconds=%.4f "
           "checksum=0x%016llx\n",
           subsys, name, tag, ns_op, cyc_op, cyc_op, idx, sec,
           (unsigned long long)cksum);
}

/* ==========================================================================
 * 1. Memory Subsystem: STREAM (Copy/Scale/Add/Triad) + Pointer-Chase Latency
 * ========================================================================== */

static void run_pointer_chase(const cfg_t *c, const char *name, size_t bytes,
                              size_t steps, double ref_cyc, geo_t *geo) {
    const size_t stride = 64;
    size_t n = bytes / stride;
    if (n < 64) n = 64;
    uint32_t *ring = NULL;
    if (posix_memalign((void **)&ring, 64, n * stride) != 0) {
        fprintf(stderr, "alloc failed for %s\n", name);
        return;
    }
    size_t *perm = (size_t *)malloc(n * sizeof(size_t));
    if (!perm) {
        free(ring);
        return;
    }
    for (size_t i = 0; i < n; i++) perm[i] = i;
    uint64_t rng = 0x9e3779b97f4a7c15ULL ^ (uint64_t)bytes;
    for (size_t i = n - 1; i > 0; i--) {
        size_t j = (size_t)(xorshift64(&rng) % (i + 1));
        size_t tmp = perm[i];
        perm[i] = perm[j];
        perm[j] = tmp;
    }
    size_t u32_per_line = stride / sizeof(uint32_t);
    for (size_t i = 0; i < n; i++) {
        ring[perm[i] * u32_per_line] = (uint32_t)(perm[(i + 1) % n] * u32_per_line);
    }
    free(perm);

    uint32_t idx = 0;
    for (size_t i = 0; i < n; i++) idx = ring[idx];
    double t0 = now_sec();
    for (size_t i = 0; i < steps; i++) idx = ring[idx];
    double dt = now_sec() - t0;
    g_sink ^= idx;
    emit_lat(c, "mem", name, "ram", (double)steps, dt, ref_cyc, geo, idx);
    free(ring);
}

static void run_mem_suite(const cfg_t *c, geo_t *geo) {
    size_t total_bytes = (size_t)c->mem_mb * 1024ULL * 1024ULL;
    size_t n = ((total_bytes / (3 * sizeof(double))) / 8) * 8;
    if (n < 4096) n = 4096;

    double *a = NULL, *b = NULL, *d = NULL;
    if (posix_memalign((void **)&a, 64, n * sizeof(double)) != 0 ||
        posix_memalign((void **)&b, 64, n * sizeof(double)) != 0 ||
        posix_memalign((void **)&d, 64, n * sizeof(double)) != 0) {
        fprintf(stderr, "STREAM alloc failed (%d MiB)\n", c->mem_mb);
        free(a);
        free(b);
        free(d);
        return;
    }
    for (size_t i = 0; i < n; i++) {
        a[i] = 1.0;
        b[i] = 2.0;
        d[i] = 0.0;
    }
    const double scalar = 3.0;
    const int reps = (c->clock_mhz <= 150.0) ? 4 : 16;
    double mb2 = (2.0 * (double)n * (double)sizeof(double) * reps) / (1024.0 * 1024.0);
    double mb3 = (3.0 * (double)n * (double)sizeof(double) * reps) / (1024.0 * 1024.0);

    double t0 = now_sec();
    for (int r = 0; r < reps; r++) {
        for (size_t i = 0; i < n; i++) d[i] = a[i];
        g_sink ^= (uint64_t)(d[r % n]);
    }
    emit_bw(c, "mem", "stream_copy", "dram", mb2, now_sec() - t0, 1024.0, geo,
            (uint64_t)(d[0] * 1000.0));

    t0 = now_sec();
    for (int r = 0; r < reps; r++) {
        for (size_t i = 0; i < n; i++) b[i] = scalar * d[i];
        g_sink ^= (uint64_t)(b[r % n]);
    }
    emit_bw(c, "mem", "stream_scale", "dram", mb2, now_sec() - t0, 1024.0, geo,
            (uint64_t)(b[0] * 1000.0));

    t0 = now_sec();
    for (int r = 0; r < reps; r++) {
        for (size_t i = 0; i < n; i++) d[i] = a[i] + b[i];
        g_sink ^= (uint64_t)(d[r % n]);
    }
    emit_bw(c, "mem", "stream_add", "dram", mb3, now_sec() - t0, 1024.0, geo,
            (uint64_t)(d[0] * 1000.0));

    t0 = now_sec();
    for (int r = 0; r < reps; r++) {
        for (size_t i = 0; i < n; i++) a[i] = b[i] + scalar * d[i];
        g_sink ^= (uint64_t)(a[r % n]);
    }
    emit_bw(c, "mem", "stream_triad", "dram", mb3, now_sec() - t0, 1024.0, geo,
            (uint64_t)(a[0] * 1000.0));

    free(a);
    free(b);
    free(d);

    size_t fast_steps = (c->clock_mhz <= 150.0) ? 4000000ULL : 40000000ULL;
    size_t dram_steps = (c->clock_mhz <= 150.0) ? 1000000ULL : 10000000ULL;
    run_pointer_chase(c, "lat_l1_16k", 16 * 1024, fast_steps, 4.0, geo);
    run_pointer_chase(c, "lat_l2_192k", 192 * 1024, fast_steps / 2, 16.0, geo);
    run_pointer_chase(c, "lat_dram_16m", (size_t)c->mem_mb * 1024ULL * 1024ULL,
                      dram_steps, 100.0, geo);
}

/* ==========================================================================
 * 2. File & Storage I/O: Sequential, Random 4K IOPS, VFS Metadata
 * ========================================================================== */

static void run_io_suite(const cfg_t *c, geo_t *geo) {
    char workdir[512], fpath[576], mpath[576];
    snprintf(workdir, sizeof(workdir), "%s/rsysio-%d", c->io_dir, (int)getpid());
    if (mkdir(workdir, 0755) != 0 && errno != EEXIST) {
        fprintf(stderr, "mkdir %s failed: %s\n", workdir, strerror(errno));
        return;
    }
    snprintf(fpath, sizeof(fpath), "%s/io_blob.bin", workdir);

    const size_t blk = 64 * 1024;
    size_t nblks = ((size_t)c->io_mb * 1024ULL * 1024ULL) / blk;
    if (nblks < 16) nblks = 16;
    size_t total = nblks * blk;

    uint8_t *buf = NULL;
    if (posix_memalign((void **)&buf, 4096, blk) != 0) {
        rmdir(workdir);
        return;
    }
    for (size_t i = 0; i < blk; i++) buf[i] = (uint8_t)((i * 131u + 7u) & 0xffu);

    int fd = open(fpath, O_CREAT | O_RDWR | O_TRUNC, 0644);
    if (fd < 0) {
        fprintf(stderr, "open %s failed: %s\n", fpath, strerror(errno));
        free(buf);
        rmdir(workdir);
        return;
    }

    double t0 = now_sec();
    for (size_t i = 0; i < nblks; i++) {
        buf[0] = (uint8_t)(i & 0xffu);
        if (write_all(fd, buf, blk) != 0) break;
    }
    if (c->io_fsync) fsync(fd);
    emit_bw(c, "io", "seq_write_64k", c->io_label,
            (double)total / (1024.0 * 1024.0), now_sec() - t0, 512.0, geo, nblks);

    lseek(fd, 0, SEEK_SET);
    uint64_t sum = 0;
    t0 = now_sec();
    for (size_t i = 0; i < nblks; i++) {
        if (read_all(fd, buf, blk) != 0) break;
        sum += buf[0] + buf[blk - 1];
    }
    emit_bw(c, "io", "seq_read_64k", c->io_label,
            (double)total / (1024.0 * 1024.0), now_sec() - t0, 1024.0, geo, sum);

    size_t pages = total / 4096;
    size_t rand_ops = (c->clock_mhz <= 150.0) ? 16000 : 120000;
    uint64_t rng = 0x123456789abcdef0ULL;
    sum = 0;
    t0 = now_sec();
    for (size_t i = 0; i < rand_ops; i++) {
        off_t off = (off_t)((xorshift64(&rng) % pages) * 4096ULL);
        if (pread(fd, buf, 4096, off) != 4096) break;
        sum += buf[0];
    }
    emit_rate(c, "io", "rand_read_4k", c->io_label, "IOPS", (double)rand_ops,
              now_sec() - t0, 100.0, geo, sum);

    rng = 0xfeedfacecafebeefULL;
    t0 = now_sec();
    for (size_t i = 0; i < rand_ops; i++) {
        off_t off = (off_t)((xorshift64(&rng) % pages) * 4096ULL);
        buf[0] = (uint8_t)(i & 0xffu);
        if (pwrite(fd, buf, 4096, off) != 4096) break;
    }
    if (c->io_fsync) fsync(fd);
    emit_rate(c, "io", "rand_write_4k", c->io_label, "IOPS", (double)rand_ops,
              now_sec() - t0, 80.0, geo, rand_ops);

    close(fd);
    unlink(fpath);
    free(buf);

    int meta_n = (c->clock_mhz <= 150.0) ? 1000 : 10000;
    uint64_t msum = 0;
    char payload[64];
    memset(payload, 'R', sizeof(payload));
    t0 = now_sec();
    for (int i = 0; i < meta_n; i++) {
        struct stat st;
        snprintf(mpath, sizeof(mpath), "%s/m_%d", workdir, i);
        int mfd = open(mpath, O_CREAT | O_WRONLY | O_TRUNC, 0644);
        if (mfd >= 0) {
            if (write(mfd, payload, sizeof(payload)) < 0) msum ^= 1;
            close(mfd);
        }
        if (stat(mpath, &st) == 0) msum += (uint64_t)st.st_size;
        unlink(mpath);
    }
    emit_rate(c, "io", "vfs_create_stat_unlink", c->io_label, "ops/s",
              (double)meta_n, now_sec() - t0, 10.0, geo, msum);

    rmdir(workdir);
}

/* ==========================================================================
 * 3. Network Stack: TCP TX/RX, TCP RR Latency, UDP PPS (Loopback or NIC)
 * ========================================================================== */

typedef struct {
    int port;
    int oneshot;
    volatile int ready;
    volatile int stop;
} srv_arg_t;

static int bind_inet_socket(int type, int port, int rcv_timeout_us) {
    int s = socket(AF_INET, type, 0);
    if (s < 0) return -1;
    int yes = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct timeval tv = {0, rcv_timeout_us};
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);
    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(s);
        return -1;
    }
    return s;
}

static void *udp_sink_thread(void *arg) {
    srv_arg_t *sa = (srv_arg_t *)arg;
    int s = bind_inet_socket(SOCK_DGRAM, sa->port, 200000);
    if (s < 0) return NULL;
    uint8_t pkt[2048];
    while (!sa->stop) {
        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        ssize_t r = recvfrom(s, pkt, sizeof(pkt), 0, (struct sockaddr *)&peer, &plen);
        if (r >= 8 && memcmp(pkt, "RSYSFIN!", 8) == 0) {
            (void)sendto(s, pkt, 8, 0, (struct sockaddr *)&peer, plen);
        }
    }
    close(s);
    return NULL;
}

static void handle_tcp_client(int cfd) {
    int one = 1;
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval ctv = {30, 0};
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &ctv, sizeof(ctv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &ctv, sizeof(ctv));
    uint8_t *buf = (uint8_t *)malloc(65536);
    if (!buf) {
        close(cfd);
        return;
    }
    memset(buf, 0x5a, 65536);
    for (;;) {
        net_req_t req;
        if (read_all(cfd, &req, sizeof(req)) != 0) break;
        if (req.magic != RSYSIO_MAGIC || req.op == OP_QUIT) break;
        if (req.op == OP_TCP_TX) {
            uint64_t rem = req.param1, sum = 0;
            while (rem > 0) {
                size_t chunk = (rem > 65536) ? 65536 : (size_t)rem;
                if (read_all(cfd, buf, chunk) != 0) goto out;
                sum += buf[0] + buf[chunk - 1];
                rem -= chunk;
            }
            if (write_all(cfd, &sum, sizeof(sum)) != 0) goto out;
        } else if (req.op == OP_TCP_RX) {
            uint64_t rem = req.param1;
            while (rem > 0) {
                size_t chunk = (rem > 65536) ? 65536 : (size_t)rem;
                if (write_all(cfd, buf, chunk) != 0) goto out;
                rem -= chunk;
            }
        } else if (req.op == OP_TCP_RR) {
            size_t sz = (req.param1 > 0 && req.param1 <= 4096) ? (size_t)req.param1 : 64;
            for (uint64_t i = 0; i < req.param2; i++) {
                if (read_all(cfd, buf, sz) != 0) goto out;
                buf[0] ^= 0x1u;
                if (write_all(cfd, buf, sz) != 0) goto out;
            }
        }
    }
out:
    free(buf);
    close(cfd);
}

static void *tcp_server_thread(void *arg) {
    srv_arg_t *sa = (srv_arg_t *)arg;
    pthread_t udp_tid;
    pthread_create(&udp_tid, NULL, udp_sink_thread, sa);

    int lfd = bind_inet_socket(SOCK_STREAM, sa->port, 200000);
    if (lfd < 0 || listen(lfd, 8) < 0) {
        perror("bind/listen");
        if (lfd >= 0) close(lfd);
        sa->ready = -1;
        sa->stop = 1;
        pthread_join(udp_tid, NULL);
        return NULL;
    }
    sa->ready = 1;
    while (!sa->stop) {
        int cfd = accept(lfd, NULL, NULL);
        if (cfd < 0) continue;
        handle_tcp_client(cfd);
        if (sa->oneshot) break;
    }
    sa->stop = 1;
    close(lfd);
    pthread_join(udp_tid, NULL);
    return NULL;
}

static int connect_tcp(const char *host, int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, host, &addr.sin_addr) != 1 ||
        connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void run_net_suite(const cfg_t *c, geo_t *geo) {
    srv_arg_t sa = {c->port, 1, 0, 0};
    pthread_t srv_tid;
    int spawned_loopback = (strcmp(c->net_host, "127.0.0.1") == 0);
    if (spawned_loopback) {
        pthread_create(&srv_tid, NULL, tcp_server_thread, &sa);
        for (int i = 0; i < 100 && sa.ready == 0; i++) usleep(10000);
        if (sa.ready != 1) {
            fprintf(stderr, "loopback server start failed\n");
            return;
        }
    }

    int fd = connect_tcp(c->net_host, c->port);
    if (fd < 0) {
        fprintf(stderr, "connect %s:%d failed: %s\n", c->net_host, c->port, strerror(errno));
        if (spawned_loopback) {
            sa.stop = 1;
            pthread_join(srv_tid, NULL);
        }
        return;
    }

    uint8_t *buf = (uint8_t *)malloc(65536);
    for (size_t i = 0; i < 65536; i++) buf[i] = (uint8_t)(i & 0xffu);
    uint64_t total_bytes = (uint64_t)c->net_mb * 1024ULL * 1024ULL;

    /* TCP TX stream */
    net_req_t req = {RSYSIO_MAGIC, OP_TCP_TX, total_bytes, 0};
    double t0 = now_sec();
    write_all(fd, &req, sizeof(req));
    for (uint64_t rem = total_bytes; rem > 0;) {
        size_t chunk = (rem > 65536) ? 65536 : (size_t)rem;
        if (write_all(fd, buf, chunk) != 0) break;
        rem -= chunk;
    }
    uint64_t ack = 0;
    read_all(fd, &ack, sizeof(ack));
    emit_net_bw(c, "tcp_tx_stream", c->net_label, (double)total_bytes,
                now_sec() - t0, 2000.0, geo, ack);

    /* TCP RX stream */
    req.op = OP_TCP_RX;
    req.param1 = total_bytes;
    t0 = now_sec();
    write_all(fd, &req, sizeof(req));
    uint64_t rxsum = 0;
    for (uint64_t rem = total_bytes; rem > 0;) {
        size_t chunk = (rem > 65536) ? 65536 : (size_t)rem;
        if (read_all(fd, buf, chunk) != 0) break;
        rxsum += buf[0] + buf[chunk - 1];
        rem -= chunk;
    }
    emit_net_bw(c, "tcp_rx_stream", c->net_label, (double)total_bytes,
                now_sec() - t0, 2000.0, geo, rxsum);

    /* TCP 64-byte request-response latency */
    req.op = OP_TCP_RR;
    req.param1 = 64;
    req.param2 = (uint64_t)c->rr_iters;
    write_all(fd, &req, sizeof(req));
    uint8_t rr[64];
    memset(rr, 0x3c, sizeof(rr));
    t0 = now_sec();
    for (int i = 0; i < c->rr_iters; i++) {
        write_all(fd, rr, sizeof(rr));
        read_all(fd, rr, sizeof(rr));
    }
    emit_rate(c, "net", "tcp_rr_64b", c->net_label, "trans/s",
              (double)c->rr_iters, now_sec() - t0, 15.0, geo, rr[0]);

    /* UDP 1400-byte packet rate */
    int ufd = socket(AF_INET, SOCK_DGRAM, 0);
    if (ufd >= 0) {
        struct sockaddr_in uaddr;
        memset(&uaddr, 0, sizeof(uaddr));
        uaddr.sin_family = AF_INET;
        uaddr.sin_port = htons((uint16_t)c->port);
        inet_pton(AF_INET, c->net_host, &uaddr.sin_addr);
        uint8_t upkt[1400];
        memset(upkt, 0xa5, sizeof(upkt));
        t0 = now_sec();
        for (int i = 0; i < c->udp_pkts; i++) {
            upkt[0] = (uint8_t)(i & 0xffu);
            (void)sendto(ufd, upkt, sizeof(upkt), 0,
                         (struct sockaddr *)&uaddr, sizeof(uaddr));
        }
        memcpy(upkt, "RSYSFIN!", 8);
        (void)sendto(ufd, upkt, 8, 0, (struct sockaddr *)&uaddr, sizeof(uaddr));
        struct timeval tv = {0, 200000};
        setsockopt(ufd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        (void)recv(ufd, upkt, 8, 0);
        emit_rate(c, "net", "udp_tx_1400b", c->net_label, "pps",
                  (double)c->udp_pkts, now_sec() - t0, 100.0, geo, (uint64_t)c->udp_pkts);
        close(ufd);
    }

    req.op = OP_QUIT;
    write_all(fd, &req, sizeof(req));
    close(fd);
    free(buf);
    if (spawned_loopback) {
        sa.stop = 1;
        pthread_join(srv_tid, NULL);
    }
}

/* ==========================================================================
 * 4. OS Kernel & IPC Primitives (lmbench-style POSIX micro-benchmarks)
 * ========================================================================== */

static void run_ipc_stream_bw(const cfg_t *c, const char *name, int fds[2],
                              uint8_t fill_byte, geo_t *geo) {
    size_t mb = (c->clock_mhz <= 150.0) ? 16 : 256;
    size_t total = mb * 1024ULL * 1024ULL;
    pid_t pid = fork();
    if (pid == 0) {
        close(fds[0]);
        uint8_t *b = (uint8_t *)malloc(65536);
        memset(b, fill_byte, 65536);
        for (size_t rem = total; rem > 0;) {
            size_t ch = (rem > 65536) ? 65536 : rem;
            if (write_all(fds[1], b, ch) != 0) break;
            rem -= ch;
        }
        free(b);
        close(fds[1]);
        _exit(0);
    } else if (pid > 0) {
        close(fds[1]);
        uint8_t *b = (uint8_t *)malloc(65536);
        uint64_t sum = 0;
        double t0 = now_sec();
        for (size_t rem = total; rem > 0;) {
            size_t ch = (rem > 65536) ? 65536 : rem;
            if (read_all(fds[0], b, ch) != 0) break;
            sum += b[0];
            rem -= ch;
        }
        double dt = now_sec() - t0;
        waitpid(pid, NULL, 0);
        free(b);
        close(fds[0]);
        emit_bw(c, "os", name, "ipc", (double)mb, dt, 1024.0, geo, sum);
    } else {
        close(fds[0]);
        close(fds[1]);
    }
}

static void run_os_suite(const cfg_t *c, geo_t *geo) {
    /* Syscall overhead (getpid) */
    size_t sys_n = (c->clock_mhz <= 150.0) ? 200000 : 2000000;
    uint64_t sum = 0;
    double t0 = now_sec();
    for (size_t i = 0; i < sys_n; i++) sum += (uint64_t)getpid();
    emit_lat(c, "os", "syscall_getpid", "kernel", (double)sys_n,
             now_sec() - t0, 500.0, geo, sum);

    /* Pipe 1-byte ping-pong context switch latency */
    int p1[2], p2[2];
    if (pipe(p1) == 0 && pipe(p2) == 0) {
        int iters = (c->clock_mhz <= 150.0) ? 4000 : 40000;
        pid_t pid = fork();
        if (pid == 0) {
            close(p1[1]);
            close(p2[0]);
            char ch = 0;
            for (int i = 0; i < iters; i++) {
                if (read(p1[0], &ch, 1) != 1 || write(p2[1], &ch, 1) != 1) break;
            }
            _exit(0);
        } else if (pid > 0) {
            close(p1[0]);
            close(p2[1]);
            char ch = 'x';
            t0 = now_sec();
            for (int i = 0; i < iters; i++) {
                if (write(p1[1], &ch, 1) != 1 || read(p2[0], &ch, 1) != 1) break;
            }
            double dt = now_sec() - t0;
            waitpid(pid, NULL, 0);
            close(p1[1]);
            close(p2[0]);
            emit_lat(c, "os", "pipe_ctx_switch", "ipc", (double)(iters * 2),
                     dt, 8000.0, geo, (uint64_t)iters);
        }
    }

    /* Pipe & AF_UNIX 64 KiB streaming bandwidth */
    if (pipe(p1) == 0) run_ipc_stream_bw(c, "pipe_bw_64k", p1, 0x33, geo);
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0) {
        run_ipc_stream_bw(c, "unix_sock_bw_64k", sv, 0x77, geo);
    }

    /* Anonymous mmap + 4 KiB zero-fill minor page fault latency */
    int pf_rounds = (c->clock_mhz <= 150.0) ? 8 : 32;
    const size_t pf_pages = 512;
    const size_t pf_bytes = pf_pages * 4096ULL;
    sum = 0;
    t0 = now_sec();
    for (int r = 0; r < pf_rounds; r++) {
        uint8_t *p = (uint8_t *)mmap(NULL, pf_bytes, PROT_READ | PROT_WRITE,
                                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p == MAP_FAILED) break;
        for (size_t i = 0; i < pf_pages; i++) {
            p[i * 4096ULL] = (uint8_t)(i & 0xffu);
            sum += p[i * 4096ULL];
        }
        munmap(p, pf_bytes);
    }
    emit_lat(c, "os", "pagefault_zero_4k", "vm",
             (double)(pf_rounds * (int)pf_pages), now_sec() - t0, 4000.0, geo, sum);

    /* fork() + _exit() + waitpid() process creation latency */
    int fork_n = (c->clock_mhz <= 150.0) ? 200 : 2000;
    t0 = now_sec();
    for (int i = 0; i < fork_n; i++) {
        pid_t pid = fork();
        if (pid == 0) _exit(0);
        if (pid > 0) waitpid(pid, NULL, 0);
    }
    emit_lat(c, "os", "fork_exit", "proc", (double)fork_n, now_sec() - t0,
             150000.0, geo, (uint64_t)fork_n);
}

static void usage(const char *prog) {
    printf("Usage: %s [options]\n"
           "  --clock-mhz F    Core clock in MHz for normalization (default: 50)\n"
           "  --suite S        all|mem|io|net|os (default: all)\n"
           "  --mem-mb N       STREAM working set in MiB (default: 16)\n"
           "  --io-dir DIR     Directory for file/VFS tests (default: /tmp)\n"
           "  --io-label TAG   Label for storage target (default: tmpfs)\n"
           "  --io-mb N        File I/O blob size in MiB (default: 32)\n"
           "  --fsync          Call fsync() after sequential/random writes\n"
           "  --net-host IP    TCP/UDP server IP (default: 127.0.0.1 loopback)\n"
           "  --net-label TAG  Label for network target (default: loopback)\n"
           "  --link-mbps F    Nominal NIC link speed in Mbps (default: 1000)\n"
           "  --port N         TCP/UDP port (default: 5209)\n"
           "  --net-mb N       TCP stream size in MiB (default: 16)\n"
           "  --rr-iters N     TCP ping-pong transactions (default: 1000)\n"
           "  --udp-pkts N     UDP 1400B packet count (default: 4000)\n"
           "  --server         Run persistent TCP+UDP server for physical NIC tests\n",
           prog);
}

int main(int argc, char **argv) {
    cfg_t c = {
        .clock_mhz = 50.0,
        .link_mbps = 1000.0,
        .io_dir = "/tmp",
        .io_label = "tmpfs",
        .net_host = "127.0.0.1",
        .net_label = "loopback",
        .suite = "all",
        .port = 5209,
        .mem_mb = 16,
        .io_mb = 32,
        .net_mb = 16,
        .rr_iters = 1000,
        .udp_pkts = 4000,
    };

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--clock-mhz") == 0 && i + 1 < argc)
            c.clock_mhz = atof(argv[++i]);
        else if (strcmp(argv[i], "--suite") == 0 && i + 1 < argc)
            c.suite = argv[++i];
        else if (strcmp(argv[i], "--mem-mb") == 0 && i + 1 < argc)
            c.mem_mb = atoi(argv[++i]);
        else if (strcmp(argv[i], "--io-dir") == 0 && i + 1 < argc)
            c.io_dir = argv[++i];
        else if (strcmp(argv[i], "--io-label") == 0 && i + 1 < argc)
            c.io_label = argv[++i];
        else if (strcmp(argv[i], "--io-mb") == 0 && i + 1 < argc)
            c.io_mb = atoi(argv[++i]);
        else if (strcmp(argv[i], "--fsync") == 0)
            c.io_fsync = 1;
        else if (strcmp(argv[i], "--net-host") == 0 && i + 1 < argc)
            c.net_host = argv[++i];
        else if (strcmp(argv[i], "--net-label") == 0 && i + 1 < argc)
            c.net_label = argv[++i];
        else if (strcmp(argv[i], "--link-mbps") == 0 && i + 1 < argc)
            c.link_mbps = atof(argv[++i]);
        else if (strcmp(argv[i], "--port") == 0 && i + 1 < argc)
            c.port = atoi(argv[++i]);
        else if (strcmp(argv[i], "--net-mb") == 0 && i + 1 < argc)
            c.net_mb = atoi(argv[++i]);
        else if (strcmp(argv[i], "--rr-iters") == 0 && i + 1 < argc)
            c.rr_iters = atoi(argv[++i]);
        else if (strcmp(argv[i], "--udp-pkts") == 0 && i + 1 < argc)
            c.udp_pkts = atoi(argv[++i]);
        else if (strcmp(argv[i], "--server") == 0)
            c.server_mode = 1;
        else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            usage(argv[0]);
            return 0;
        } else {
            fprintf(stderr, "Unknown argument: %s\n", argv[i]);
            usage(argv[0]);
            return 2;
        }
    }

    if (c.server_mode) {
        srv_arg_t sa = {c.port, 0, 0, 0};
        printf("RSYSIO_SERVER listening port=%d\n", c.port);
        fflush(stdout);
        tcp_server_thread(&sa);
        return 0;
    }

    struct utsname u;
    memset(&u, 0, sizeof(u));
    uname(&u);
    printf("RSYSIO_INFO arch=%s sys=%s release=%s clock_mhz=%.2f link_mbps=%.1f "
           "suite=%s io_label=%s net_label=%s\n",
           u.machine, u.sysname, u.release, c.clock_mhz, c.link_mbps,
           c.suite, c.io_label, c.net_label);
    fflush(stdout);

    struct {
        const char *name;
        void (*fn)(const cfg_t *, geo_t *);
        geo_t geo;
    } suites[] = {
        {"mem", run_mem_suite, {0, 0}},
        {"io", run_io_suite, {0, 0}},
        {"net", run_net_suite, {0, 0}},
        {"os", run_os_suite, {0, 0}},
    };

    double t_start = now_sec();
    int run_all = (strcmp(c.suite, "all") == 0);
    for (size_t i = 0; i < sizeof(suites) / sizeof(suites[0]); i++) {
        if (run_all || strcmp(c.suite, suites[i].name) == 0) {
            suites[i].fn(&c, &suites[i].geo);
        }
    }
    double t_total = now_sec() - t_start;

    geo_t g_all = {0, 0};
    for (size_t i = 0; i < sizeof(suites) / sizeof(suites[0]); i++) {
        if (suites[i].geo.count > 0) {
            double v = geo_value(&suites[i].geo);
            geo_add(&g_all, v);
            printf("RSYSIO_SCORE subsys=%s norm_index_per_ghz=%.2f raw_index=%.2f\n",
                   suites[i].name, v, v * (c.clock_mhz / 1000.0));
        }
    }
    double comp = geo_value(&g_all);
    printf("RSYSIO_SCORE subsys=composite norm_index_per_ghz=%.2f raw_index=%.2f\n",
           comp, comp * (c.clock_mhz / 1000.0));
    printf("RSYSIO_END status=PASS seconds=%.4f sink=0x%016llx\n",
           t_total, (unsigned long long)g_sink);
    return 0;
}
