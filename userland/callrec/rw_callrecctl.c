/*
 * rw_callrecctl.c -- CLI controller for Redwood Phase 1 pure-userland auto call recorder
 *
 * Commands:
 *   status
 *   enable
 *   disable
 *   app <phone|wechat|qq|wecom|dingtalk|feishu|all> <0|1>
 *   mode <stereo|mono>
 *   list
 *   delete <file>
 *   selftest
 */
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
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "rw_callrec_ring.h"
#include "rw_callrec_core.h"

static void
usage(const char *prog)
{
	fprintf(stderr,
	    "Usage: %s <command>\n"
	    "  status\n"
	    "  enable\n"
	    "  disable\n"
	    "  app <phone|wechat|qq|wecom|dingtalk|feishu|all> <0|1>\n"
	    "  mode <stereo|mono>\n"
	    "  retention <0..3650>\n"
	    "  min-duration <1..3600>\n"
	    "  manual-start\n"
	    "  manual-stop\n"
	    "  gc\n"
	    "  list\n"
	    "  delete <file>\n"
	    "  selftest\n",
	    prog);
}

static void
print_shm_status(void)
{
	int fd = open(RW_CALLREC_SHM_PATH, O_RDONLY);
	if (fd < 0) {
		printf("shm: not present (%s: %s)\n", RW_CALLREC_SHM_PATH, strerror(errno));
		return;
	}
	struct stat st;
	if (fstat(fd, &st) != 0 || st.st_size < (off_t)RW_CALLREC_SHM_SIZE) {
		printf("shm: invalid size %lld (expected >= %zu)\n",
		    (long long)st.st_size, (size_t)RW_CALLREC_SHM_SIZE);
		close(fd);
		return;
	}
	const struct rw_callrec_shm *shm = (const struct rw_callrec_shm *)mmap(
	    NULL, RW_CALLREC_SHM_SIZE, PROT_READ, MAP_SHARED, fd, 0);
	close(fd);
	if (shm == MAP_FAILED) {
		printf("shm: mmap failed (%s)\n", strerror(errno));
		return;
	}
	printf("shm_valid=%d armed=%u session_gen=%u manual_req=%u live_state=%u\n",
	    rw_callrec_shm_valid(shm) ? 1 : 0,
	    __atomic_load_n(&shm->armed, __ATOMIC_ACQUIRE),
	    __atomic_load_n(&shm->session_gen, __ATOMIC_ACQUIRE),
	    __atomic_load_n(&shm->manual_req, __ATOMIC_ACQUIRE),
	    __atomic_load_n(&shm->live_state, __ATOMIC_ACQUIRE));
	printf("audio: rx_running=%u tx_running=%u tx_decim=%u route=%u voice_mode=%u siri_susp=%u rx_ref=%u\n",
	    __atomic_load_n(&shm->rx_running, __ATOMIC_ACQUIRE),
	    __atomic_load_n(&shm->tx_running, __ATOMIC_ACQUIRE),
	    __atomic_load_n(&shm->tx_decim, __ATOMIC_ACQUIRE),
	    __atomic_load_n(&shm->active_route, __ATOMIC_ACQUIRE),
	    __atomic_load_n(&shm->active_voice_mode, __ATOMIC_ACQUIRE),
	    __atomic_load_n(&shm->siri_suspended, __ATOMIC_ACQUIRE),
	    __atomic_load_n(&shm->rx_ref_active, __ATOMIC_ACQUIRE));
	printf("rings: rx_head=%llu rx_tail=%llu rx_drops=%llu tx_head=%llu tx_tail=%llu tx_drops=%llu\n",
	    (unsigned long long)__atomic_load_n(&shm->rx_head, __ATOMIC_ACQUIRE),
	    (unsigned long long)__atomic_load_n(&shm->rx_tail, __ATOMIC_ACQUIRE),
	    (unsigned long long)__atomic_load_n(&shm->rx_drops, __ATOMIC_ACQUIRE),
	    (unsigned long long)__atomic_load_n(&shm->tx_head, __ATOMIC_ACQUIRE),
	    (unsigned long long)__atomic_load_n(&shm->tx_tail, __ATOMIC_ACQUIRE),
	    (unsigned long long)__atomic_load_n(&shm->tx_drops, __ATOMIC_ACQUIRE));
	printf("heartbeats: plugin=%llu consumer=%llu\n",
	    (unsigned long long)__atomic_load_n(&shm->plugin_heartbeat, __ATOMIC_ACQUIRE),
	    (unsigned long long)__atomic_load_n(&shm->consumer_heartbeat, __ATOMIC_ACQUIRE));
	munmap((void *)shm, RW_CALLREC_SHM_SIZE);
}

