#ifndef FRAME_LIMITER_OPENGL_H
#define FRAME_LIMITER_OPENGL_H

#include <stdint.h>

void fl_install_opengl(int log_level, int qos, int vsync);
int fl_effective_target(void);
int fl_refresh(void);
uint64_t mach_to_ns(uint64_t ticks);
void log_line(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void pace(int fps);
void write_status_file(double measured_fps);

#endif
