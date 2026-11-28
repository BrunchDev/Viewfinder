//
//  vf_feed.c
//  Viewfinder
//

#include "vf_feed.h"

#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define VF_MAGIC 0x56464452u /* 'VFDR' */
#define VF_VERSION 1u
#define VF_HEADER_BYTES 16384u
#define VF_PAGE 16384u
#define VF_ROUND_UP(x) ((((size_t)(x)) + VF_PAGE - 1) / VF_PAGE * VF_PAGE)
/* Page multiples: macOS rounds a segment up to whole pages. */
#define VF_SLOT_BYTES VF_ROUND_UP((size_t)VF_FEED_MAX_PIXELS * 4u)
#define VF_TOTAL_BYTES ((size_t)VF_HEADER_BYTES + (size_t)VF_FEED_SLOTS * VF_SLOT_BYTES)

typedef struct {
    _Atomic uint64_t seq; /* 0 while being written */
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
    uint32_t reserved;
    uint64_t timestamp_ns;
} vf_slot;

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint64_t slot_bytes;
    _Atomic uint64_t latest_seq;
    _Atomic int32_t publisher_pid;
    uint32_t reserved0;
    _Atomic uint64_t publisher_heartbeat_ns;
    _Atomic int32_t client_pid;
    uint32_t reserved1;
    _Atomic uint64_t client_heartbeat_ns;
    char source_name[256];
    char client_name[256];
    vf_slot slots[VF_FEED_SLOTS];
    /* Added after 1.0.2, inside the header's spare room, so the layout version
       stays 1: older libraries ignore it and older apps leave it zeroed. */
    _Atomic uint32_t removed_seq; /* odd while being written */
    uint32_t removed_count;
    char removed[VF_FEED_MAX_REMOVED][40];
} vf_header;

_Static_assert(sizeof(vf_header) <= VF_HEADER_BYTES, "header too large");

struct vf_feed {
    int fd;
    uint8_t *base;
    size_t size;
};

static inline vf_header *header(const vf_feed *feed) { return (vf_header *)feed->base; }
static inline uint8_t *slot_data(const vf_feed *feed, uint32_t slot) {
    return feed->base + VF_HEADER_BYTES + (size_t)slot * VF_SLOT_BYTES;
}

uint64_t vf_now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }

