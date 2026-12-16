/* Termarchy: libssh's src/misc.c on Windows. It includes <netioapi.h> on its own, which the
 * Windows SDK only allows after <iphlpapi.h> (otherwise its functions return the kernel's
 * NTSTATUS, which user mode does not define); MinGW's headers forgive it, MSVC's do not. */
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include "misc.c"