static int
cmd_status(void)
{
	struct rw_callrec_config cfg;
	bool loaded = rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
	printf("config: %s (%s)\n", RW_CALLREC_CONF_PATH, loaded ? "loaded" : "default");
	char buf[1024];
	if (rw_callrec_config_format(&cfg, buf, sizeof(buf)) > 0) {
		fputs(buf, stdout);
	}
	print_shm_status();
	return 0;
}

static int
ensure_conf_parent(void)
{
	if (mkdir("/private/var/hakios", 0755) != 0 && errno != EEXIST) {
		fprintf(stderr, "mkdir(/private/var/hakios) failed: %s\n", strerror(errno));
		return -1;
	}
	return 0;
}

static int
save_config_or_die(const struct rw_callrec_config *cfg)
{
	if (ensure_conf_parent() != 0) {
		return 1;
	}
	if (!rw_callrec_config_save(cfg, RW_CALLREC_CONF_PATH)) {
		fprintf(stderr, "failed to save %s: %s\n", RW_CALLREC_CONF_PATH, strerror(errno));
		return 1;
	}
	return 0;
}

static int
cmd_list(void)
{
	struct rw_callrec_config cfg;
	rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
	const char *dir = cfg.output_dir[0] ? cfg.output_dir : RW_CALLREC_DEFAULT_DIR;
	DIR *dp = opendir(dir);
	if (dp == NULL) {
		printf("(no recordings directory: %s)\n", dir);
		return 0;
	}
	unsigned count = 0u;
	struct dirent *de;
	while ((de = readdir(dp)) != NULL) {
		if (!rw_callrec_is_safe_basename(de->d_name)) {
			continue;
		}
		char full[512];
		snprintf(full, sizeof(full), "%s/%s", dir, de->d_name);
		struct stat st;
		if (stat(full, &st) == 0 && S_ISREG(st.st_mode)) {
			printf("%10lld  %s\n", (long long)st.st_size, de->d_name);
			count++;
		}
	}
	closedir(dp);
	printf("total: %u file(s) in %s\n", count, dir);
	return 0;
}

static int
cmd_delete(const char *name)
{
	if (!rw_callrec_is_safe_basename(name)) {
		fprintf(stderr, "refusing unsafe filename: %s\n", name ? name : "(null)");
		return 1;
	}
	struct rw_callrec_config cfg;
	rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
	const char *dir = cfg.output_dir[0] ? cfg.output_dir : RW_CALLREC_DEFAULT_DIR;
	char full[512];
	int n = snprintf(full, sizeof(full), "%s/%s", dir, name);
	if (n <= 0 || (size_t)n >= sizeof(full)) {
		return 1;
	}
	if (unlink(full) != 0) {
		fprintf(stderr, "unlink(%s) failed: %s\n", full, strerror(errno));
		return 1;
	}
	printf("deleted: %s\n", name);
	return 0;
}

