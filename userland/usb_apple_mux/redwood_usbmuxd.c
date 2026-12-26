/* SPDX-License-Identifier: MIT */
/*
 * redwood_usbmuxd.c -- Pure-C iOS/Apple USB Multiplexor Daemon + usbmode CLI.
 *
 * Bridges Apple USB Bulk USBMux (0x05AC:0x12A8, IF 0xFF/0xFE/0x02, EP 0x04/0x84)
 * via /dev/redwood-mux to 127.0.0.1 TCP sockets (lockdownd:62078, afcd,
 * mobile_installation_proxy, debugserver, etc.) using exact Apple USBMux v1/v2
 * (0xfeedface) framing with 256-byte-scaled TCP window flow control, explicit
 * short-packet ZLP termination (RWMUX_IOC_TX_SYNC), and zero-overhead 0 Hz idle
 * blocking waits.
 *
 * Also handles CLI mode when invoked as `usbmode` or with `--mode ...`:
 *   usbmode status|apple|debug|persist-on|persist-off
 *
 * Zero PrivateFrameworks static linkage: queries MobileGestalt UniqueDeviceID
 * strictly via dlopen() at runtime.
 */
#if !defined(_POSIX_C_SOURCE) && !defined(__APPLE__)
#define _POSIX_C_SOURCE 200809L
#endif

#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifdef __APPLE__
#include <sys/sysctl.h>
#endif

#define RWMUX_USERSPACE 1
#include "redwood_usb_mux.h"

#define MUX_PROTO_VERSION 0u
#define MUX_PROTO_CONTROL 1u
#define MUX_PROTO_SETUP   2u
#define MUX_PROTO_TCP     6u
#define MUX_V2_MAGIC_H2D  0xfeedfaceu
#define MUX_V2_MAGIC_D2H  0xfacefaceu

#define MUX_TCP_FIN  0x01u
#define MUX_TCP_SYN  0x02u
#define MUX_TCP_RST  0x04u
#define MUX_TCP_PUSH 0x08u
#define MUX_TCP_ACK  0x10u

#define RWMUXD_DEV_PATH        "/dev/redwood-mux"
#define RWMUXD_PERSIST_DIR     "/private/var/hakios"
#define RWMUXD_PERSIST_FLAG    "/private/var/hakios/usb_apple_mode"
#define RWMUXD_DEFAULT_SERIAL  "000087500000789A00000001"

#define RWMUXD_MAX_CONNS       64u
#define RWMUXD_TCP_RXBUF       65536u
#define RWMUXD_USB_TX_CHUNK    16384u
#define RWMUXD_RX_STREAM_CAP   131072u
#define RWMUXD_MAX_PKT_BYTES   65536u
#define RWMUXD_INIT_DEV_SEQ    0u

enum rwmuxd_ipc_kind {
	IPC_KIND_DATA  = 1u,
	IPC_KIND_RESET = 2u
};

enum rwmuxd_conn_state {
	CONN_FREE = 0,
	CONN_SYN_CONNECTING = 1,
	CONN_ESTABLISHED = 2
};

struct rwmuxd_io {
	void *ctx;
	ssize_t (*usb_read)(void *ctx, void *buf, size_t len);
	int (*usb_write_all)(void *ctx, const void *buf, size_t len, uint32_t max_packet);
	void (*notify_host)(void *ctx, int connected);
	uint32_t (*get_mps)(void *ctx);
	uint32_t target_ipv4_net; /* network byte order, default htonl(INADDR_LOOPBACK) */
	volatile int stop_flag;
};

struct rwmuxd_conn {
	uint8_t  state;
	uint8_t  fin_from_host;
	uint8_t  fin_sent;
	uint8_t  win_stalled;
	uint8_t  log_h2d_cnt;
	uint8_t  log_d2h_cnt;
	uint16_t host_port;
	uint16_t dev_port;
	int      sock_fd;
	uint32_t host_seq; /* next expected byte/seq from USB host */
	uint32_t dev_seq;  /* next seq device will transmit */
	uint32_t host_ack; /* highest seq acknowledged by USB host */
	uint32_t host_win; /* host advertised receive window in bytes */
	uint32_t to_sock_len;
	uint8_t  to_sock[RWMUXD_TCP_RXBUF];
};

#ifndef RWMUXD_HOST_TEST
#define RWMUXD_LOG_MAX_LINES 2000u
static bool g_muxd_debug = false;
static uint32_t g_muxd_log_lines = 0u;
#define RWMUXD_LOG(...) do { \
	if (g_muxd_debug && g_muxd_log_lines < RWMUXD_LOG_MAX_LINES) { \
		g_muxd_log_lines++; \
		fprintf(stderr, "rwmuxd: " __VA_ARGS__); \
	} \
} while (0)
#else
#define RWMUXD_LOG(...) do { } while (0)
#endif

struct rwmuxd_state {
	struct rwmuxd_io *io;
	int ipc_rd_fd;
	int ipc_wr_fd;
	uint8_t  v2_active;
	uint8_t  host_notified;
	uint16_t dev_tx_seq;
	uint16_t dev_rx_seq;
	uint32_t rx_len;
	uint8_t  rx_buf[RWMUXD_RX_STREAM_CAP];
	uint8_t  tx_pkt[16u + 20u + RWMUXD_USB_TX_CHUNK];
	struct rwmuxd_conn conns[RWMUXD_MAX_CONNS];
};

static inline uint16_t rw_be16(const uint8_t *p)
{
	return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint32_t rw_be32(const uint8_t *p)
{
	return ((uint32_t)p[0] << 24) |
	       ((uint32_t)p[1] << 16) |
	       ((uint32_t)p[2] << 8) |
	       (uint32_t)p[3];
}

static inline void rw_put_be16(uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t)((v >> 8) & 0xffu);
	p[1] = (uint8_t)(v & 0xffu);
}

