/*
 * How AWDL's frames are sent on one channel (drivers/board/pk.c): at which rate, whether a frame can still reach its neighbour
 * before that one leaves the channel, what becomes of one nobody acknowledged, and several packets in one frame. No calls to the
 * system
 * (workbench/awdl_send_test.c runs it on the host).
 */
#ifndef AWDL_SEND_H
#define AWDL_SEND_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define AWDL_RATES      3u
#define AWDL_SEND_TRIES 3u
#define AWDL_SEND_EDGE  3000u   /* us before the window's end: a loss there says nothing about the rate */

/* 0: the firmware's own choice for a management frame (6 Mb/s); the others in Mb/s, OFDM */
static const unsigned awdl_rate_mbps[AWDL_RATES] = { 0, 24, 54 };

/* what a frame of BYTES takes on the air at RATE, with the wait before it and the acknowledgement, in us */
static inline unsigned
awdl_send_us(unsigned rate, unsigned bytes)
{
	unsigned mbps = rate < AWDL_RATES && awdl_rate_mbps[rate] ? awdl_rate_mbps[rate] : 6;

	return 200 + bytes * 8 / mbps;
}

#define AWDL_RATE_BURST 10000u          /* us: frames lost together count as one (the neighbour was away for a moment) */
#define AWDL_RATE_HOLD  250000u         /* us after a fall before the rate goes up again: twice as long each time, ... */
#define AWDL_RATE_HOLDS 3000000u        /* ... up to this, and from the start after 200 acknowledged in a row */

/*
 * The rate: one step up after 16 frames in a row acknowledged, one down after 3 losses in a row, and then not up again for a
 * while. A rate that fell three times before anything was acknowledged at it is not tried again.
 */
struct awdl_rate {
	unsigned now, most, good, bad, hold;
	uint64_t bad_at;
	unsigned proven;                /* the rates something was acknowledged at, a bit each */
	unsigned falls;                 /* from rates that are not */
	uint64_t up_after;
};

static inline void
awdl_rate_start(struct awdl_rate *r, unsigned most)
{
	*r = (struct awdl_rate){ .most = most < AWDL_RATES ? most : AWDL_RATES - 1, .proven = 1,
		.hold = AWDL_RATE_HOLD };
}

/* a frame's TRY (1 the first): the rate, then one lower, then the firmware's */
static inline unsigned
awdl_rate_for(const struct awdl_rate *r, unsigned try)
{
	return try <= 1 ? r->now : try == 2 && r->now > 1 ? r->now - 1 : 0;
}

static inline void
awdl_rate_result(struct awdl_rate *r, unsigned used, int acked, uint64_t now)
{
	if (acked) {
		r->proven |= 1u << used;
	}
	if (used != r->now) {
		return;                 /* (an older rate's, or a second try's) */
	}
	if (acked) {
		r->bad = 0;
		if (++r->good >= 16 && r->now < r->most && now >= r->up_after) {
			r->now++;
			r->good = 0;
		} else if (r->good >= 200) {
			r->hold = AWDL_RATE_HOLD;
		}
		return;
	}
	r->good = 0;
	if (r->bad != 0 && now - r->bad_at < AWDL_RATE_BURST) {
		return;
	}
	r->bad_at = now;
	if (++r->bad < 3 || r->now == 0) {
		return;
	}
	if (!(r->proven & (1u << r->now)) && ++r->falls >= 3) {
		r->most = r->now - 1;
		r->falls = 0;
	}
	r->now--;
	r->bad = 0;
	r->up_after = now + r->hold;
	r->hold = r->hold * 2 < AWDL_RATE_HOLDS ? r->hold * 2 : AWDL_RATE_HOLDS;
}

/* can a frame that goes out after AHEAD us of others still be acknowledged before UNTIL? */
static inline int
awdl_send_in_time(uint64_t now, unsigned ahead, unsigned takes, uint64_t until)
{
	return now + ahead + takes <= until;
}

enum awdl_verdict { AWDL_SEND_ACKED, AWDL_SEND_AGAIN, AWDL_SEND_NEXT_WINDOW, AWDL_SEND_LOST };

