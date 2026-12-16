/* Termarchy: libssh's glue to mbedTLS's threads, for an mbedTLS without them (MBEDTLS_THREADING_C
 * off). libssh runs in one thread of Termarchy's, so there is nothing to set up. libssh's own
 * src/threads/mbedtls.c does not build then: it has an invalid "#warn". */
#include "config.h"
#include <libssh/callbacks.h>
#include "libssh/threads.h"

int crypto_thread_init(struct ssh_threads_callbacks_struct *user_callbacks)
{
    (void)user_callbacks;
    return SSH_OK;
}

void crypto_thread_finalize(void)
{
}
