#ifndef KARAOKE_SHIM_STDIO_H
#define KARAOKE_SHIM_STDIO_H
#include <stddef.h>
typedef struct _IO_FILE FILE;
extern int printf(const char *format, ...);
#endif
