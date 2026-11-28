//
//  vf_feed.h
//  Viewfinder
//
//  The frame channel between the Mac app (the publisher) and the virtual
//  camera inside iOS Simulator apps (the clients).
//
//  Simulator processes run on the Mac's own kernel, so a POSIX shared memory
//  segment is visible to both sides. The segment holds a small header and
//  three frame slots. A publisher writes the next slot and then advances
//  `latest_seq`; a client copies the slot that `latest_seq` names and checks
//  afterwards that the slot was not rewritten while it copied (a seqlock).
//
//  Every frame is upright 8-bit BGRA: the picture the camera would see with the
//  phone held in portrait. The client turns it into sensor-oriented buffers.
//

#ifndef VF_FEED_H
#define VF_FEED_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define VF_FEED_NAME "/viewfinder.feed.v1"
#define VF_FEED_SLOTS 3u
/// Largest frame a slot holds: 12 MP, the size of an iPhone photo.
#define VF_FEED_MAX_PIXELS (4032u * 3024u)
/// Simulators the publisher can list as turned off (see vf_feed_set_removed).
#define VF_FEED_MAX_REMOVED 64u

typedef struct vf_feed vf_feed;

typedef struct {
    uint64_t seq;
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
    uint64_t timestamp_ns;
} vf_frame_info;

/// Nanoseconds on a clock the Mac and the simulator share.
uint64_t vf_now_ns(void);

/// Opens the segment. `create` is for the publisher; clients pass false and
/// get NULL until a publisher has created it.
vf_feed *vf_feed_open(bool create);
void vf_feed_close(vf_feed *feed);

// MARK: Publisher

/// Makes `pid` the publisher. A second publisher takes over from the first,
/// which notices through `vf_feed_is_owner` and stops.
void vf_feed_claim(vf_feed *feed, int32_t pid);
bool vf_feed_is_owner(const vf_feed *feed, int32_t pid);
/// Clears the publisher when it quits, so clients show "no feed" at once.
void vf_feed_withdraw(vf_feed *feed, int32_t pid);
void vf_feed_set_source_name(vf_feed *feed, const char *name);
/// Tells clients the publisher is alive even when no new frame is due.
void vf_feed_heartbeat(vf_feed *feed);
/// Returns the slot to fill, or NULL if the frame is too large.
uint8_t *vf_feed_begin_frame(vf_feed *feed, uint32_t width, uint32_t height, uint32_t *out_bytes_per_row, uint32_t *out_slot);
void vf_feed_commit_frame(vf_feed *feed, uint32_t slot);
/// Lists the simulators (by UDID) where Viewfinder is turned off. Apps there
/// loaded the library before it was turned off and cannot unload it, so they
/// show a "camera removed" card instead of frames. Claiming the feed clears it.
void vf_feed_set_removed(vf_feed *feed, const char *const *udids, size_t count);
/// The client that pinged most recently within `max_age_ns`, if any.
bool vf_feed_client(const vf_feed *feed, uint64_t max_age_ns, int32_t *out_pid, char *out_name, size_t name_len);

// MARK: Client

bool vf_feed_publisher_alive(const vf_feed *feed, uint64_t max_age_ns);
void vf_feed_source_name(const vf_feed *feed, char *out, size_t len);
/// Describes the newest frame. False if there is none yet.
bool vf_feed_peek(const vf_feed *feed, vf_frame_info *out);
/// Copies the frame `info` describes into `dst`. False if it was overwritten
/// meanwhile; peek again and retry.
bool vf_feed_copy(const vf_feed *feed, const vf_frame_info *info, uint8_t *dst, size_t dst_bytes_per_row);
void vf_feed_client_ping(vf_feed *feed, int32_t pid, const char *name);
/// True if the publisher lists `udid` as turned off.
bool vf_feed_is_removed(const vf_feed *feed, const char *udid);

#ifdef __cplusplus
}
#endif

#endif