static inline void rw_put_be32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)((v >> 24) & 0xffu);
	p[1] = (uint8_t)((v >> 16) & 0xffu);
	p[2] = (uint8_t)((v >> 8) & 0xffu);
	p[3] = (uint8_t)(v & 0xffu);
}

static inline bool seq_lt(uint32_t a, uint32_t b)
{
	return ((int32_t)(a - b)) < 0;
}

static void rw_copy_serial(char dst[48], const char *src)
{
	size_t i = 0u;
	if (!src) {
		src = RWMUXD_DEFAULT_SERIAL;
	}
	while (i < 44u && src[i] != '\0') {
		dst[i] = src[i];
		i++;
	}
	dst[i] = '\0';
}

static void query_device_serial(char out[48])
{
	rw_copy_serial(out, RWMUXD_DEFAULT_SERIAL);
#ifndef RWMUXD_HOST_TEST
	void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LAZY);
	void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_LAZY);
	if (mg && cf) {
		typedef const void *(*mg_copy_fn)(const void *);
		typedef const void *(*cf_str_create_fn)(const void *, const char *, uint32_t);
		typedef unsigned char (*cf_str_get_fn)(const void *, char *, long, uint32_t);
		typedef void (*cf_rel_fn)(const void *);

		mg_copy_fn mg_copy = (mg_copy_fn)dlsym(mg, "MGCopyAnswer");
		cf_str_create_fn cf_create = (cf_str_create_fn)dlsym(cf, "CFStringCreateWithCString");
		cf_str_get_fn cf_get = (cf_str_get_fn)dlsym(cf, "CFStringGetCString");
		cf_rel_fn cf_rel = (cf_rel_fn)dlsym(cf, "CFRelease");
		if (mg_copy && cf_create && cf_get && cf_rel) {
			/* kCFStringEncodingUTF8 = 0x08000100u */
			const void *key = cf_create(NULL, "UniqueDeviceID", 0x08000100u);
			if (key) {
				const void *val = mg_copy(key);
				cf_rel(key);
				if (val) {
					char raw[64];
					memset(raw, 0, sizeof(raw));
					if (cf_get(val, raw, (long)sizeof(raw), 0x08000100u)) {
						char clean[48];
						size_t k = 0u;
						for (size_t i = 0u; raw[i] != '\0' && k < 44u; i++) {
							unsigned char c = (unsigned char)raw[i];
							if (c == '-') {
								continue;
							}
							if (c >= 32u && c <= 126u) {
								clean[k++] = (char)c;
							}
						}
						clean[k] = '\0';
						if (k >= 8u) {
							/* Canonicalize ChipID prefix 00008015 -> 00008150 to match lockdownd iPhone18,1 UDID. */
							if (access("/private/var/hakios/.usb_keep_8015_udid", F_OK) != 0 &&
							    k >= 16u && strncmp(clean, "00008015", 8u) == 0) {
								bool all_hex = true;
								for (size_t hi = 8u; hi < k; hi++) {
									char hc = clean[hi];
									if (!((hc >= '0' && hc <= '9') ||
									      (hc >= 'a' && hc <= 'f') ||
									      (hc >= 'A' && hc <= 'F'))) {
										all_hex = false;
										break;
									}
								}
								if (all_hex) {
									memcpy(clean, "00008150", 8u);
								}
							}
							rw_copy_serial(out, clean);
						}
					}
					cf_rel(val);
				}
			}
		}
	}
	if (cf) dlclose(cf);
	if (mg) dlclose(mg);
#endif
}

static int ipc_write_all(int fd, const void *buf, size_t len)
{
	const uint8_t *p = (const uint8_t *)buf;
	size_t off = 0u;
	while (off < len) {
		ssize_t n = write(fd, p + off, len - off);
		if (n > 0) {
			off += (size_t)n;
		} else if (n < 0 && errno == EINTR) {
			continue;
		} else {
			return -1;
		}
	}
	return 0;
}

static int ipc_read_exact(int fd, void *buf, size_t len)
{
	uint8_t *p = (uint8_t *)buf;
	size_t off = 0u;
	while (off < len) {
		ssize_t n = read(fd, p + off, len - off);
		if (n > 0) {
			off += (size_t)n;
		} else if (n == 0) {
			return 0;
		} else if (errno == EINTR) {
			continue;
		} else {
			return -1;
		}
	}
	return 1;
}

static void *usb_reader_thread(void *arg)
{
	struct rwmuxd_state *st = (struct rwmuxd_state *)arg;
	uint8_t buf[65536];

	while (!st->io->stop_flag) {
		ssize_t n = st->io->usb_read(st->io->ctx, buf, sizeof(buf));
		if (n > 0) {
			uint32_t hdr[2] = { (uint32_t)IPC_KIND_DATA, (uint32_t)n };
			if (ipc_write_all(st->ipc_wr_fd, hdr, sizeof(hdr)) != 0 ||
			    ipc_write_all(st->ipc_wr_fd, buf, (size_t)n) != 0) {
				break;
			}
		} else if (n == 0) {
			break;
		} else if (errno == EINTR) {
			continue;
		} else if (errno == ECONNRESET || errno == EPIPE) {
			uint32_t hdr[2] = { (uint32_t)IPC_KIND_RESET, 0u };
			if (ipc_write_all(st->ipc_wr_fd, hdr, sizeof(hdr)) != 0) {
				break;
			}
		} else {
			break;
		}
	}
	close(st->ipc_wr_fd);
	st->ipc_wr_fd = -1;
	return NULL;
}

static void conn_close(struct rwmuxd_conn *c)
{
	if (c->sock_fd >= 0) {
		close(c->sock_fd);
	}
	memset(c, 0, sizeof(*c));
	c->sock_fd = -1;
}

static void notify_host_connected(struct rwmuxd_state *st)
{
	if (!st->host_notified) {
		st->host_notified = 1u;
		if (st->io->notify_host) {
			st->io->notify_host(st->io->ctx, 1);
		}
	}
}