/* a frame not acknowledged on its TRY: again while the window lasts; at its end, in the next one; else it is lost */
static inline enum awdl_verdict
awdl_send_verdict(int acked, unsigned try, uint64_t now, unsigned takes, uint64_t until)
{
	if (acked) {
		return AWDL_SEND_ACKED;
	}
	if (now + AWDL_SEND_EDGE > until || now + takes > until) {
		return AWDL_SEND_NEXT_WINDOW;
	}
	return try < AWDL_SEND_TRIES ? AWDL_SEND_AGAIN : AWDL_SEND_LOST;
}

/*
 * Several packets in one frame (an A-MSDU, as Apple's devices send them): a frame costs the radio about as much time small as
 * large, and the answers to a file that comes in are many small ones. The first is an ordinary AWDL data frame (awdl_data_encap);
 * joined, the frame is QoS data whose body is, for each packet, destination, source, length, its LLC and AWDL header and itself,
 * each but the last padded to 4 bytes.
 */
#define AWDL_JOIN_MOST  8u              /* packets */
#define AWDL_JOIN_ROOM  3328u           /* bytes; Apple's own reach 3,104 */
#define AWDL_JOIN_PLAIN 2048u           /* what was sent in one piece before this: the second try */
#define AWDL_JOIN_HEAD  26u             /* the 802.11 header with its QoS field */

/* the length of a frame of LENGTH bytes with HAVE packets once one more, alone NEXT bytes, is in it */
static inline size_t
awdl_joined_length(size_t length, unsigned have, size_t next)
{
	if (have == 1) {
		length += AWDL_JOIN_HEAD - 24 + 14;
	}
	return length + (4 - (length - AWDL_JOIN_HEAD) % 4) % 4 + 14 + next - 24;
}

/* may NEXT go into the frame AIR? both made by awdl_data_encap, for the same neighbour */
static inline int
awdl_may_join(const uint8_t *air, size_t length, unsigned have, const uint8_t *next, size_t next_length)
{
	return length >= 40 && next_length >= 40 && have >= 1 && have < AWDL_JOIN_MOST && air[0] == (have == 1 ? 0x08 : 0x88) &&
	    next[0] == 0x08 && !(air[1] & ~0x08) && !(next[1] & ~0x08) && !(next[4] & 1) && memcmp(air + 4, next + 4, 18) == 0;
}

/* NEXT into AIR, which has the room; returns the new length */
static inline size_t
awdl_join(uint8_t *air, size_t length, unsigned have, const uint8_t *next, size_t next_length)
{
	const size_t all = awdl_joined_length(length, have, next_length), body = next_length - 24;

	if (have == 1) {
		memmove(air + AWDL_JOIN_HEAD + 14, air + 24, length - 24);
		memcpy(air + AWDL_JOIN_HEAD, air + 4, 12);
		air[AWDL_JOIN_HEAD + 12] = (uint8_t)((length - 24) >> 8);
		air[AWDL_JOIN_HEAD + 13] = (uint8_t)(length - 24);
		air[0] = 0x88;
		air[1] = 0;             /* (not a repetition, whatever its packets were: this frame was never sent) */
		air[24] = 0x80;
		air[25] = 0;
		length += AWDL_JOIN_HEAD - 24 + 14;
	}
	while ((length - AWDL_JOIN_HEAD) % 4) {
		air[length++] = 0;
	}
	memcpy(air + length, next + 4, 12);
	air[length + 12] = (uint8_t)(body >> 8);
	air[length + 13] = (uint8_t)body;
	memcpy(air + length + 14, next + 24, body);
	return all;
}

/* how much is joined: less, then nothing, if six such frames are lost before one is acknowledged */
struct awdl_joining { unsigned room, proven, bad[2]; };

static inline void
awdl_join_result(struct awdl_joining *j, unsigned packets, size_t length, int acked)
{
	const unsigned big = length > AWDL_JOIN_PLAIN;

	if (packets < 2) {
		return;
	}
	if (acked) {
		j->proven |= 1u << big;
	} else if (!(j->proven & (1u << big)) && ++j->bad[big] >= 6 && j->room > (big ? AWDL_JOIN_PLAIN : 0)) {
		j->room = big ? AWDL_JOIN_PLAIN : 0;
	}
}

#endif /* AWDL_SEND_H */
