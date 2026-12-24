/* SPDX-License-Identifier: BSD-2-Clause */
/*
 * Who watches awdl0's events (drivers/board/awdl0.c). Two programs of iOS do, wifip2pd and wifid, in no fixed order: each has
 * a ring and a wake-up of its own. With one ring for both the last to come got everything, and when that was wifid, wifip2pd
 * never heard that AWDL ran nor of any neighbour: AirDrop showed nobody until the next start.
 *
 * Nothing here locks: the caller does. Tested by workbench/awdl_watch_test.c.
 */
#ifndef BOARD_AWDL_WATCH_H
#define BOARD_AWDL_WATCH_H

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "awdl_apple80211.h"

#define AWDL_WATCHERS 8

struct awdl_watcher {
	void *client;                   /* NULL: free */
	struct a80211_ring ring;
	uint64_t wake[8];               /* how it is woken, once ARMED */
	bool armed, watching;
};

struct awdl_watch {
	struct awdl_watcher of[AWDL_WATCHERS];
	void (*wake)(uint64_t reference[8]);
	unsigned dropped;               /* events a full ring had no room for */
};

static inline struct awdl_watcher *
awdl_watcher(struct awdl_watch *w, const void *client)
{
	for (unsigned i = 0; client != NULL && i < AWDL_WATCHERS; i++) {
		if (w->of[i].client == client) {
			return &w->of[i];
		}
	}
	return NULL;
}

/* a client and its ring's memory, its own until awdl_watch_close. 0, or -1: no place */
static inline int
awdl_watch_open(struct awdl_watch *w, void *client, void *ring, uint32_t size, volatile uint32_t *state)
{
	if (client == NULL || awdl_watcher(w, client) != NULL) {
		return -1;
	}
	for (unsigned i = 0; i < AWDL_WATCHERS; i++) {
		struct awdl_watcher *of = &w->of[i];

		if (of->client == NULL) {
			memset(of, 0, sizeof(*of));
			if (a80211_ring_init(&of->ring, ring, size, state)) {
				return -1;
			}
			of->client = client;
			return 0;
		}
	}
	return -1;
}

static inline void
awdl_watch_close(struct awdl_watch *w, const void *client)
{
	struct awdl_watcher *of = awdl_watcher(w, client);

	if (of != NULL) {
		memset(of, 0, sizeof(*of));
	}
}

/* START: from an empty ring. 0, or -1: not a client */
static inline int
awdl_watch_start(struct awdl_watch *w, const void *client, bool start)
{
	struct awdl_watcher *of = awdl_watcher(w, client);

	if (of == NULL) {
		return -1;
	}
	if (start) {
		a80211_ring_init(&of->ring, of->ring.buf, of->ring.size, of->ring.state);
	} else {
		of->armed = false;
	}
	of->watching = start;
	return 0;
}

static inline void
awdl_watch_arm(struct awdl_watch *w, const void *client, const uint64_t reference[8])
{
	struct awdl_watcher *of = awdl_watcher(w, client);

	if (of == NULL) {
		return;
	}
	memcpy(of->wake, reference, sizeof(of->wake));
	of->armed = true;
	if (of->watching && __atomic_load_n(&of->ring.state[0], __ATOMIC_ACQUIRE) != __atomic_load_n(&of->ring.state[1], __ATOMIC_ACQUIRE)) {
		w->wake(of->wake);
	}
}

static inline unsigned
awdl_watch_count(const struct awdl_watch *w)
{
	unsigned n = 0;

	for (unsigned i = 0; i < AWDL_WATCHERS; i++) {
		n += w->of[i].client != NULL && w->of[i].watching;
	}
	return n;
}

/* one event, to everyone who watches, or to ONLY (not NULL) */
static inline void
awdl_watch_post(struct awdl_watch *w, const void *only, uint32_t event, const char *name, const void *payload, uint32_t length)
{
	for (unsigned i = 0; i < AWDL_WATCHERS; i++) {
		struct awdl_watcher *of = &w->of[i];

		if (of->client == NULL || !of->watching || (only != NULL && of->client != only)) {
			continue;
		}
		if (a80211_ring_post(&of->ring, event, name, payload, length)) {
			w->dropped++;
		} else if (of->armed) {
			w->wake(of->wake);
		}
	}
}

#endif
