/* The types of warp's zlib-compatible interface: zlib 1.3.1's names and sizes.
   Part of zlib.h, which is what a program includes. */

#ifndef ZCONF_H
#define ZCONF_H

#include <stddef.h>

/* The input is read, never written: with ZLIB_CONST defined the declarations
   say so, as zlib's do. */
#if defined(ZLIB_CONST) && !defined(z_const)
#  define z_const const
#elif !defined(z_const)
#  define z_const
#endif

#ifndef FAR
#  define FAR
#endif
#ifndef OF
#  define OF(args) args
#endif
#ifndef ZEXTERN
#  define ZEXTERN extern
#endif
#ifndef ZEXPORT
#  define ZEXPORT
#endif

#define MAX_WBITS 15
#define MAX_MEM_LEVEL 9

typedef unsigned char Byte;
typedef unsigned int uInt;
typedef unsigned long uLong;

typedef Byte Bytef;
typedef char charf;
typedef int intf;
typedef uInt uIntf;
typedef uLong uLongf;

typedef void const *voidpc;
typedef void *voidpf;
typedef void *voidp;

typedef size_t z_size_t;
typedef unsigned int z_crc_t;
typedef long z_off_t;
typedef long long z_off64_t;

#endif /* ZCONF_H */
