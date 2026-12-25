/* Minimal LAME build configuration for Voice Cloner (iOS / Mac, encoder only, no decoder). */
#ifndef VC_LAME_CONFIG_H
#define VC_LAME_CONFIG_H
#define STDC_HEADERS 1
#define HAVE_STDINT_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_LIMITS_H 1
#define HAVE_ERRNO_H 1
#define HAVE_FCNTL_H 1
#define HAVE_UNISTD_H 1
#define USE_FAST_LOG 1
#define TAKEHIRO_IEEE754_HACK 1
#define PROTOTYPES 1
typedef float ieee754_float32_t;
#endif