vf_feed *vf_feed_open(bool create) {
    int fd = shm_open(VF_FEED_NAME, create ? (O_CREAT | O_RDWR) : O_RDWR, 0666);
    if (fd < 0) return NULL;

    struct stat st;
    if (fstat(fd, &st) != 0) { close(fd); return NULL; }

    if ((size_t)st.st_size < VF_TOTAL_BYTES) {
        if (!create) { close(fd); return NULL; }
        if (st.st_size != 0) {
            // A segment from another layout. macOS sizes a segment only once,
            // so replace it.
            close(fd);
            shm_unlink(VF_FEED_NAME);
            fd = shm_open(VF_FEED_NAME, O_CREAT | O_RDWR, 0666);
            if (fd < 0) return NULL;
        }
        if (ftruncate(fd, (off_t)VF_TOTAL_BYTES) != 0) { close(fd); return NULL; }
    }

    void *base = mmap(NULL, VF_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (base == MAP_FAILED) { close(fd); return NULL; }

    vf_feed *feed = calloc(1, sizeof(vf_feed));
    feed->fd = fd;
    feed->base = base;
    feed->size = VF_TOTAL_BYTES;

    vf_header *h = header(feed);
    if (create && (h->magic != VF_MAGIC || h->version != VF_VERSION)) {
        memset(h, 0, sizeof(vf_header));
        h->version = VF_VERSION;
        h->slot_bytes = VF_SLOT_BYTES;
        atomic_thread_fence(memory_order_release);
        h->magic = VF_MAGIC;
    } else if (!create && (h->magic != VF_MAGIC || h->version != VF_VERSION)) {
        vf_feed_close(feed);
        return NULL;
    }
    return feed;
}

void vf_feed_close(vf_feed *feed) {
    if (!feed) return;
    munmap(feed->base, feed->size);
    close(feed->fd);
    free(feed);
}

// MARK: Publisher

void vf_feed_claim(vf_feed *feed, int32_t pid) {
    atomic_store_explicit(&header(feed)->publisher_pid, pid, memory_order_release);
    vf_feed_set_removed(feed, NULL, 0); // a new publisher states its own list
    vf_feed_heartbeat(feed);
}

void vf_feed_set_removed(vf_feed *feed, const char *const *udids, size_t count) {
    vf_header *h = header(feed);
    if (count > VF_FEED_MAX_REMOVED) count = VF_FEED_MAX_REMOVED;
    uint32_t seq = atomic_load_explicit(&h->removed_seq, memory_order_relaxed) & ~1u;
    atomic_store_explicit(&h->removed_seq, seq + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    for (size_t i = 0; i < count; i++) strlcpy(h->removed[i], udids[i] ? udids[i] : "", sizeof(h->removed[i]));
    h->removed_count = (uint32_t)count;
    atomic_store_explicit(&h->removed_seq, seq + 2, memory_order_release);
}

bool vf_feed_is_removed(const vf_feed *feed, const char *udid) {
    if (!udid || !*udid) return false;
    const vf_header *h = header(feed);
    for (int attempt = 0; attempt < 8; attempt++) {
        uint32_t before = atomic_load_explicit((_Atomic uint32_t *)&h->removed_seq, memory_order_acquire);
        if (before & 1u) continue;
        uint32_t count = h->removed_count;
        if (count > VF_FEED_MAX_REMOVED) count = VF_FEED_MAX_REMOVED;
        bool found = false;
        for (uint32_t i = 0; i < count && !found; i++) found = strncmp(h->removed[i], udid, sizeof(h->removed[i])) == 0;
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit((_Atomic uint32_t *)&h->removed_seq, memory_order_relaxed) == before) return found;
    }
    return false;
}

bool vf_feed_is_owner(const vf_feed *feed, int32_t pid) {
    return atomic_load_explicit(&header(feed)->publisher_pid, memory_order_acquire) == pid;
}

void vf_feed_withdraw(vf_feed *feed, int32_t pid) {
    int32_t expected = pid;
    if (atomic_compare_exchange_strong(&header(feed)->publisher_pid, &expected, 0)) {
        atomic_store_explicit(&header(feed)->publisher_heartbeat_ns, 0, memory_order_release);
    }
}

void vf_feed_set_source_name(vf_feed *feed, const char *name) {
    strlcpy(header(feed)->source_name, name ? name : "", sizeof(header(feed)->source_name));
}

void vf_feed_heartbeat(vf_feed *feed) {
    atomic_store_explicit(&header(feed)->publisher_heartbeat_ns, vf_now_ns(), memory_order_release);
}

uint8_t *vf_feed_begin_frame(vf_feed *feed, uint32_t width, uint32_t height, uint32_t *out_bytes_per_row, uint32_t *out_slot) {
    if (width == 0 || height == 0 || (uint64_t)width * height > VF_FEED_MAX_PIXELS) return NULL;
    vf_header *h = header(feed);
    uint64_t next = atomic_load_explicit(&h->latest_seq, memory_order_acquire) + 1;
    uint32_t slot = (uint32_t)(next % VF_FEED_SLOTS);
    // Readers of this slot see 0 and give up.
    atomic_store_explicit(&h->slots[slot].seq, 0, memory_order_release);
    atomic_thread_fence(memory_order_seq_cst);
    h->slots[slot].width = width;
    h->slots[slot].height = height;
    h->slots[slot].bytes_per_row = width * 4;
    *out_bytes_per_row = width * 4;
    *out_slot = slot;
    return slot_data(feed, slot);
}

void vf_feed_commit_frame(vf_feed *feed, uint32_t slot) {
    vf_header *h = header(feed);
    uint64_t next = atomic_load_explicit(&h->latest_seq, memory_order_acquire) + 1;
    h->slots[slot].timestamp_ns = vf_now_ns();
    atomic_store_explicit(&h->slots[slot].seq, next, memory_order_release);
    atomic_store_explicit(&h->latest_seq, next, memory_order_release);
    vf_feed_heartbeat(feed);
}

bool vf_feed_client(const vf_feed *feed, uint64_t max_age_ns, int32_t *out_pid, char *out_name, size_t name_len) {
    vf_header *h = header(feed);
    uint64_t beat = atomic_load_explicit(&h->client_heartbeat_ns, memory_order_acquire);
    if (beat == 0 || vf_now_ns() - beat > max_age_ns) return false;
    if (out_pid) *out_pid = atomic_load_explicit(&h->client_pid, memory_order_acquire);
    if (out_name && name_len) strlcpy(out_name, h->client_name, name_len);
    return true;
}

// MARK: Client

bool vf_feed_publisher_alive(const vf_feed *feed, uint64_t max_age_ns) {
    vf_header *h = header(feed);
    if (atomic_load_explicit(&h->publisher_pid, memory_order_acquire) == 0) return false;
    uint64_t beat = atomic_load_explicit(&h->publisher_heartbeat_ns, memory_order_acquire);
    return beat != 0 && vf_now_ns() - beat <= max_age_ns;
}

void vf_feed_source_name(const vf_feed *feed, char *out, size_t len) {
    strlcpy(out, header(feed)->source_name, len);
}

bool vf_feed_peek(const vf_feed *feed, vf_frame_info *out) {
    vf_header *h = header(feed);
    uint64_t seq = atomic_load_explicit(&h->latest_seq, memory_order_acquire);
    if (seq == 0) return false;
    const vf_slot *slot = &h->slots[seq % VF_FEED_SLOTS];
    out->seq = seq;
    out->width = slot->width;
    out->height = slot->height;
    out->bytes_per_row = slot->bytes_per_row;
    out->timestamp_ns = slot->timestamp_ns;
    atomic_thread_fence(memory_order_acquire);
    return atomic_load_explicit(&slot->seq, memory_order_acquire) == seq
        && out->width > 0 && out->height > 0
        && (uint64_t)out->width * out->height <= VF_FEED_MAX_PIXELS;
}

bool vf_feed_copy(const vf_feed *feed, const vf_frame_info *info, uint8_t *dst, size_t dst_bytes_per_row) {
    vf_header *h = header(feed);
    uint32_t index = (uint32_t)(info->seq % VF_FEED_SLOTS);
    const vf_slot *slot = &h->slots[index];
    if (atomic_load_explicit(&slot->seq, memory_order_acquire) != info->seq) return false;

    const uint8_t *src = slot_data(feed, index);
    size_t row = (size_t)info->width * 4;
    if (dst_bytes_per_row == info->bytes_per_row && row == info->bytes_per_row) {
        memcpy(dst, src, (size_t)info->bytes_per_row * info->height);
    } else {
        for (uint32_t y = 0; y < info->height; y++) {
            memcpy(dst + y * dst_bytes_per_row, src + (size_t)y * info->bytes_per_row, row);
        }
    }
    atomic_thread_fence(memory_order_acquire);
    return atomic_load_explicit(&slot->seq, memory_order_acquire) == info->seq;
}

void vf_feed_client_ping(vf_feed *feed, int32_t pid, const char *name) {
    vf_header *h = header(feed);
    atomic_store_explicit(&h->client_pid, pid, memory_order_release);
    strlcpy(h->client_name, name ? name : "", sizeof(h->client_name));
    atomic_store_explicit(&h->client_heartbeat_ns, vf_now_ns(), memory_order_release);
}
