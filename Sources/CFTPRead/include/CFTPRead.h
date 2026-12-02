#ifndef STRATA_FTP_READ_H
#define STRATA_FTP_READ_H
#include <stdbool.h>
#include <stddef.h>

typedef bool (*STFTPAccept)(void *, const void *, size_t);
typedef bool (*STFTPStopped)(void *);
/// Performs one read on the caller's worker. Callbacks run synchronously on that worker.
int STFTPRead(const char *url, const char *user, const char *password, bool requireTLS, bool list,
              const char *trustedCA,
              void *context, STFTPAccept accept, STFTPStopped stopped);
const char *STFTPError(int code);
#endif
