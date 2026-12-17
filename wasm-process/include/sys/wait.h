#ifndef ASHELL_SYS_WAIT_H
#define ASHELL_SYS_WAIT_H

#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

#define WNOHANG 1
#define WUNTRACED 2
#define WCONTINUED 8
#define WIFSTOPPED(status) (((status) & 0xff) == 0x7f)
#define WSTOPSIG(status) (((status) >> 8) & 0xff)
#define WIFCONTINUED(status) ((status) == 0xffff)
#define WEXITSTATUS(status) (((status) >> 8) & 0xff)
#define WTERMSIG(status) ((status) & 0x7f)
#define WIFEXITED(status) (WTERMSIG(status) == 0)
#define WIFSIGNALED(status) (WTERMSIG(status) != 0 && !WIFSTOPPED(status) && !WIFCONTINUED(status))

pid_t waitpid(pid_t, int *, int);
pid_t wait(int *);

struct rusage;
pid_t wait3(int *, int, struct rusage *);

#ifdef __cplusplus
}
#endif

#endif
