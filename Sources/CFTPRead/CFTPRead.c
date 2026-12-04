#include "CFTPRead.h"
#include <curl/curl.h>
#include <pthread.h>
#include <stdint.h>

typedef struct {
    void *context;
    STFTPAccept accept;
    STFTPStopped stopped;
    STFTPProvide provide;
} Receiver;

static size_t receive(char *bytes, size_t width, size_t count, void *receiver) {
    Receiver *sink = receiver;
    if (width && count > SIZE_MAX / width) return 0;
    size_t length = width * count;
    if (sink->stopped(sink->context) || !sink->accept(sink->context, bytes, length)) return 0;
    return length;
}

static size_t provide(char *bytes, size_t width, size_t count, void *receiver) {
    Receiver *source = receiver;
    if ((width && count > SIZE_MAX / width) || source->stopped(source->context)) return CURL_READFUNC_ABORT;
    size_t size = width * count;
    size_t result = source->provide(source->context, bytes, size);
    return result <= size ? result : CURL_READFUNC_ABORT;
}

static int progress(void *receiver, curl_off_t total, curl_off_t done, curl_off_t upload, curl_off_t sent) {
    Receiver *sink = receiver;
    return sink->stopped(sink->context) ? 1 : 0;
}

static pthread_once_t once = PTHREAD_ONCE_INIT;
static CURLcode initialized = CURLE_FAILED_INIT;
static void initialize(void) { initialized = curl_global_init(CURL_GLOBAL_DEFAULT); }

static int transfer(const char *url, const char *user, const char *password, bool requireTLS, bool list,
                    const char *trustedCA, Receiver sink, const char *first, const char *second,
                    curl_off_t length, long *reply) {
    if (!url || !user || !password || !sink.context || !sink.stopped || (!sink.accept && !sink.provide && !first)) return CURLE_BAD_FUNCTION_ARGUMENT;
    pthread_once(&once, initialize);
    if (initialized != CURLE_OK) return initialized;
    CURL *session = curl_easy_init();
    if (!session) return CURLE_FAILED_INIT;
    CURLcode outcome = CURLE_OK;
    struct curl_slist *commands = NULL;
#define SET(option, value) do { outcome = curl_easy_setopt(session, option, value); if (outcome != CURLE_OK) goto finish; } while (0)
    SET(CURLOPT_URL, url);
    SET(CURLOPT_PROTOCOLS_STR, requireTLS ? "ftp,ftps" : "ftp");
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_USERNAME, user);
    SET(CURLOPT_PASSWORD, password);
    SET(CURLOPT_USE_SSL, (long)(requireTLS ? CURLUSESSL_ALL : CURLUSESSL_NONE));
    SET(CURLOPT_FTPSSLAUTH, (long)CURLFTPAUTH_TLS);
    if (trustedCA) SET(CURLOPT_CAINFO, trustedCA);
    SET(CURLOPT_SSL_VERIFYPEER, 1L);
    SET(CURLOPT_SSL_VERIFYHOST, 2L);
    SET(CURLOPT_SSLVERSION, (long)CURL_SSLVERSION_TLSv1_2);
    SET(CURLOPT_FTP_SKIP_PASV_IP, 1L);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_CONNECTTIMEOUT, 30L);
    SET(CURLOPT_FTP_RESPONSE_TIMEOUT, 60L);
    SET(CURLOPT_LOW_SPEED_LIMIT, 1L);
    SET(CURLOPT_LOW_SPEED_TIME, 60L);
    if (sink.accept) {
        SET(CURLOPT_WRITEFUNCTION, receive);
        SET(CURLOPT_WRITEDATA, &sink);
    }
    SET(CURLOPT_NOPROGRESS, 0L);
    SET(CURLOPT_XFERINFOFUNCTION, progress);
    SET(CURLOPT_XFERINFODATA, &sink);
    if (list) SET(CURLOPT_CUSTOMREQUEST, "MLSD");
    if (first) {
        commands = curl_slist_append(NULL, first);
        if (!commands) { outcome = CURLE_OUT_OF_MEMORY; goto finish; }
        if (second) {
            struct curl_slist *next = curl_slist_append(commands, second);
            if (!next) { outcome = CURLE_OUT_OF_MEMORY; goto finish; }
            commands = next;
        }
        SET(CURLOPT_QUOTE, commands);
        SET(CURLOPT_NOBODY, 1L);
    } else if (sink.provide) {
        SET(CURLOPT_UPLOAD, 1L);
        SET(CURLOPT_INFILESIZE_LARGE, length);
        SET(CURLOPT_READFUNCTION, provide);
        SET(CURLOPT_READDATA, &sink);
    }
    outcome = sink.stopped(sink.context) ? CURLE_ABORTED_BY_CALLBACK : curl_easy_perform(session);
    if (reply) curl_easy_getinfo(session, CURLINFO_RESPONSE_CODE, reply);
finish:
    curl_easy_cleanup(session);
    curl_slist_free_all(commands);
    return outcome;
}

int STFTPRead(const char *url, const char *user, const char *password, bool requireTLS, bool list,
              const char *trustedCA, void *context, STFTPAccept accept, STFTPStopped stopped) {
    return transfer(url, user, password, requireTLS, list, trustedCA,
                    (Receiver){context, accept, stopped, NULL}, NULL, NULL, 0, NULL);
}

int STFTPWrite(const char *url, const char *user, const char *password, bool requireTLS,
               const char *trustedCA, const char *first, const char *second, long long length, void *context,
               STFTPProvide source, STFTPStopped stopped, long *reply) {
    return transfer(url, user, password, requireTLS, false, trustedCA,
                    (Receiver){context, NULL, stopped, source}, first, second, length, reply);
}

const char *STFTPError(int code) { return curl_easy_strerror((CURLcode)code); }
