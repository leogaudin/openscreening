// The OpenScreening engine. See src/ffi.rs for the requests.
#ifndef OPENSCREENING_H
#define OPENSCREENING_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// Bytes that the engine made. Give them back with screening_free. If not ok, they are JSON with a code and a message.
typedef struct {
    uint8_t *_Nonnull bytes;
    size_t count;
    bool ok;
} screening_reply;

screening_reply screening_call(const uint8_t *_Nullable request, size_t count, const uint8_t *_Nullable blob, size_t blob_count);
void screening_free(screening_reply reply);

/// Where the app keeps keys. All functions can be called from any thread.
typedef struct {
    void *_Nullable context;
    bool (*_Nonnull save)(void *_Nullable context, const uint8_t *_Nonnull name, size_t count, const uint8_t *_Nonnull data, size_t data_count);
    /// Writes up to room bytes, and says how many. 0 when there is nothing.
    size_t (*_Nonnull load)(void *_Nullable context, const uint8_t *_Nonnull name, size_t count, uint8_t *_Nonnull out, size_t room);
    void (*_Nonnull remove)(void *_Nullable context, const uint8_t *_Nonnull name, size_t count);
    /// The library is closed.
    void (*_Nonnull release)(void *_Nullable context);
} screening_secrets;

/// Opens the library in a folder. The answer is its number, as JSON.
screening_reply screening_open(const uint8_t *_Nonnull folder, size_t count, screening_secrets secrets);
void screening_close(uint32_t library);

/// The encryption of the system, for builds of the engine without its own. Results go to out, which is large enough.
typedef struct {
    bool (*_Nonnull random)(uint8_t *_Nonnull out, size_t count);
    void (*_Nonnull sha256)(const uint8_t *_Nonnull data, size_t count, uint8_t *_Nonnull out);
    void (*_Nonnull hmac)(const uint8_t *_Nonnull key, size_t key_count, const uint8_t *_Nonnull data, size_t count, uint8_t *_Nonnull out);
    /// PBKDF2 with HMAC-SHA-256, 32 bytes.
    bool (*_Nonnull stretch)(const uint8_t *_Nonnull password, size_t password_count, const uint8_t *_Nonnull salt, size_t salt_count,
                             uint32_t rounds, uint8_t *_Nonnull out);
    /// AES-128-CBC with padding. Gives the length, 0 when it failed.
    size_t (*_Nonnull cbc_seal)(const uint8_t *_Nonnull key, const uint8_t *_Nonnull iv, const uint8_t *_Nonnull data, size_t count, uint8_t *_Nonnull out);
    /// AES-256-GCM with a nonce of 12 bytes: the ciphertext, then the tag.
    bool (*_Nonnull gcm_seal)(const uint8_t *_Nonnull key, const uint8_t *_Nonnull nonce, const uint8_t *_Nonnull data, size_t count,
                              const uint8_t *_Nonnull about, size_t about_count, uint8_t *_Nonnull out);
    bool (*_Nonnull gcm_open)(const uint8_t *_Nonnull key, const uint8_t *_Nonnull nonce, const uint8_t *_Nonnull sealed, size_t count,
                              const uint8_t *_Nonnull about, size_t about_count, uint8_t *_Nonnull out);
} screening_system;

/// Lends the engine the encryption of the system. Once, before anything else.
void screening_lend(screening_system system);

#endif
