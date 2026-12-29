// Bulk register traffic for the host driver (tools/host/decode.py): the per-access cost from Python
// through a device mapping is ~7 us, from here ~0.1 us, and a frame is tens of thousands of accesses (1269 CDF default
// rows x 9 words). Built as a shared object (tools/host/build_hostlib.sh) and
// called through ctypes; the Python HostDecoder keeps the protocol, this only moves words. Every access is one
// aligned 32-bit volatile load or store on a device mapping.
#include <fcntl.h>
#include <stdint.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static volatile uint32_t *regs;

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
static inline void wr(uint32_t a, uint32_t v) { regs[a >> 2] = v; }
static inline uint32_t rd(uint32_t a) { return regs[a >> 2]; }

// the register file through a device node: the XDMA driver's user BAR (/dev/xdma0_user) on the Alveo U200,
// mapped at offset off (the AXI-Lite address of the register file in the BAR; 0 in fpga/u200/build.tcl)
int hl_open_dev(const char *path, uint64_t off) {
    int fd = open(path, O_RDWR | O_SYNC);
    if (fd < 0) return -1;
    void *m = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)off);
    close(fd);
    if (m == MAP_FAILED) return -2;
    regs = (volatile uint32_t *)m;
    return 0;
}

void hl_wr(uint32_t a, uint32_t v) { wr(a, v); }
uint32_t hl_rd(uint32_t a) { return rd(a); }

// (address, value) pairs in order: headers, CDF default rows (8 data words then the address write)
void hl_write_seq(const uint32_t *addr, const uint32_t *val, int n) {
    for (int i = 0; i < n; i++) wr(addr[i], val[i]);
}

// poll until (reg & mask) == val; returns the last value read, or 0xFFFFFFFF on timeout
uint32_t hl_poll(uint32_t a, uint32_t mask, uint32_t val, double timeout_s) {
    double t0 = now();
    for (;;) {
        uint32_t v = rd(a);
        if ((v & mask) == val) return v;
        if (now() - t0 > timeout_s) return 0xFFFFFFFFu;
    }
}
