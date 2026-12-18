#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#include "peek_tls.h"

#include <Security/SecureTransport.h>
#include <errno.h>
#include <stdlib.h>
#include <sys/socket.h>

struct peek_tls {
    SSLContextRef ctx;
    int fd;
};

static OSStatus read_cb(SSLConnectionRef conn, void *data, size_t *length) {
    int fd = *(const int *)conn;
    size_t want = *length, got = 0;
    while (got < want) {
        ssize_t r = recv(fd, (char *)data + got, want - got, 0);
        if (r > 0) {
            got += (size_t)r;
        } else if (r == 0) {
            *length = got;
            return errSSLClosedGraceful;
        } else if (errno != EINTR) {
            *length = got;
            return errSSLClosedAbort;
        }
    }
    *length = got;
    return noErr;
}

static OSStatus write_cb(SSLConnectionRef conn, const void *data, size_t *length) {
    int fd = *(const int *)conn;
    size_t want = *length, sent = 0;
    while (sent < want) {
        ssize_t r = send(fd, (const char *)data + sent, want - sent, 0);
        if (r > 0) {
            sent += (size_t)r;
        } else if (r < 0 && errno != EINTR) {
            *length = sent;
            return errSSLClosedAbort;
        }
    }
    *length = sent;
    return noErr;
}

static int is_anonymous(SSLCipherSuite s) {
    switch (s) {
    case TLS_DH_anon_WITH_AES_128_CBC_SHA:
    case TLS_DH_anon_WITH_AES_256_CBC_SHA:
    case TLS_DH_anon_WITH_AES_128_CBC_SHA256:
    case TLS_DH_anon_WITH_AES_256_CBC_SHA256:
    case TLS_DH_anon_WITH_AES_128_GCM_SHA256:
    case TLS_DH_anon_WITH_AES_256_GCM_SHA384:
    case TLS_DH_anon_WITH_3DES_EDE_CBC_SHA:
        return 1;
    default:
        return 0;
    }
}

peek_tls *peek_tls_create(int fd, int anonymous, int32_t *status) {
    peek_tls *tls = calloc(1, sizeof(peek_tls));
    tls->fd = fd;
    tls->ctx = SSLCreateContext(NULL, kSSLClientSide, kSSLStreamType);
    if (!tls->ctx) {
        free(tls);
        *status = errSSLInternal;
        return NULL;
    }
    SSLSetIOFuncs(tls->ctx, read_cb, write_cb);
    SSLSetConnection(tls->ctx, &tls->fd);
    SSLSetSessionOption(tls->ctx, kSSLSessionOptionBreakOnServerAuth, true);
    SSLSetProtocolVersionMin(tls->ctx, kTLSProtocol1);
    SSLSetProtocolVersionMax(tls->ctx, kTLSProtocol12);

    if (anonymous) {
        size_t count = 0;
        SSLGetNumberSupportedCiphers(tls->ctx, &count);
        SSLCipherSuite *all = calloc(count ? count : 1, sizeof(SSLCipherSuite));
        SSLCipherSuite *anon = calloc(count ? count : 1, sizeof(SSLCipherSuite));
        SSLGetSupportedCiphers(tls->ctx, all, &count);
        size_t n = 0;
        for (size_t i = 0; i < count; i++) {
            if (is_anonymous(all[i])) anon[n++] = all[i];
        }
        OSStatus s = n > 0 ? SSLSetEnabledCiphers(tls->ctx, anon, n) : errSSLBadCipherSuite;
        free(all);
        free(anon);
        if (s != noErr) {
            peek_tls_free(tls);
            *status = s;
            return NULL;
        }
    }
    *status = noErr;
    return tls;
}

int32_t peek_tls_handshake(peek_tls *tls) {
    OSStatus s;
    do {
        s = SSLHandshake(tls->ctx);
    } while (s == errSSLPeerAuthCompleted || s == errSSLWouldBlock);
    return s;
}

long peek_tls_read(peek_tls *tls, void *buffer, size_t max) {
    size_t processed = 0;
    OSStatus s;
    do {
        s = SSLRead(tls->ctx, buffer, max, &processed);
    } while (processed == 0 && s == errSSLWouldBlock);
    if (processed > 0) return (long)processed;
    if (s == errSSLClosedGraceful || s == errSSLClosedNoNotify) return 0;
    return s < 0 ? s : -1;
}

int32_t peek_tls_write(peek_tls *tls, const void *buffer, size_t length) {
    size_t done = 0;
    while (done < length) {
        size_t processed = 0;
        OSStatus s = SSLWrite(tls->ctx, (const char *)buffer + done, length - done, &processed);
        done += processed;
        if (s != noErr && s != errSSLWouldBlock) return s;
    }
    return 0;
}

int32_t peek_tls_peer_certificate(peek_tls *tls, uint8_t *out, size_t capacity, size_t *length) {
    SecTrustRef trust = NULL;
    OSStatus s = SSLCopyPeerTrust(tls->ctx, &trust);
    if (s != noErr || !trust) return s != noErr ? s : errSSLBadCert;
    CFArrayRef chain = SecTrustCopyCertificateChain(trust);
    CFRelease(trust);
    if (!chain || CFArrayGetCount(chain) == 0) {
        if (chain) CFRelease(chain);
        return errSSLBadCert;
    }
    CFDataRef der = SecCertificateCopyData((SecCertificateRef)CFArrayGetValueAtIndex(chain, 0));
    CFRelease(chain);
    if (!der) return errSSLBadCert;
    size_t n = (size_t)CFDataGetLength(der);
    *length = n;
    if (n <= capacity) CFDataGetBytes(der, CFRangeMake(0, (CFIndex)n), out);
    CFRelease(der);
    return 0;
}

void peek_tls_free(peek_tls *tls) {
    if (!tls) return;
    if (tls->ctx) {
        SSLClose(tls->ctx);
        CFRelease(tls->ctx);
    }
    free(tls);
}
