#ifndef PEEK_TLS_H
#define PEEK_TLS_H

#include <stddef.h>
#include <stdint.h>

/// Minimal blocking TLS client over an existing socket (SecureTransport), used for VeNCrypt.
/// Kept in C so SecureTransport's deprecation warnings don't leak into the Swift build.
typedef struct peek_tls peek_tls;

/// `anonymous` != 0 restricts to anonymous Diffie-Hellman suites (VeNCrypt TLS* subtypes).
/// The server certificate is not verified (VNC servers use self-signed certificates).
peek_tls *peek_tls_create(int fd, int anonymous, int32_t *status);
int32_t peek_tls_handshake(peek_tls *tls);
/// Returns bytes read (> 0), 0 when the peer closed, or a negative OSStatus.
long peek_tls_read(peek_tls *tls, void *buffer, size_t max);
/// Returns 0 on success or a negative OSStatus.
int32_t peek_tls_write(peek_tls *tls, const void *buffer, size_t length);
/// Copies the server's leaf certificate (DER) into `out`. Sets `length` to the full size even
/// when `capacity` is too small. Returns 0 on success, or a non-zero OSStatus.
int32_t peek_tls_peer_certificate(peek_tls *tls, uint8_t *out, size_t capacity, size_t *length);
void peek_tls_free(peek_tls *tls);

#endif