static int
cmd_selftest(void)
{
	struct rw_callrec_config cfg;
	rw_callrec_config_default(&cfg);
	if (cfg.enabled != 0) {
		fprintf(stderr, "FAIL: default enabled != 0\n");
		return 1;
	}
	if (rw_callrec_is_safe_basename("../evil.m4a") || rw_callrec_is_safe_basename("a/b.m4a")) {
		fprintf(stderr, "FAIL: unsafe basename accepted\n");
		return 1;
	}
	struct rw_callrec_shm *shm = (struct rw_callrec_shm *)calloc(1, sizeof(*shm));
	if (shm == NULL) {
		fprintf(stderr, "FAIL: calloc\n");
		return 1;
	}
	rw_callrec_shm_init(shm);
	rw_callrec_shm_arm(shm);

	int16_t rx_in[64 * 2];
	int16_t tx_in[64 * 4];
	for (int i = 0; i < 64; i++) {
		rx_in[2 * i] = (int16_t)(i * 100);
		rx_in[2 * i + 1] = (int16_t)(i * 100);
		tx_in[4 * i] = (int16_t)(-i * 50);
		tx_in[4 * i + 1] = tx_in[4 * i];
		tx_in[4 * i + 2] = tx_in[4 * i];
		tx_in[4 * i + 3] = tx_in[4 * i];
	}
	uint32_t wrx = rw_callrec_tap_rx_stereo(shm, rx_in, 64, false);
	uint32_t wtx = rw_callrec_tap_tx_codec4(shm, tx_in, 64, 1, 1);
	int16_t rx_out[64], tx_out[64];
	uint32_t rrx = rw_callrec_read_rx(shm, rx_out, 64);
	uint32_t rtx = rw_callrec_read_tx(shm, tx_out, 64);
	bool ok = (wrx == 64 && wtx == 64 && rrx == 64 && rtx == 64 &&
	           rx_out[17] == 1700 && tx_out[17] == -850 &&
	           shm->rx_drops == 0 && shm->tx_drops == 0);
	free(shm);
	if (!ok) {
		fprintf(stderr, "FAIL: ring loopback mismatch\n");
		return 1;
	}
	struct rw_callrec_fsm fsm;
	rw_callrec_fsm_init(&fsm);
	cfg.enabled = 1;
	struct rw_callrec_signals sig;
	memset(&sig, 0, sizeof(sig));
	sig.tx_running = 1;
	sig.tx_decim = 3;
	sig.voice_mode = RW_VOICE_NORMAL;
	if (rw_callrec_fsm_step(&fsm, &cfg, &sig) != RW_FSM_ACT_NONE) {
		fprintf(stderr, "FAIL: passive siri triggered recording\n");
		return 1;
	}
	printf("SELFTEST_PASS\n");
	print_shm_status();
	return 0;
}

