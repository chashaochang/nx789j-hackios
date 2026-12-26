#ifndef RW_AUDIOREMIX_CORE_H
#define RW_AUDIOREMIX_CORE_H

#include <stdbool.h>
#include <stddef.h>

static inline bool rw_audioremix_should_defer(int activate_depth) {
    return activate_depth > 0;
}

static inline bool rw_audioremix_arg_is_object(const char *arg_enc) {
    return arg_enc != NULL && arg_enc[0] == '@';
}

#endif /* RW_AUDIOREMIX_CORE_H */
