// Skink Max bring-up: printing to the log (rtl/skinkmax_io.sv).
#ifndef LOG_H
#define LOG_H

// %c %s %d %u %x, with l or ll, a width and 0 to pad with zeros
int log_printf(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

#endif
