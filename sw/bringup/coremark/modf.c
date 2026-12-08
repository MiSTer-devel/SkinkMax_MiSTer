// modf for CoreMark's barebones/cvt.c, which formats its floating-point
// results. Splits x into its whole part (*iptr) and the rest, both with x's
// sign. Values of 2^52 and up have no fraction in a double.
#include <math.h>

double modf(double x, double *iptr)
{
    double a = x < 0 ? -x : x;
    double whole = a >= 4503599627370496.0 ? a : (double)(long long)a;
    if (x < 0) whole = -whole;
    *iptr = whole;
    return x - whole;
}
