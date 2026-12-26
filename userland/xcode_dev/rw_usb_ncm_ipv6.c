/*
 * rw_usb_ncm_ipv6.c -- Bring up IPv6 link-local (fe80::) on USB CDC-NCM en1
 * in Apple USB Mode 1 so macOS/iOS remoted can establish CoreDevice RemoteXPC
 * tunnels without adding any default route (en0/pdp_ip0 untouched).
 *
 * Zero PrivateFrameworks static linkage (libSystem.B.dylib only).
 */
#if defined(__linux__) && !defined(_DEFAULT_SOURCE)
#define _DEFAULT_SOURCE
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __APPLE__
struct rw_in6_addrlifetime {
	time_t    ia6t_expire;
	time_t    ia6t_preferred;
	uint32_t  ia6t_vltime;
	uint32_t  ia6t_pltime;
};

struct rw_in6_aliasreq {
	char                        ifra_name[IFNAMSIZ];
	struct sockaddr_in6         ifra_addr;
	struct sockaddr_in6         ifra_dstaddr;
	struct sockaddr_in6         ifra_prefixmask;
	int                         ifra_flags;
	struct rw_in6_addrlifetime  ifra_lifetime;
};

#define RW_SIOCPROTOATTACH_IN6 _IOWR('i', 110, struct rw_in6_aliasreq)
#define RW_SIOCLL_START        _IOWR('i', 130, struct rw_in6_aliasreq)

static int rw_spawn_wait(const char *bin, char *const argv[]) {
	char *const envp[] = { "PATH=/sbin:/usr/sbin:/bin:/usr/bin", NULL };
	pid_t pid = -1;
	int rc = posix_spawn(&pid, bin, NULL, NULL, argv, envp);
	if (rc != 0 || pid <= 0) {
		return -1;
	}
	int status = 0;
	while (waitpid(pid, &status, 0) < 0) {
		if (errno != EINTR) {
			return -1;
		}
	}
	return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
#endif

static bool iface_has_linklocal_v6(const char *ifname, char out_ip[INET6_ADDRSTRLEN]) {
	struct ifaddrs *ifap = NULL;
	bool found = false;
	if (getifaddrs(&ifap) != 0 || ifap == NULL) {
		return false;
	}
	for (struct ifaddrs *p = ifap; p != NULL; p = p->ifa_next) {
		if (p->ifa_name == NULL || strcmp(p->ifa_name, ifname) != 0) {
			continue;
		}
		if (p->ifa_addr == NULL || p->ifa_addr->sa_family != AF_INET6) {
			continue;
		}
		const struct sockaddr_in6 *s6 = (const struct sockaddr_in6 *)p->ifa_addr;
		if (s6->sin6_addr.s6_addr[0] == 0xFEu && (s6->sin6_addr.s6_addr[1] & 0xC0u) == 0x80u) {
			if (out_ip != NULL) {
				inet_ntop(AF_INET6, &s6->sin6_addr, out_ip, INET6_ADDRSTRLEN);
			}
			found = true;
			break;
		}
	}
	freeifaddrs(ifap);
	return found;
}

int main(int argc, char **argv) {
	const char *ifname = (argc >= 2 && argv[1] != NULL && argv[1][0] != '\0') ? argv[1] : "en1";
	if (if_nametoindex(ifname) == 0) {
		printf("rw-usb-ncm-ipv6: %s not present (OK for Mode 0)\n", ifname);
		return 0;
	}

	char ipbuf[INET6_ADDRSTRLEN];
	memset(ipbuf, 0, sizeof(ipbuf));
	if (iface_has_linklocal_v6(ifname, ipbuf)) {
		printf("rw-usb-ncm-ipv6: %s already has %s\n", ifname, ipbuf);
		return 0;
	}

#ifdef __APPLE__
	int s4 = socket(AF_INET, SOCK_DGRAM, 0);
	if (s4 >= 0) {
		struct ifreq ifr;
		memset(&ifr, 0, sizeof(ifr));
		strlcpy(ifr.ifr_name, ifname, sizeof(ifr.ifr_name));
		if (ioctl(s4, SIOCGIFFLAGS, &ifr) == 0) {
			ifr.ifr_flags |= (short)IFF_UP;
			(void)ioctl(s4, SIOCSIFFLAGS, &ifr);
		}
		close(s4);
	}

	int s6 = socket(AF_INET6, SOCK_DGRAM, 0);
	if (s6 >= 0) {
		struct rw_in6_aliasreq in6ra;
		memset(&in6ra, 0, sizeof(in6ra));
		strlcpy(in6ra.ifra_name, ifname, sizeof(in6ra.ifra_name));
		int rc_att = ioctl(s6, RW_SIOCPROTOATTACH_IN6, &in6ra);
		int e_att = (rc_att < 0) ? errno : 0;

		memset(&in6ra, 0, sizeof(in6ra));
		strlcpy(in6ra.ifra_name, ifname, sizeof(in6ra.ifra_name));
		int rc_ll = ioctl(s6, RW_SIOCLL_START, &in6ra);
		int e_ll = (rc_ll < 0) ? errno : 0;
		close(s6);
		if (rc_att == 0 || e_att == EEXIST || rc_ll == 0 || e_ll == EEXIST) {
			printf("rw-usb-ncm-ipv6: %s attach=%d(err=%d) ll_start=%d(err=%d)\n",
			       ifname, rc_att, e_att, rc_ll, e_ll);
		}
	}

	if (!iface_has_linklocal_v6(ifname, ipbuf)) {
		if (access("/sbin/ifconfig", X_OK) == 0) {
			char *argv_if[] = { "/sbin/ifconfig", (char *)ifname, "inet6", "-ifdisabled", NULL };
			(void)rw_spawn_wait("/sbin/ifconfig", argv_if);
			char *argv_up[] = { "/sbin/ifconfig", (char *)ifname, "up", NULL };
			(void)rw_spawn_wait("/sbin/ifconfig", argv_up);
		}
		if (access("/usr/sbin/ipconfig", X_OK) == 0) {
			char *argv_ip[] = { "/usr/sbin/ipconfig", "set", (char *)ifname, "AUTOMATIC-V6", NULL };
			(void)rw_spawn_wait("/usr/sbin/ipconfig", argv_ip);
		}
	}
#endif

	if (iface_has_linklocal_v6(ifname, ipbuf)) {
		printf("rw-usb-ncm-ipv6: %s ready %s\n", ifname, ipbuf);
		return 0;
	}
	printf("rw-usb-ncm-ipv6: %s link-local pending (check Mode 1 & apple_ncm=1)\n", ifname);
	return 1;
}
