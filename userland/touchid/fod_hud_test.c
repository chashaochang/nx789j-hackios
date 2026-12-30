#include <notify.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
	if (argc < 2) {
		fprintf(stderr, "usage: %s <0|1|2>\n", argv[0]);
		return 2;
	}
	uint32_t state = (uint32_t)strtoul(argv[1], NULL, 0) & 0xffu;
	int tok = NOTIFY_TOKEN_INVALID;
	uint32_t rc = notify_register_check("com.redwood.fp.hud", &tok);
	if (rc != NOTIFY_STATUS_OK) {
		fprintf(stderr, "notify_register_check rc=%u\n", rc);
		return 1;
	}
	uint64_t packed = (uint64_t)state;
	rc = notify_set_state(tok, packed);
	if (rc != NOTIFY_STATUS_OK) {
		fprintf(stderr, "notify_set_state rc=%u\n", rc);
		return 1;
	}
	rc = notify_post("com.redwood.fp.hud");
	printf("POST_HUD state=%u rc=%u\n", state, rc);
	return rc == NOTIFY_STATUS_OK ? 0 : 1;
}
