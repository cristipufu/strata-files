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
typedef size_t (*STFTPProvide)(void *, void *, size_t);
/// Commands are relative to the login directory. A rename pair uses one control connection.
int STFTPWrite(const char *url, const char *user, const char *password, bool requireTLS,
               const char *trustedCA, const char *first, const char *second, long long length,
               void *context, STFTPProvide provide, STFTPStopped stopped, long *reply);
const char *STFTPError(int code);
#endif