static void reset_all_conns(struct rwmuxd_state *st, bool notify_disconnect)
{
	for (size_t i = 0u; i < RWMUXD_MAX_CONNS; i++) {
		conn_close(&st->conns[i]);
	}
	st->v2_active = 0u;
	st->dev_tx_seq = 0u;
	st->dev_rx_seq = 0xffffu;
	st->rx_len = 0u;
	if (notify_disconnect) {
		st->host_notified = 0u;
		if (st->io->notify_host) {
			st->io->notify_host(st->io->ctx, 0);
		}
	}
}

static int send_mux_raw(struct rwmuxd_state *st, const void *buf, size_t len)
{
	uint32_t mps = st->io->get_mps ? st->io->get_mps(st->io->ctx) : 512u;
	if (mps == 0u) mps = 512u;
	return st->io->usb_write_all(st->io->ctx, buf, len, mps);
}

static int send_tcp_seg(struct rwmuxd_state *st, struct rwmuxd_conn *c,
                        uint8_t flags, const uint8_t *payload, size_t payload_len)
{
	if (payload_len > RWMUXD_USB_TX_CHUNK) {
		return -1;
	}
	uint32_t total = (uint32_t)(16u + 20u + payload_len);
	uint8_t *p = st->tx_pkt;

	/* USBMux v2 header (16B) */
	rw_put_be32(p + 0u, MUX_PROTO_TCP);
	rw_put_be32(p + 4u, total);
	rw_put_be32(p + 8u, MUX_V2_MAGIC_D2H);
	rw_put_be16(p + 12u, st->dev_tx_seq++);
	rw_put_be16(p + 14u, st->dev_rx_seq);

	/* TCP header (20B): device->host uses dev_port as source, host_port as dest */
	uint32_t avail = RWMUXD_TCP_RXBUF - c->to_sock_len;
	uint16_t win_units = (uint16_t)(avail >> 8);
	c->win_stalled = (win_units == 0u) ? 1u : 0u;

	uint8_t *t = p + 16u;
	rw_put_be16(t + 0u, c->dev_port);
	rw_put_be16(t + 2u, c->host_port);
	rw_put_be32(t + 4u, c->dev_seq);
	rw_put_be32(t + 8u, (flags & MUX_TCP_ACK) ? c->host_seq : 0u);
	t[12u] = 0x50u; /* data offset = 5 (20 bytes) */
	t[13u] = flags;
	rw_put_be16(t + 14u, win_units);
	rw_put_be16(t + 16u, 0u);
	rw_put_be16(t + 18u, 0u);

	if (payload_len > 0u && payload) {
		memcpy(t + 20u, payload, payload_len);
	}
	if (flags & MUX_TCP_SYN) {
		RWMUXD_LOG("TCP SYNACK sent hport=%u dport=%u dev_seq=%u ack=%u\n",
		           (unsigned)c->host_port, (unsigned)c->dev_port,
		           (unsigned)c->dev_seq, (unsigned)c->host_seq);
	} else if (payload_len > 0u && c->log_d2h_cnt < 3u) {
		c->log_d2h_cnt++;
		RWMUXD_LOG("TCP D2H hport=%u dport=%u seq=%u ack=%u flags=0x%02x len=%zu win=%u\n",
		           (unsigned)c->host_port, (unsigned)c->dev_port,
		           (unsigned)c->dev_seq, (unsigned)c->host_seq,
		           (unsigned)flags, payload_len, (unsigned)avail);
	} else if (flags & (MUX_TCP_FIN | MUX_TCP_RST)) {
		RWMUXD_LOG("TCP D2H ctrl hport=%u dport=%u seq=%u ack=%u flags=0x%02x\n",
		           (unsigned)c->host_port, (unsigned)c->dev_port,
		           (unsigned)c->dev_seq, (unsigned)c->host_seq, (unsigned)flags);
	}

	uint32_t seq_advance = (uint32_t)payload_len;
	if (flags & MUX_TCP_SYN) seq_advance++;
	if (flags & MUX_TCP_FIN) seq_advance++;
	c->dev_seq += seq_advance;

	return send_mux_raw(st, p, total);
}

static void send_rst(struct rwmuxd_state *st, uint16_t host_port, uint16_t dev_port,
                     uint32_t seq_num, uint32_t ack_num)
{
	uint8_t pkt[16u + 20u];
	rw_put_be32(pkt + 0u, MUX_PROTO_TCP);
	rw_put_be32(pkt + 4u, (uint32_t)sizeof(pkt));
	rw_put_be32(pkt + 8u, MUX_V2_MAGIC_D2H);
	rw_put_be16(pkt + 12u, st->dev_tx_seq++);
	rw_put_be16(pkt + 14u, st->dev_rx_seq);

	uint8_t *t = pkt + 16u;
	rw_put_be16(t + 0u, dev_port);
	rw_put_be16(t + 2u, host_port);
	rw_put_be32(t + 4u, seq_num);
	rw_put_be32(t + 8u, ack_num);
	t[12u] = 0x50u;
	t[13u] = (uint8_t)MUX_TCP_RST;
	rw_put_be16(t + 14u, 0u);
	rw_put_be16(t + 16u, 0u);
	rw_put_be16(t + 18u, 0u);
	RWMUXD_LOG("TCP D2H RST hport=%u dport=%u seq=%u ack=%u\n",
	           (unsigned)host_port, (unsigned)dev_port,
	           (unsigned)seq_num, (unsigned)ack_num);
	(void)send_mux_raw(st, pkt, sizeof(pkt));
}

static struct rwmuxd_conn *find_conn(struct rwmuxd_state *st, uint16_t host_port, uint16_t dev_port)
{
	for (size_t i = 0u; i < RWMUXD_MAX_CONNS; i++) {
		struct rwmuxd_conn *c = &st->conns[i];
		if (c->state != CONN_FREE && c->host_port == host_port && c->dev_port == dev_port) {
			return c;
		}
	}
	return NULL;
}

