#ifndef ASHELL_SYS_STAT_H
#define ASHELL_SYS_STAT_H

#include_next <sys/stat.h>

#ifdef __cplusplus
extern "C" {
#endif
mode_t umask(mode_t);
#ifdef __cplusplus
}
#endif

#endif
