#pragma once
#include <cstdarg>
#include <syslog.h>
constexpr int ANDROID_LOG_INFO = LOG_INFO;
constexpr int ANDROID_LOG_WARN = LOG_WARNING;
constexpr int ANDROID_LOG_ERROR = LOG_ERR;
inline void __android_log_print(int level, const char*, const char* fmt, ...)
{
    va_list args;
    va_start(args, fmt);
    vsyslog(level, fmt, args);
    va_end(args);
}