static struct rwmuxd_conn *alloc_conn(struct rwmuxd_state *st)
{
	for (size_t i = 0u; i < RWMUXD_MAX_CONNS; i++) {
		if (st->conns[i].state == CONN_FREE) {
			return &st->conns[i];
		}
	}
	return NULL;
}

static int drain_to_sock(struct rwmuxd_state *st, struct rwmuxd_conn *c)
{
	uint32_t prev_avail = RWMUXD_TCP_RXBUF - c->to_sock_len;
	while (c->to_sock_len > 0u) {
		int flags = 0;
#ifdef MSG_NOSIGNAL
		flags |= MSG_NOSIGNAL;
#endif
		ssize_t n = send(c->sock_fd, c->to_sock, c->to_sock_len, flags);
		if (n > 0) {
			size_t sent = (size_t)n;
			if (sent < c->to_sock_len) {
				memmove(c->to_sock, c->to_sock + sent, c->to_sock_len - sent);
			}
			c->to_sock_len -= (uint32_t)sent;
		} else if (n < 0 && errno == EINTR) {
			continue;
		} else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
			break;
		} else {
			return -1;
		}
	}
	if (c->to_sock_len == 0u && c->fin_from_host) {
		(void)shutdown(c->sock_fd, SHUT_WR);
	}
	uint32_t new_avail = RWMUXD_TCP_RXBUF - c->to_sock_len;
	if ((c->win_stalled || (prev_avail >> 8) == 0u) && new_avail >= 16384u) {
		(void)send_tcp_seg(st, c, MUX_TCP_ACK, NULL, 0u);
	}
	return 0;
}

static void handle_version_pkt(struct rwmuxd_state *st, const uint8_t *p, uint32_t len)
{
	if (len < 20u) {
		return;
	}
	for (size_t i = 0u; i < RWMUXD_MAX_CONNS; i++) {
		conn_close(&st->conns[i]);
	}
	uint32_t major = rw_be32(p + 8u);
	uint32_t minor = rw_be32(p + 12u);
	(void)minor;
	uint32_t reply_ver = (major == 1u) ? 1u : 2u;
	st->v2_active = (reply_ver >= 2u) ? 1u : 0u;
	st->dev_tx_seq = 0u;
	st->dev_rx_seq = 0xffffu;
	uint8_t reply[20];
	rw_put_be32(reply + 0u, MUX_PROTO_VERSION);
	rw_put_be32(reply + 4u, (uint32_t)sizeof(reply));
	rw_put_be32(reply + 8u, reply_ver);
	rw_put_be32(reply + 12u, 0u);
	rw_put_be32(reply + 16u, 0u);
	RWMUXD_LOG("VERSION req major=%u minor=%u -> reply %u (tx=0 rx=0xffff)\n",
	           (unsigned)major, (unsigned)minor, (unsigned)reply_ver);
	(void)send_mux_raw(st, reply, sizeof(reply));
	notify_host_connected(st);
}

