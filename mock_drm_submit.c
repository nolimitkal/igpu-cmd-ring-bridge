/* mock_drm_submit.c : user-space model of a kernel driver's submit path.
 * Build: gcc -std=c11 -Wall -Wextra -O2 mock_drm_submit.c -o mock_drm_submit
 */
#include <errno.h>
#include <inttypes.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>

#define RING_DWORDS 16u                  /* power of two, matches RING_AW=4 */
#define RING_MASK   (RING_DWORDS - 1u)

enum { OP_NOP = 0x00, OP_DRAW_PIXEL = 0x01, OP_FILL_RECT = 0x02 };

#define PKT_HEADER(op, len) (((uint32_t)(op) << 24) | ((uint32_t)(len) << 16))
#define PACK16(hi, lo)      (((uint32_t)(hi) << 16) | ((uint32_t)(lo) & 0xFFFFu))

/* Same offsets as the RTL: 0x0 HEAD, 0x4 TAIL, 0x8 STATUS */
struct gpu_regs { volatile uint32_t head, tail, status; };

struct ring {
    uint32_t        *buf;    /* CPU mapping of RAM the GPU also reads */
    uint32_t         tail;   /* software copy: written, maybe not yet published */
    struct gpu_regs *regs;
};

/* Free dwords. One slot stays empty so that head == tail only means "empty". */
static uint32_t ring_space(const struct ring *r)
{
    return (r->regs->head - r->tail - 1u) & RING_MASK;
}

/* Fake GPU: consume everything up to TAIL. In hardware this is cmd_processor. */
static void mock_gpu_run(struct ring *r)
{
    atomic_thread_fence(memory_order_acquire);
    uint32_t head = r->regs->head;
    while (head != r->regs->tail) {
        uint32_t hdr = r->buf[head];
        printf("  GPU: opcode 0x%02" PRIx32 " at dword %" PRIu32 "\n",
               hdr >> 24, head);
        head = (head + 1u + ((hdr >> 16) & 0xFFu)) & RING_MASK;
    }
    r->regs->head = head;
}

/* Write one whole packet into the ring. Does NOT tell the GPU yet. */
static int ring_emit(struct ring *r, const uint32_t *pkt, uint32_t n)
{
    if (n > ring_space(r))
        return -EBUSY;       /* a real driver waits for HEAD, with a timeout */
    for (uint32_t i = 0; i < n; i++) {
        r->buf[r->tail] = pkt[i];
        r->tail = (r->tail + 1u) & RING_MASK;
    }
    return 0;
}

/* Publish: commands must be visible in RAM BEFORE the GPU sees the new TAIL. */
static void ring_commit(struct ring *r)
{
    /* Stand-in for dma_wmb()/wmb(). A C11 fence does not order real MMIO. */
    atomic_thread_fence(memory_order_release);
    r->regs->tail = r->tail;  /* kernel: writel(r->tail, mmio + TAIL_REG) */
}

static int emit_nop(struct ring *r)
{
    const uint32_t p[] = { PKT_HEADER(OP_NOP, 0) };
    return ring_emit(r, p, 1);
}

static int emit_draw_pixel(struct ring *r, uint16_t x, uint16_t y, uint32_t c)
{
    const uint32_t p[] = { PKT_HEADER(OP_DRAW_PIXEL, 2), PACK16(y, x), c };
    return ring_emit(r, p, 3);
}

static int emit_fill_rect(struct ring *r, uint16_t x, uint16_t y,
                          uint16_t w, uint16_t h, uint32_t c)
{
    const uint32_t p[] = { PKT_HEADER(OP_FILL_RECT, 3),
                           PACK16(y, x), PACK16(h, w), c };
    return ring_emit(r, p, 4);
}

int main(void)
{
    static uint32_t ring_mem[RING_DWORDS];   /* kernel: dma_alloc_coherent() */
    static struct gpu_regs regs;             /* kernel: ioremap()/pci_iomap() */
    struct ring r = { .buf = ring_mem, .tail = 0, .regs = &regs };

    if (emit_nop(&r) ||
        emit_draw_pixel(&r, 2, 1, 0xFFFF0000u) ||
        emit_fill_rect(&r, 3, 4, 3, 2, 0xFF00FF00u))
        return 1;

    for (uint32_t i = 0; i < r.tail; i++)
        printf("ring[%2" PRIu32 "] = 0x%08" PRIX32 "\n", i, ring_mem[i]);

    printf("doorbell: TAIL = %" PRIu32 "\n", r.tail);
    ring_commit(&r);
    mock_gpu_run(&r);
    printf("HEAD = %" PRIu32 " (%s)\n", regs.head,
           regs.head == regs.tail ? "idle" : "busy");
    return regs.head == regs.tail ? 0 : 1;
}