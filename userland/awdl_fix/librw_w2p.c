#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern int sandbox_check(pid_t pid, const char *operation, int type, ...);

static int
rw_w2p_sandbox_check(pid_t pid, const char *operation, int type, ...)
{
	if (operation == NULL) {
		const char *prog = getprogname();
		if (pid == getpid() && prog != NULL && strcmp(prog, "wifip2pd") == 0) {
			return 1;
		}
		return sandbox_check(pid, NULL, type);
	}
	va_list ap;
	va_start(ap, type);
	uintptr_t a0 = va_arg(ap, uintptr_t);
	uintptr_t a1 = va_arg(ap, uintptr_t);
	uintptr_t a2 = va_arg(ap, uintptr_t);
	uintptr_t a3 = va_arg(ap, uintptr_t);
	va_end(ap);
	return sandbox_check(pid, operation, type, a0, a1, a2, a3);
}

typedef struct {
	const void *replacement;
	const void *replacee;
} rw_interpose_t;

__attribute__((used, section("__DATA,__interpose")))
static const rw_interpose_t rw_w2p_interpose[] = {
	{ (const void *)rw_w2p_sandbox_check, (const void *)sandbox_check },
};