static void handle_tcp_pkt(struct rwmuxd_state *st, const uint8_t *p, uint32_t len)
{
	if (len < 16u + 20u) {
		return;
	}
	const uint8_t *t = p + 16u;
	uint32_t rem = len - 16u;
	uint16_t host_port = rw_be16(t + 0u);
	uint16_t dev_port = rw_be16(t + 2u);
	uint32_t seq = rw_be32(t + 4u);
	uint32_t ack = rw_be32(t + 8u);
	uint32_t tcp_hdr_len = (uint32_t)((t[12u] >> 4) & 0x0fu) * 4u;
	uint8_t  flags = t[13u];
	uint32_t win = ((uint32_t)rw_be16(t + 14u)) << 8;

	if (tcp_hdr_len < 20u || tcp_hdr_len > rem) {
		return;
	}
	const uint8_t *payload = t + tcp_hdr_len;
	uint32_t payload_len = rem - tcp_hdr_len;

	struct rwmuxd_conn *c = find_conn(st, host_port, dev_port);

	if (flags & MUX_TCP_RST) {
		RWMUXD_LOG("TCP RST hport=%u dport=%u seq=%u found=%d\n",
		           (unsigned)host_port, (unsigned)dev_port, (unsigned)seq, c ? 1 : 0);
		if (c) {
			conn_close(c);
		}
		return;
	}

	if (flags & MUX_TCP_SYN) {
		if (c) {
			RWMUXD_LOG("TCP CLOSE(re-SYN) hport=%u dport=%u\n",
			           (unsigned)host_port, (unsigned)dev_port);
			conn_close(c);
		}
		c = alloc_conn(st);
		if (!c) {
			RWMUXD_LOG("TCP SYN hport=%u dport=%u seq=%u win=%u -> table full\n",
			           (unsigned)host_port, (unsigned)dev_port, (unsigned)seq, (unsigned)win);
			send_rst(st, host_port, dev_port, 0u, seq + 1u);
			return;
		}
		int fd = socket(AF_INET, SOCK_STREAM, 0);
		if (fd < 0) {
			RWMUXD_LOG("TCP SYN hport=%u dport=%u -> socket errno=%d\n",
			           (unsigned)host_port, (unsigned)dev_port, errno);
			send_rst(st, host_port, dev_port, 0u, seq + 1u);
			return;
		}
		int one = 1;
		(void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
		(void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
		int fl = fcntl(fd, F_GETFL, 0);
		if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) != 0) {
			close(fd);
			send_rst(st, host_port, dev_port, 0u, seq + 1u);
			return;
		}
		struct sockaddr_in sa;
		memset(&sa, 0, sizeof(sa));
		sa.sin_family = AF_INET;
		sa.sin_addr.s_addr = st->io->target_ipv4_net ? st->io->target_ipv4_net : htonl(INADDR_LOOPBACK);
		sa.sin_port = htons(dev_port);

		int crc = connect(fd, (const struct sockaddr *)&sa, sizeof(sa));
		int cerr = (crc != 0) ? errno : 0;
		RWMUXD_LOG("TCP SYN hport=%u dport=%u seq=%u win=%u -> connect rc=%d errno=%d\n",
		           (unsigned)host_port, (unsigned)dev_port, (unsigned)seq, (unsigned)win,
		           crc, cerr);
		if (crc != 0 && cerr != EINPROGRESS) {
			close(fd);
			send_rst(st, host_port, dev_port, 0u, seq + 1u);
			return;
		}
		memset(c, 0, sizeof(*c));
		c->sock_fd = fd;
		c->host_port = host_port;
		c->dev_port = dev_port;
		c->host_seq = seq + 1u;
		c->dev_seq = RWMUXD_INIT_DEV_SEQ;
		c->host_ack = c->dev_seq;
		c->host_win = win ? win : 65536u;
		if (crc == 0) {
			c->state = CONN_ESTABLISHED;
			(void)send_tcp_seg(st, c, (uint8_t)(MUX_TCP_SYN | MUX_TCP_ACK), NULL, 0u);
		} else {
			c->state = CONN_SYN_CONNECTING;
		}
		return;
	}

	if (!c) {
		send_rst(st, host_port, dev_port, ack,
		         seq + payload_len + ((flags & MUX_TCP_FIN) ? 1u : 0u));
		return;
	}

	if (flags & MUX_TCP_ACK) {
		if (!seq_lt(ack, c->host_ack) && !seq_lt(c->dev_seq, ack)) {
			c->host_ack = ack;
		}
		c->host_win = win;
	}

	bool ack_needed = false;
	if (payload_len > 0u) {
		if (c->log_h2d_cnt < 3u) {
			c->log_h2d_cnt++;
			RWMUXD_LOG("TCP H2D hport=%u dport=%u seq=%u ack=%u flags=0x%02x len=%u win=%u\n",
			           (unsigned)host_port, (unsigned)dev_port, (unsigned)seq,
			           (unsigned)ack, (unsigned)flags, (unsigned)payload_len, (unsigned)win);
		}
		int32_t diff = (int32_t)(c->host_seq - seq);
		if (diff >= 0) {
			uint32_t skip = (uint32_t)diff;
			if (skip < payload_len) {
				const uint8_t *fresh = payload + skip;
				uint32_t fresh_len = payload_len - skip;
				uint32_t room = RWMUXD_TCP_RXBUF - c->to_sock_len;
				uint32_t take = fresh_len < room ? fresh_len : room;
				if (take > 0u) {
					memcpy(c->to_sock + c->to_sock_len, fresh, take);
					c->to_sock_len += take;
					c->host_seq += take;
				}
			}
			ack_needed = true;
		} else {
			/* Out-of-order future segment: re-ACK current host_seq without advancing. */
			ack_needed = true;
		}
	}

	if ((flags & MUX_TCP_FIN) && !c->fin_from_host) {
		RWMUXD_LOG("TCP FIN hport=%u dport=%u seq=%u len=%u\n",
		           (unsigned)host_port, (unsigned)dev_port, (unsigned)seq, (unsigned)payload_len);
		if (seq + payload_len == c->host_seq) {
			c->host_seq += 1u;
			c->fin_from_host = 1u;
			ack_needed = true;
		}
	}

	if (c->state == CONN_ESTABLISHED && (c->to_sock_len > 0u || c->fin_from_host)) {
		if (drain_to_sock(st, c) != 0) {
			RWMUXD_LOG("TCP CLOSE(drain err) hport=%u dport=%u\n",
			           (unsigned)c->host_port, (unsigned)c->dev_port);
			send_rst(st, c->host_port, c->dev_port, c->dev_seq, c->host_seq);
			conn_close(c);
			return;
		}
	}

	if (ack_needed) {
		(void)send_tcp_seg(st, c, MUX_TCP_ACK, NULL, 0u);
	}

	if (c->fin_sent && c->fin_from_host && c->host_ack == c->dev_seq) {
		RWMUXD_LOG("TCP CLOSE(FIN+ACK) hport=%u dport=%u\n",
		           (unsigned)c->host_port, (unsigned)c->dev_port);
		conn_close(c);
	}
}

static void handle_v2_pkt(struct rwmuxd_state *st, const uint8_t *p, uint32_t len)
{
	uint32_t proto = rw_be32(p + 0u);
	uint16_t host_tx_seq = rw_be16(p + 12u);
	uint16_t host_rx_seq = rw_be16(p + 14u);
	(void)host_rx_seq;

	st->dev_rx_seq = host_tx_seq;
	st->v2_active = 1u;
	notify_host_connected(st);

	if (proto == MUX_PROTO_SETUP) {
		RWMUXD_LOG("SETUP/LOGLEVEL len=%u host_tx=%u host_rx=%u val=0x%02x\n",
		           (unsigned)len, (unsigned)host_tx_seq, (unsigned)host_rx_seq,
		           (unsigned)(len > 16u ? p[16u] : 0xffu));
		return;
	}
	if (proto == MUX_PROTO_TCP) {
		handle_tcp_pkt(st, p, len);
	} else {
		RWMUXD_LOG("UNKNOWN v2 proto=%u len=%u host_tx=%u host_rx=%u\n",
		           (unsigned)proto, (unsigned)len,
		           (unsigned)host_tx_seq, (unsigned)host_rx_seq);
	}
}

