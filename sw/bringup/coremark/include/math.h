// The one function CoreMark's barebones/cvt.c takes from <math.h>; there's
// no C library under the bring-up programs. See ../modf.c.
#ifndef SKINKMAX_MATH_H
#define SKINKMAX_MATH_H
double modf(double x, double *iptr);
#endif
