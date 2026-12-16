#ifndef ASHELL_STDLIB_H
#define ASHELL_STDLIB_H

#include_next <stdlib.h>

#if defined(_BSD_SOURCE) || defined(_GNU_SOURCE)
#ifdef __cplusplus
extern "C" {
#endif

char *mktemp(char *);

#ifdef __cplusplus
}
#endif
#endif

#endif