static void process_rx_stream(struct rwmuxd_state *st)
{
	while (st->rx_len >= 8u) {
		uint32_t proto = rw_be32(st->rx_buf + 0u);
		uint32_t pkt_len = rw_be32(st->rx_buf + 4u);

		if (proto == MUX_PROTO_VERSION && pkt_len == 20u) {
			if (st->rx_len < 20u) {
				break;
			}
			uint32_t major = rw_be32(st->rx_buf + 8u);
			uint32_t minor = rw_be32(st->rx_buf + 12u);
			uint32_t pad   = rw_be32(st->rx_buf + 16u);
			if (!st->v2_active ||
			    (major <= 4u && minor == 0u && pad == 0u)) {
				uint8_t vbuf[20];
				uint32_t rem = st->rx_len - pkt_len;
				memcpy(vbuf, st->rx_buf, 20u);
				if (st->v2_active) {
					RWMUXD_LOG("VERSION re-sync while v2_active=1 (major=%u)\n",
					           (unsigned)major);
				}
				if (rem > 0u) {
					memmove(st->rx_buf, st->rx_buf + pkt_len, rem);
				}
				st->rx_len = rem;
				handle_version_pkt(st, vbuf, 20u);
				continue;
			}
		}

		if (!st->v2_active && proto == MUX_PROTO_VERSION) {
			if (pkt_len < 8u || pkt_len > RWMUXD_MAX_PKT_BYTES) {
				st->rx_len = 0u;
				break;
			}
			if (st->rx_len < pkt_len) {
				break;
			}
			handle_version_pkt(st, st->rx_buf, pkt_len);
			if (st->rx_len > pkt_len) {
				memmove(st->rx_buf, st->rx_buf + pkt_len, st->rx_len - pkt_len);
			}
			st->rx_len -= pkt_len;
			continue;
		}

		if (st->rx_len < 16u) {
			break;
		}
		uint32_t magic = rw_be32(st->rx_buf + 8u);
		if (magic != MUX_V2_MAGIC_H2D || pkt_len < 16u || pkt_len > RWMUXD_MAX_PKT_BYTES) {
			/* Resync by scanning forward for 0xfeedface magic at offset >= 8. */
			size_t found_off = 0u;
			for (size_t off = 9u; off + 4u <= st->rx_len; off++) {
				if (rw_be32(st->rx_buf + off) == MUX_V2_MAGIC_H2D) {
					found_off = off - 8u;
					break;
				}
			}
			if (found_off > 0u && found_off < st->rx_len) {
				memmove(st->rx_buf, st->rx_buf + found_off, st->rx_len - found_off);
				st->rx_len -= (uint32_t)found_off;
			} else if (st->rx_len > 15u) {
				memmove(st->rx_buf, st->rx_buf + st->rx_len - 15u, 15u);
				st->rx_len = 15u;
			}
			continue;
		}
		if (st->rx_len < pkt_len) {
			break;
		}
		handle_v2_pkt(st, st->rx_buf, pkt_len);
		if (st->rx_len > pkt_len) {
			memmove(st->rx_buf, st->rx_buf + pkt_len, st->rx_len - pkt_len);
		}
		st->rx_len -= pkt_len;
	}
}

