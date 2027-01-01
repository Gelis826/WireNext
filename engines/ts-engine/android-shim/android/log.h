#ifndef WIRENEXT_ANDROID_LOG_SHIM_H
#define WIRENEXT_ANDROID_LOG_SHIM_H

#include <stdarg.h>
#include <stdio.h>

#define ANDROID_LOG_FATAL 7

static inline int __android_log_vprint(int prio, const char* tag, const char* fmt, va_list ap) {
    (void)prio;
    (void)tag;
    return vfprintf(stderr, fmt, ap);
}

#endif
