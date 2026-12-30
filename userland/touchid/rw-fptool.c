/*
 * rw-fptool -- Standalone arm64e userspace probe tool for NX789J Goodix GF95xx Touch ID T2.
 * Links libSystem only (0 PrivateFrameworks).
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include "../../patches/xnu-12377/added/bsd/dev/redwood_fingerprint.h"

static void
usage(const char *argv0)
{
	fprintf(stderr, "usage: %s <probe|km-test|capture [mode x y major]|mesa-status|mesa-list|mesa-delete-all|mesa-cancel|shutdown>\n", argv0);
}

int
main(int argc, char **argv)
{
	if (argc < 2) {
		usage(argv[0]);
		return 2;
	}
	int fd = open(RW_FP_DEV_PATH, O_RDWR);
	if (fd < 0) {
		perror("open " RW_FP_DEV_PATH);
		return 1;
	}

	const char *cmd = argv[1];
	int rc = 0;

	if (strcmp(cmd, "probe") == 0) {
		struct redwood_fp_ta_probe p;
		memset(&p, 0, sizeof(p));
		if (ioctl(fd, RW_FP_IOC_TA_PROBE, &p) != 0) {
			perror("RW_FP_IOC_TA_PROBE");
			printf("partial: loaded=%u name=%s step_failed=%u rc=%d km=%u hmac=%u wk=%u det=%u chip=%#x sinit=%u id0=%#x ainit=%u cali=%#x grp=%u enum=%u cnt=%u ops=%u/%u/%u/%u\n",
			    p.ta_loaded, p.ta_name, p.step_failed, p.rc, p.km_status, p.hmac_gf_err,
			    p.wakeup_gf_err, p.detect_gf_err, p.chip_type, p.sensor_init_gf_err,
			    p.sensor_id_raw, p.algo_init_gf_err, p.cali_state, p.group_gf_err,
			    p.enum_gf_err, p.template_count, p.fs_ops, p.gpfs_ops, p.rpmb_ops, p.time_ops);
			rc = 1;
		} else {
			printf("PROBE_OK loaded=%u irq_low=%u name=%s km=%u hmac=%u wk=%u det=%u chip=%#x sinit=%u id0=%#x ainit=%u cali=%#x grp=%u enum=%u cnt=%u fs=%u gpfs=%u rpmb=%u time=%u\n",
			    p.ta_loaded, p.irq_low, p.ta_name, p.km_status, p.hmac_gf_err,
			    p.wakeup_gf_err, p.detect_gf_err, p.chip_type, p.sensor_init_gf_err,
			    p.sensor_id_raw, p.algo_init_gf_err, p.cali_state, p.group_gf_err,
			    p.enum_gf_err, p.template_count, p.fs_ops, p.gpfs_ops, p.rpmb_ops, p.time_ops);
		}
	} else if (strcmp(cmd, "km-test") == 0) {
		struct redwood_fp_ta_km_test kt;
		memset(&kt, 0, sizeof(kt));
		if (ioctl(fd, RW_FP_IOC_TA_KM_TEST, &kt) != 0) {
			perror("RW_FP_IOC_TA_KM_TEST");
			rc = 1;
		}
		printf("KM_TEST chal_err=%u chal=%#llx gk_rc=%d sid=%#llx enroll_start_err=%u\n",
		    kt.chal_gf_err, (unsigned long long)kt.challenge, kt.gk_rc,
		    (unsigned long long)kt.sid, kt.enroll_start_gf_err);
	} else if (strcmp(cmd, "capture") == 0) {
		struct redwood_fp_ta_capture_res cr;
		memset(&cr, 0, sizeof(cr));
		cr.mode = (argc >= 3) ? (uint32_t)strtoul(argv[2], NULL, 0) : 1u;
		cr.x_px = (argc >= 4) ? (uint16_t)strtoul(argv[3], NULL, 0) : RW_FP_UFP_CENTER_X_PX;
		cr.y_px = (argc >= 5) ? (uint16_t)strtoul(argv[4], NULL, 0) : RW_FP_UFP_CENTER_Y_PX;
		cr.major_px = (argc >= 6) ? (uint16_t)strtoul(argv[5], NULL, 0) : 80u;
		if (ioctl(fd, RW_FP_IOC_TA_CAPTURE, &cr) != 0) {
			perror("RW_FP_IOC_TA_CAPTURE");
			rc = 1;
		}
		printf("CAPTURE hbm=%u hbm_dbv=%#x restored_dbv=%#x cap_err=%u read_err=%u\n",
		    cr.hbm_was_active, cr.hbm_dbv, cr.restored_dbv, cr.capture_gf_err, cr.read_gf_err);
	} else if (strcmp(cmd, "mesa-status") == 0) {
		struct redwood_fp_mesa_status ms;
		memset(&ms, 0, sizeof(ms));
		if (ioctl(fd, RW_FP_IOC_MESA_STATUS, &ms) != 0) {
			perror("RW_FP_IOC_MESA_STATUS");
			rc = 1;
		} else {
			printf("MESA_STATUS ver=%u powered=%u ta_inited=%u km=%u gk=%u panel=%u fod=%u(%u,%u) ids=%u op=%u hbm=%u gf_err=%d errno=%d chip=%#x cali=%#x sid=%#llx auth_id=%#llx\n",
			    ms.version, ms.powered, ms.ta_inited, ms.km_ready, ms.gk_ready,
			    ms.panel_on, ms.fod_down, ms.fod_px, ms.fod_py, ms.identity_count,
			    ms.active_op, ms.hbm_active, ms.last_gf_err, ms.last_errno,
			    ms.chip_type, ms.cali_state,
			    (unsigned long long)ms.gk_sid, (unsigned long long)ms.authenticator_id);
		}
	} else if (strcmp(cmd, "mesa-list") == 0) {
		struct redwood_fp_mesa_list ml;
		memset(&ml, 0, sizeof(ml));
		if (ioctl(fd, RW_FP_IOC_MESA_LIST, &ml) != 0) {
			perror("RW_FP_IOC_MESA_LIST");
			rc = 1;
		} else {
			printf("MESA_LIST count=%u\n", ml.count);
			for (uint32_t i = 0; i < ml.count && i < RW_FP_MAX_IDENTITIES; i++) {
				printf("  slot=%u fid=%u uid=%u name=%.64s\n",
				    ml.items[i].slot_id, ml.items[i].gf_fid,
				    ml.items[i].uid, ml.items[i].name);
			}
		}
	} else if (strcmp(cmd, "mesa-delete-all") == 0) {
		struct redwood_fp_delete_req dr;
		memset(&dr, 0, sizeof(dr));
		dr.mode = RW_FP_DELETE_ALL;
		if (ioctl(fd, RW_FP_IOC_MESA_DELETE, &dr) != 0) {
			perror("RW_FP_IOC_MESA_DELETE");
			rc = 1;
		}
		printf("MESA_DELETE_ALL ta_status=%d\n", dr.ta_status);
	} else if (strcmp(cmd, "mesa-cancel") == 0) {
		if (ioctl(fd, RW_FP_IOC_MESA_CANCEL) != 0) {
			perror("RW_FP_IOC_MESA_CANCEL");
			rc = 1;
		} else {
			printf("MESA_CANCEL_OK\n");
		}
	} else if (strcmp(cmd, "shutdown") == 0) {
		if (ioctl(fd, RW_FP_IOC_TA_SHUTDOWN) != 0) {
			perror("RW_FP_IOC_TA_SHUTDOWN");
			rc = 1;
		} else {
			printf("SHUTDOWN_OK\n");
		}
	} else {
		usage(argv[0]);
		rc = 2;
	}

	close(fd);
	return rc;
}