static int rwmuxd_run(struct rwmuxd_io *io)
{
	struct rwmuxd_state *st = (struct rwmuxd_state *)calloc(1u, sizeof(*st));
	if (!st) {
		return -1;
	}
	st->io = io;
	st->dev_rx_seq = 0xffffu;
	st->ipc_rd_fd = -1;
	st->ipc_wr_fd = -1;
	for (size_t i = 0u; i < RWMUXD_MAX_CONNS; i++) {
		st->conns[i].sock_fd = -1;
	}

	int sp[2] = { -1, -1 };
	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sp) != 0) {
		free(st);
		return -1;
	}
	st->ipc_rd_fd = sp[0];
	st->ipc_wr_fd = sp[1];
	(void)fcntl(st->ipc_rd_fd, F_SETFD, FD_CLOEXEC);
	(void)fcntl(st->ipc_wr_fd, F_SETFD, FD_CLOEXEC);

	pthread_t reader_th;
	if (pthread_create(&reader_th, NULL, usb_reader_thread, st) != 0) {
		close(st->ipc_rd_fd);
		close(st->ipc_wr_fd);
		free(st);
		return -1;
	}

	struct pollfd pfds[1u + RWMUXD_MAX_CONNS];
	size_t pfd_conn[1u + RWMUXD_MAX_CONNS];

	while (!io->stop_flag) {
		nfds_t nfds = 0u;
		pfds[nfds].fd = st->ipc_rd_fd;
		pfds[nfds].events = POLLIN;
		pfds[nfds].revents = 0;
		pfd_conn[nfds] = SIZE_MAX;
		nfds++;

		for (size_t i = 0u; i < RWMUXD_MAX_CONNS; i++) {
			struct rwmuxd_conn *c = &st->conns[i];
			short ev = 0;
			if (c->state == CONN_FREE || c->sock_fd < 0) {
				continue;
			}
			if (c->state == CONN_SYN_CONNECTING) {
				ev = POLLOUT;
			} else {
				uint32_t in_flight = (uint32_t)(c->dev_seq - c->host_ack);
				if (c->to_sock_len > 0u) {
					ev |= POLLOUT;
				}
				if (!c->fin_sent && c->host_win > in_flight) {
					ev |= POLLIN;
				}
			}
			if (ev == 0) {
				continue;
			}
			pfds[nfds].fd = c->sock_fd;
			pfds[nfds].events = ev;
			pfds[nfds].revents = 0;
			pfd_conn[nfds] = i;
			nfds++;
		}

		int pr = poll(pfds, nfds, -1);
		if (pr < 0) {
			if (errno == EINTR) continue;
			break;
		}

		if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
			uint32_t ipc_hdr[2];
			int rc = ipc_read_exact(st->ipc_rd_fd, ipc_hdr, sizeof(ipc_hdr));
			if (rc <= 0) {
				break;
			}
			if (ipc_hdr[0] == IPC_KIND_RESET) {
				RWMUXD_LOG("IPC_KIND_RESET\n");
				reset_all_conns(st, true);
			} else if (ipc_hdr[0] == IPC_KIND_DATA) {
				uint32_t n = ipc_hdr[1];
				uint32_t left = n;
				while (left > 0u) {
					uint32_t cap = RWMUXD_RX_STREAM_CAP - st->rx_len;
					if (cap == 0u) {
						st->rx_len = 0u;
						cap = RWMUXD_RX_STREAM_CAP;
					}
					uint32_t chunk = left < cap ? left : cap;
					if (ipc_read_exact(st->ipc_rd_fd, st->rx_buf + st->rx_len, chunk) <= 0) {
						left = 0u;
						io->stop_flag = 1;
						break;
					}
					st->rx_len += chunk;
					left -= chunk;
					process_rx_stream(st);
				}
			}
		}

		for (nfds_t pi = 1u; pi < nfds; pi++) {
			size_t ci = pfd_conn[pi];
			struct rwmuxd_conn *c = &st->conns[ci];
			short rev = pfds[pi].revents;
			if (c->state == CONN_FREE || c->sock_fd < 0 || rev == 0) {
				continue;
			}
			if (c->state == CONN_SYN_CONNECTING) {
				int so_err = 0;
				socklen_t sl = sizeof(so_err);
				if (getsockopt(c->sock_fd, SOL_SOCKET, SO_ERROR, &so_err, &sl) != 0 ||
				    so_err != 0) {
					RWMUXD_LOG("TCP CLOSE(async connect err=%d) hport=%u dport=%u\n",
					           so_err, (unsigned)c->host_port, (unsigned)c->dev_port);
					send_rst(st, c->host_port, c->dev_port, c->dev_seq, c->host_seq);
					conn_close(c);
				} else {
					c->state = CONN_ESTABLISHED;
					(void)send_tcp_seg(st, c, (uint8_t)(MUX_TCP_SYN | MUX_TCP_ACK), NULL, 0u);
				}
				continue;
			}
			if ((rev & POLLOUT) && c->to_sock_len > 0u) {
				if (drain_to_sock(st, c) != 0) {
					send_rst(st, c->host_port, c->dev_port, c->dev_seq, c->host_seq);
					conn_close(c);
					continue;
				}
			}
			if ((pfds[pi].events & POLLIN) && !c->fin_sent &&
			    (rev & (POLLIN | POLLHUP | POLLERR))) {
				uint32_t in_flight = (uint32_t)(c->dev_seq - c->host_ack);
				uint32_t wnd_allow = (c->host_win > in_flight) ? (c->host_win - in_flight) : 0u;
				if (wnd_allow > RWMUXD_USB_TX_CHUNK) {
					wnd_allow = RWMUXD_USB_TX_CHUNK;
				}
				if (wnd_allow == 0u) {
					continue;
				}
				uint8_t sbuf[RWMUXD_USB_TX_CHUNK];
				ssize_t rn = recv(c->sock_fd, sbuf, (size_t)wnd_allow, 0);
				if (rn > 0) {
					(void)send_tcp_seg(st, c, (uint8_t)MUX_TCP_ACK,
					                   sbuf, (size_t)rn);
				} else if (rn == 0) {
					RWMUXD_LOG("TCP CLOSE(sock EOF) hport=%u dport=%u\n",
					           (unsigned)c->host_port, (unsigned)c->dev_port);
					send_rst(st, c->host_port, c->dev_port, c->dev_seq, c->host_seq);
					conn_close(c);
				} else if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
					send_rst(st, c->host_port, c->dev_port, c->dev_seq, c->host_seq);
					conn_close(c);
				}
			} else if (rev & POLLERR) {
				send_rst(st, c->host_port, c->dev_port, c->dev_seq, c->host_seq);
				conn_close(c);
			}
		}
	}

	reset_all_conns(st, true);
	pthread_join(reader_th, NULL);
	close(st->ipc_rd_fd);
	free(st);
	return 0;
}

#ifndef RWMUXD_HOST_TEST

struct dev_io_ctx {
	int fd;
	uint32_t cached_mps;
};

static ssize_t dev_usb_read(void *ctx, void *buf, size_t len)
{
	struct dev_io_ctx *dc = (struct dev_io_ctx *)ctx;
	return read(dc->fd, buf, len);
}

static int dev_usb_write_all(void *ctx, const void *buf, size_t len, uint32_t max_packet)
{
	struct dev_io_ctx *dc = (struct dev_io_ctx *)ctx;
	const uint8_t *p = (const uint8_t *)buf;
	size_t off = 0u;
	while (off < len) {
		ssize_t n = write(dc->fd, p + off, len - off);
		if (n > 0) {
			off += (size_t)n;
		} else if (n < 0 && errno == EINTR) {
			continue;
		} else {
			int werr = errno;
			RWMUXD_LOG("dev_usb_write_all write failed len=%zu off=%zu errno=%d\n",
			           len, off, werr);
			return -1;
		}
	}
	struct rwmux_tx_sync_req req;
	req.send_zlp = (len > 0u && max_packet > 0u && (len % max_packet) == 0u) ? 1u : 0u;
	req.timeout_ms = 2000u;
	if (ioctl(dc->fd, RWMUX_IOC_TX_SYNC, &req) != 0) {
		int ierr = errno;
		RWMUXD_LOG("dev_usb_write_all TX_SYNC failed len=%zu zlp=%u errno=%d\n",
		           len, (unsigned)req.send_zlp, ierr);
		return -1;
	}
	return 0;
}

static void dev_notify_host(void *ctx, int connected)
{
	struct dev_io_ctx *dc = (struct dev_io_ctx *)ctx;
	uint32_t conn = connected ? 1u : 0u;
	(void)ioctl(dc->fd, RWMUX_IOC_NOTIFY_HOST, &conn);
}