static int
cmd_manual(uint32_t req)
{
	int fd = open(RW_CALLREC_SHM_PATH, O_RDWR);
	if (fd < 0) {
		fprintf(stderr, "open(%s) failed: %s\n", RW_CALLREC_SHM_PATH, strerror(errno));
		return 1;
	}
	struct stat st;
	if (fstat(fd, &st) != 0 || st.st_size < (off_t)RW_CALLREC_SHM_SIZE) {
		fprintf(stderr, "shm invalid size\n");
		close(fd);
		return 1;
	}
	struct rw_callrec_shm *shm = (struct rw_callrec_shm *)mmap(
	    NULL, RW_CALLREC_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	close(fd);
	if (shm == MAP_FAILED) {
		fprintf(stderr, "mmap failed: %s\n", strerror(errno));
		return 1;
	}
	if (!rw_callrec_shm_valid(shm)) {
		munmap(shm, RW_CALLREC_SHM_SIZE);
		fprintf(stderr, "shm invalid magic/version\n");
		return 1;
	}
	__atomic_store_n(&shm->manual_req, req ? 1u : 0u, __ATOMIC_RELEASE);
	munmap(shm, RW_CALLREC_SHM_SIZE);
	printf("manual_req=%u\n", req ? 1u : 0u);
	return 0;
}

static int
cmd_gc(void)
{
	struct rw_callrec_config cfg;
	rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
	if (cfg.retention_days == 0u) {
		printf("gc skipped (retention_days=0)\n");
		return 0;
	}
	const char *dir = cfg.output_dir[0] ? cfg.output_dir : RW_CALLREC_DEFAULT_DIR;
	DIR *dp = opendir(dir);
	if (dp == NULL) {
		printf("gc removed=0\n");
		return 0;
	}
	int64_t now_s = (int64_t)time(NULL);
	unsigned removed = 0u;
	struct dirent *de;
	while ((de = readdir(dp)) != NULL) {
		if (!rw_callrec_is_safe_basename(de->d_name)) continue;
		char full[512];
		int n = snprintf(full, sizeof(full), "%s/%s", dir, de->d_name);
		if (n <= 0 || (size_t)n >= sizeof(full)) continue;
		struct stat st;
		if (stat(full, &st) == 0 && S_ISREG(st.st_mode) &&
		    rw_callrec_gc_should_delete(de->d_name, (int64_t)st.st_mtime, now_s, cfg.retention_days)) {
			if (unlink(full) == 0) removed++;
		}
	}
	closedir(dp);
	printf("gc removed=%u\n", removed);
	return 0;
}

int
main(int argc, const char *argv[])
{
	if (argc < 2) {
		usage(argv[0]);
		return 1;
	}
	const char *cmd = argv[1];
	if (strcmp(cmd, "status") == 0) {
		return cmd_status();
	}
	if (strcmp(cmd, "list") == 0) {
		return cmd_list();
	}
	if (strcmp(cmd, "selftest") == 0) {
		return cmd_selftest();
	}
	/* Elevate to root when invoked via setuid-root (4755) for config/SHM/delete actions. */
	if (geteuid() == 0 && getuid() != 0) {
		(void)setuid(0);
	}
	if (strcmp(cmd, "enable") == 0 || strcmp(cmd, "disable") == 0) {
		struct rw_callrec_config cfg;
		rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
		cfg.enabled = (strcmp(cmd, "enable") == 0) ? 1 : 0;
		int rc = save_config_or_die(&cfg);
		if (rc == 0) {
			printf("enabled=%d\n", cfg.enabled);
		}
		return rc;
	}
	if (strcmp(cmd, "app") == 0) {
		if (argc < 4) {
			usage(argv[0]);
			return 1;
		}
		int val = 0;
		if (!rw_callrec_parse_bool(argv[3], &val)) {
			fprintf(stderr, "invalid value: %s (expected 0|1)\n", argv[3]);
			return 1;
		}
		struct rw_callrec_config cfg;
		rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
		if (strcmp(argv[2], "all") == 0) {
			cfg.app_mask = val ? RW_APP_MASK_ALL : 0u;
		} else {
			enum rw_callrec_app app = rw_callrec_app_from_name(argv[2]);
			if (app == RW_APP_NONE) {
				fprintf(stderr, "unknown app: %s\n", argv[2]);
				return 1;
			}
			if (val) {
				cfg.app_mask |= RW_APP_BIT(app);
			} else {
				cfg.app_mask &= ~RW_APP_BIT(app);
			}
		}
		int rc = save_config_or_die(&cfg);
		if (rc == 0) {
			printf("app %s=%d (mask=0x%x)\n", argv[2], val, cfg.app_mask);
		}
		return rc;
	}
	if (strcmp(cmd, "mode") == 0) {
		if (argc < 3) {
			usage(argv[0]);
			return 1;
		}
		struct rw_callrec_config cfg;
		rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
		if (strcmp(argv[2], "stereo") == 0) {
			cfg.stereo = 1;
		} else if (strcmp(argv[2], "mono") == 0) {
			cfg.stereo = 0;
		} else {
			fprintf(stderr, "invalid mode: %s (expected stereo|mono)\n", argv[2]);
			return 1;
		}
		int rc = save_config_or_die(&cfg);
		if (rc == 0) {
			printf("mode=%s\n", cfg.stereo ? "stereo" : "mono");
		}
		return rc;
	}
	if (strcmp(cmd, "retention") == 0) {
		if (argc < 3) {
			usage(argv[0]);
			return 1;
		}
		uint32_t days = 0;
		if (!rw_callrec_parse_u32(argv[2], 3650u, &days)) {
			fprintf(stderr, "invalid retention days: %s (expected 0..3650)\n", argv[2]);
			return 1;
		}
		struct rw_callrec_config cfg;
		rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
		cfg.retention_days = days;
		int rc = save_config_or_die(&cfg);
		if (rc == 0) {
			printf("retention_days=%u\n", cfg.retention_days);
		}
		return rc;
	}
	if (strcmp(cmd, "min-duration") == 0) {
		if (argc < 3) {
			usage(argv[0]);
			return 1;
		}
		uint32_t secs = 0;
		if (!rw_callrec_parse_u32(argv[2], 3600u, &secs) || secs < 1u) {
			fprintf(stderr, "invalid min-duration: %s (expected 1..3600)\n", argv[2]);
			return 1;
		}
		struct rw_callrec_config cfg;
		rw_callrec_config_load(&cfg, RW_CALLREC_CONF_PATH);
		cfg.min_duration_s = secs;
		int rc = save_config_or_die(&cfg);
		if (rc == 0) {
			printf("min_duration_s=%u\n", cfg.min_duration_s);
		}
		return rc;
	}
	if (strcmp(cmd, "manual-start") == 0) {
		return cmd_manual(1u);
	}
	if (strcmp(cmd, "manual-stop") == 0) {
		return cmd_manual(0u);
	}
	if (strcmp(cmd, "gc") == 0) {
		return cmd_gc();
	}
	if (strcmp(cmd, "delete") == 0) {
		if (argc < 3) {
			usage(argv[0]);
			return 1;
		}
		return cmd_delete(argv[2]);
	}
	usage(argv[0]);
	return 1;
}
