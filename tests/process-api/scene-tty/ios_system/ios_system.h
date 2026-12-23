#include <stdio.h>
extern FILE *thread_stdin, *thread_stdout, *thread_stderr;
void *ios_getContext(void);
int ios_isatty(int);
int ios_storeInteractive(void);