static uint32_t dev_get_mps(void *ctx)
{
	struct dev_io_ctx *dc = (struct dev_io_ctx *)ctx;
	if (dc->cached_mps > 0u) {
		return dc->cached_mps;
	}
	struct rwmux_status st;
	if (ioctl(dc->fd, RWMUX_IOC_STATUS, &st) == 0 && st.max_packet > 0u) {
		dc->cached_mps = st.max_packet;
		return st.max_packet;
	}
	return 512u;
}

static int cli_set_apple_serial_sysctl(const char *serial)
{
	return sysctlbyname("hw.nx789j_usb_apple_serial", NULL, NULL,
	                    (void *)serial, strlen(serial) + 1u);
}

static int cli_set_mode_sysctl(int mode)
{
	int val = mode;
	return sysctlbyname("hw.nx789j_usb_mode", NULL, NULL, &val, sizeof(val));
}

static int cli_run(const char *cmd)
{
	if (!cmd || strcmp(cmd, "status") == 0) {
		int mode = 0;
		size_t msz = sizeof(mode);
		char stats[256];
		size_t ssz = sizeof(stats);
		struct stat sb;
		int persist = (stat(RWMUXD_PERSIST_FLAG, &sb) == 0) ? 1 : 0;

		if (sysctlbyname("hw.nx789j_usb_mode", &mode, &msz, NULL, 0) != 0) {
			fprintf(stderr, "usbmode: sysctl hw.nx789j_usb_mode failed: %s\n", strerror(errno));
			return 1;
		}
		stats[0] = '\0';
		if (sysctlbyname("hw.nx789j_usb_mux_stats", stats, &ssz, NULL, 0) != 0) {
			snprintf(stats, sizeof(stats), "unavailable");
		}
		printf("mode=%s (%d) persist=%d\n%s\n",
		       (mode == (int)RWMUX_MODE_APPLE) ? "apple" : "debug", mode, persist, stats);
		return 0;
	}
	if (strcmp(cmd, "apple") == 0 || strcmp(cmd, "persist-on") == 0) {
		char serial[48];
		query_device_serial(serial);
		(void)cli_set_apple_serial_sysctl(serial);
		if (strcmp(cmd, "persist-on") == 0) {
			(void)mkdir(RWMUXD_PERSIST_DIR, 0755);
			int pfd = open(RWMUXD_PERSIST_FLAG, O_CREAT | O_WRONLY | O_TRUNC, 0644);
			if (pfd >= 0) {
				(void)write(pfd, "1\n", 2u);
				close(pfd);
			}
		}
		if (cli_set_mode_sysctl((int)RWMUX_MODE_APPLE) != 0) {
			fprintf(stderr, "usbmode: switch to apple failed: %s\n", strerror(errno));
			return 1;
		}
		printf("usbmode: switched to Apple USB Mode (0x05AC:0x12A8 serial=%s)\n", serial);
		return 0;
	}
	if (strcmp(cmd, "debug") == 0 || strcmp(cmd, "persist-off") == 0) {
		if (strcmp(cmd, "persist-off") == 0) {
			(void)unlink(RWMUXD_PERSIST_FLAG);
		}
		if (cli_set_mode_sysctl((int)RWMUX_MODE_DEBUG) != 0) {
			fprintf(stderr, "usbmode: switch to debug failed: %s\n", strerror(errno));
			return 1;
		}
		printf("usbmode: switched to Debug USB Mode (0x1209:0x316E)\n");
		return 0;
	}
	fprintf(stderr, "Usage: usbmode <status|apple|debug|persist-on|persist-off>\n");
	return 2;
}

int main(int argc, char **argv)
{
	const char *slash = (argc > 0 && argv[0]) ? strrchr(argv[0], '/') : NULL;
	const char *base = slash ? (slash + 1) : (argc > 0 && argv[0] ? argv[0] : "redwood_usbmuxd");

	if (strcmp(base, "usbmode") == 0) {
		return cli_run(argc >= 2 ? argv[1] : "status");
	}
	if (argc >= 2 && strcmp(argv[1], "--mode") == 0) {
		return cli_run(argc >= 3 ? argv[2] : "status");
	}

	signal(SIGPIPE, SIG_IGN);
	(void)setvbuf(stderr, NULL, _IOLBF, 0);

	int fd = open(RWMUXD_DEV_PATH, O_RDWR | O_CLOEXEC);
	if (fd < 0) {
		fprintf(stderr, "redwood_usbmuxd: open(%s) failed: %s\n",
		        RWMUXD_DEV_PATH, strerror(errno));
		return 1;
	}

	struct rwmux_serial_req sreq;
	memset(&sreq, 0, sizeof(sreq));
	query_device_serial(sreq.serial);
	(void)ioctl(fd, RWMUX_IOC_SET_SERIAL, &sreq);
	g_muxd_debug = (access("/private/var/hakios/.usbmuxd_debug", F_OK) == 0);
	RWMUXD_LOG("started fd=%d serial=%s\n", fd, sreq.serial);

	struct stat sb;
	if (stat(RWMUXD_PERSIST_FLAG, &sb) == 0) {
		uint32_t m = RWMUX_MODE_APPLE;
		(void)ioctl(fd, RWMUX_IOC_SET_MODE, &m);
	}

	struct dev_io_ctx dc = { .fd = fd, .cached_mps = 0u };
	{
		struct rwmux_status rst;
		if (ioctl(fd, RWMUX_IOC_STATUS, &rst) == 0 && rst.max_packet > 0u) {
			dc.cached_mps = rst.max_packet;
		}
	}
	struct rwmuxd_io io;
	memset(&io, 0, sizeof(io));
	io.ctx = &dc;
	io.usb_read = dev_usb_read;
	io.usb_write_all = dev_usb_write_all;
	io.notify_host = dev_notify_host;
	io.get_mps = dev_get_mps;
	io.target_ipv4_net = htonl(INADDR_LOOPBACK);

	int rc = rwmuxd_run(&io);
	close(fd);
	return rc == 0 ? 0 : 1;
}

#endif /* !RWMUXD_HOST_TEST */
