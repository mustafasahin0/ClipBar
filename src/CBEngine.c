#include "CBEngine.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

// -----------------------------------------------------------------------------
// Hashing & UTF-8 Utilities
// -----------------------------------------------------------------------------

uint64_t cb_hash_bytes(const void *data, size_t len) {
    // 64-bit FNV-1a with avalanche finalizer
    uint64_t h = 14695981039346656037ULL;
    const uint8_t *p = (const uint8_t *)data;
    if (p) {
        for (size_t i = 0; i < len; i++) {
            h ^= (uint64_t)p[i];
            h *= 1099511628211ULL;
        }
    }
    h ^= h >> 33;
    h *= 0xff51afd7ed558ccdULL;
    h ^= h >> 33;
    h *= 0xc4ceb9fe1a85ec53ULL;
    h ^= h >> 33;
    return h;
}

size_t cb_utf8_truncate_len(const char *s, size_t maxBytes) {
    if (!s || maxBytes == 0) return 0;
    size_t len = strlen(s);
    if (len <= maxBytes) return len;
    size_t n = maxBytes;
    // Back off while pointing inside a UTF-8 continuation byte (10xxxxxx)
    while (n > 0 && ((unsigned char)s[n] & 0xC0) == 0x80) {
        n--;
    }
    return n;
}

size_t cb_utf8_prev_char_index(const char *s, size_t len) {
    if (!s || len == 0) return 0;
    size_t i = len - 1;
    while (i > 0 && ((unsigned char)s[i] & 0xC0) == 0x80) {
        i--;
    }
    return i;
}

void cb_normalize_preview(const char *src, size_t srcLen,
                          char *dst, size_t dstCap,
                          uint32_t *outLines, uint32_t *outChars) {
    if (outLines) *outLines = 0;
    if (outChars) *outChars = 0;
    if (!dst || dstCap == 0) return;
    dst[0] = '\0';
    if (!src || srcLen == 0) return;

    uint32_t lines = 1;
    uint32_t chars = 0;
    for (size_t i = 0; i < srcLen; i++) {
        unsigned char c = (unsigned char)src[i];
        if ((c & 0xC0) != 0x80) chars++;
        if (c == '\n') lines++;
    }
    if (srcLen > 0 && src[srcLen - 1] == '\n' && lines > 1) {
        lines--;
    }
    if (outLines) *outLines = lines;
    if (outChars) *outChars = chars;

    // Collapse runs of whitespace/newlines into single spaces for clean 1-line display
    size_t out = 0;
    bool prevSpace = true; // trims leading whitespace
    size_t i = 0;
    while (i < srcLen && out + 4 < dstCap) {
        unsigned char c = (unsigned char)src[i];
        if (c == '\r' || c == '\n' || c == '\t' || c == ' ') {
            if (!prevSpace && out + 1 < dstCap) {
                dst[out++] = ' ';
                prevSpace = true;
            }
            i++;
            continue;
        }
        if (c < 0x20 || c == 0x7F) {
            i++;
            continue;
        }
        // Determine UTF-8 sequence length so we never split a multi-byte char
        size_t seqLen = 1;
        if ((c & 0xE0) == 0xC0) seqLen = 2;
        else if ((c & 0xF0) == 0xE0) seqLen = 3;
        else if ((c & 0xF8) == 0xF0) seqLen = 4;

        if (i + seqLen > srcLen) break;
        if (out + seqLen >= dstCap) break;
        for (size_t k = 0; k < seqLen; k++) {
            dst[out++] = src[i + k];
        }
        i += seqLen;
        prevSpace = false;
    }

    while (out > 0 && dst[out - 1] == ' ') out--;
    dst[out] = '\0';

    if (out == 0 && srcLen > 0) {
        snprintf(dst, dstCap, "(whitespace · %zu chars)", srcLen);
    }
}

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

bool cb_parse_hex_color(const char *s, size_t len, uint8_t *r, uint8_t *g, uint8_t *b) {
    if (!s || len == 0) return false;
    while (len > 0 && isspace((unsigned char)*s)) { s++; len--; }
    while (len > 0 && isspace((unsigned char)s[len - 1])) { len--; }
    if (len != 4 && len != 7) return false;
    if (s[0] != '#') return false;

    if (len == 4) {
        int n1 = hex_nibble(s[1]);
        int n2 = hex_nibble(s[2]);
        int n3 = hex_nibble(s[3]);
        if (n1 < 0 || n2 < 0 || n3 < 0) return false;
        if (r) *r = (uint8_t)((n1 << 4) | n1);
        if (g) *g = (uint8_t)((n2 << 4) | n2);
        if (b) *b = (uint8_t)((n3 << 4) | n3);
        return true;
    }

    int h[6];
    for (int i = 0; i < 6; i++) {
        h[i] = hex_nibble(s[i + 1]);
        if (h[i] < 0) return false;
    }
    if (r) *r = (uint8_t)((h[0] << 4) | h[1]);
    if (g) *g = (uint8_t)((h[2] << 4) | h[3]);
    if (b) *b = (uint8_t)((h[4] << 4) | h[5]);
    return true;
}

bool cb_looks_like_url(const char *s, size_t len) {
    if (!s || len < 8) return false;
    while (len > 0 && isspace((unsigned char)*s)) { s++; len--; }
    while (len > 0 && isspace((unsigned char)s[len - 1])) { len--; }
    if (len < 8 || len > 2048) return false;
    if (strncasecmp(s, "https://", 8) != 0 && strncasecmp(s, "http://", 7) != 0) {
        return false;
    }
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c <= 0x20 || c >= 0x7F) return false;
    }
    return true;
}

// -----------------------------------------------------------------------------
// Privacy / Concealed Pasteboard & Password Manager Filters
// -----------------------------------------------------------------------------

bool cb_is_concealed_pasteboard_type(const char *uti) {
    if (!uti || !uti[0]) return false;
    static const char *const kConcealedTypes[] = {
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
        "de.petermaurer.TransientPasteboardType",
        "Pasteboard generator type",
        "com.typeit4me.clipping",
        "net.antelle.keeweb",
        "com.apple.is-remote-clipboard"
    };
    for (size_t i = 0; i < sizeof(kConcealedTypes) / sizeof(kConcealedTypes[0]); i++) {
        if (strcasecmp(uti, kConcealedTypes[i]) == 0) return true;
    }
    return false;
}

bool cb_is_ignored_bundle_id(const char *bundleId) {
    if (!bundleId || !bundleId[0]) return false;
    static const char *const kIgnoredApps[] = {
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane",
        "in.sinew.Enpass-Desktop",
        "com.nordpass.macos"
    };
    for (size_t i = 0; i < sizeof(kIgnoredApps) / sizeof(kIgnoredApps[0]); i++) {
        if (strcasecmp(bundleId, kIgnoredApps[i]) == 0) return true;
    }
    return false;
}

size_t cb_clamp_history_limit(size_t limit) {
    if (limit <= 50) return 50;
    if (limit <= 100) return 100;
    if (limit <= 200) return 200;
    return 500;
}

// -----------------------------------------------------------------------------
// History Store
// -----------------------------------------------------------------------------

static void cb_item_release_fields(CBItem *it, CBEvictFileCallback onEvict, void *ctx) {
    if (!it) return;
    if (onEvict) {
        if (it->blobFile[0]) onEvict(it->blobFile, ctx);
        if (it->thumbFile[0]) onEvict(it->thumbFile, ctx);
    }
    if (it->text) {
        free(it->text);
        it->text = NULL;
    }
    it->textLen = 0;
}

void cb_store_init(CBHistoryStore *store, size_t maxItems) {
    if (!store) return;
    memset(store, 0, sizeof(*store));
    store->maxItems = cb_clamp_history_limit(maxItems);
    store->nextId = 1;
}

void cb_store_free(CBHistoryStore *store) {
    if (!store) return;
    for (size_t i = 0; i < store->count; i++) {
        cb_item_release_fields(&store->items[i], NULL, NULL);
    }
    free(store->items);
    memset(store, 0, sizeof(*store));
}

static size_t cb_store_pinned_count(const CBHistoryStore *store) {
    size_t n = 0;
    while (n < store->count && store->items[n].pinned) n++;
    return n;
}

static void cb_store_trim(CBHistoryStore *store, CBEvictFileCallback onEvict, void *ctx) {
    if (!store) return;
    while (store->count > store->maxItems) {
        // Evict oldest unpinned item (at the tail). Never evict pinned items unless
        // pinned items alone exceed kCBMaxCapacity.
        size_t idx = store->count - 1;
        if (store->items[idx].pinned && store->count <= kCBMaxCapacity) {
            break;
        }
        cb_item_release_fields(&store->items[idx], onEvict, ctx);
        store->count--;
    }
}

void cb_store_set_max_items(CBHistoryStore *store, size_t maxItems,
                            CBEvictFileCallback onEvict, void *ctx) {
    if (!store) return;
    store->maxItems = cb_clamp_history_limit(maxItems);
    cb_store_trim(store, onEvict, ctx);
}

static bool cb_store_ensure_capacity(CBHistoryStore *store, size_t needed) {
    if (store->capacity >= needed) return true;
    size_t newCap = store->capacity ? store->capacity * 2 : 32;
    if (newCap < needed) newCap = needed;
    if (newCap > kCBMaxCapacity + 4) newCap = kCBMaxCapacity + 4;
    if (newCap < needed) return false;
    CBItem *grown = (CBItem *)realloc(store->items, newCap * sizeof(CBItem));
    if (!grown) return false;
    store->items = grown;
    store->capacity = newCap;
    return true;
}

const CBItem *cb_store_add_item(CBHistoryStore *store,
                                const CBItem *templateItem,
                                const char *inlineText, size_t inlineTextLen,
                                bool *outWasDuplicate,
                                CBEvictFileCallback onEvict, void *ctx) {
    if (outWasDuplicate) *outWasDuplicate = false;
    if (!store || !templateItem) return NULL;

    // 1. Check for existing item with same (kind, contentHash)
    for (size_t i = 0; i < store->count; i++) {
        if (store->items[i].kind == templateItem->kind &&
            store->items[i].contentHash == templateItem->contentHash &&
            store->items[i].byteLength == templateItem->byteLength) {
            // Duplicate! Update timestamp & sourceApp, keep existing blob/pin, move to top of its section.
            CBItem existing = store->items[i];
            existing.timestamp = templateItem->timestamp;
            if (templateItem->sourceApp[0]) {
                strlcpy(existing.sourceApp, templateItem->sourceApp, sizeof(existing.sourceApp));
            }
            // If caller wrote fresh temp blob files for this incoming item, let caller know it was duplicate
            // (caller cleans up newly created temp files when *outWasDuplicate == true).
            size_t dest = existing.pinned ? 0 : cb_store_pinned_count(store);
            if (dest > i) dest = i;
            if (i > dest) {
                memmove(&store->items[dest + 1], &store->items[dest], (i - dest) * sizeof(CBItem));
                store->items[dest] = existing;
            } else {
                store->items[i] = existing;
            }
            if (outWasDuplicate) *outWasDuplicate = true;
            return &store->items[dest];
        }
    }

    // 2. Insert new item at top of unpinned section
    if (!cb_store_ensure_capacity(store, store->count + 1)) {
        // Hard capacity reached: evict tail item if possible
        if (store->count == 0) return NULL;
        cb_item_release_fields(&store->items[store->count - 1], onEvict, ctx);
        store->count--;
    }

    CBItem item = *templateItem;
    item.id = (templateItem->id > 0) ? templateItem->id : store->nextId++;
    if (item.id >= store->nextId) store->nextId = item.id + 1;
    item.text = NULL;
    item.textLen = 0;

    if (inlineText && inlineTextLen > 0) {
        size_t copyLen = inlineTextLen;
        if (copyLen > kCBInlineTextCap) {
            copyLen = cb_utf8_truncate_len(inlineText, kCBInlineTextCap);
        }
        item.text = (char *)malloc(copyLen + 1);
        if (!item.text) return NULL;
        memcpy(item.text, inlineText, copyLen);
        item.text[copyLen] = '\0';
        item.textLen = (uint32_t)copyLen;
    }

    size_t insertPos = item.pinned ? 0 : cb_store_pinned_count(store);
    if (insertPos < store->count) {
        memmove(&store->items[insertPos + 1], &store->items[insertPos],
                (store->count - insertPos) * sizeof(CBItem));
    }
    store->items[insertPos] = item;
    store->count++;

    cb_store_trim(store, onEvict, ctx);
    if (insertPos >= store->count) return NULL;
    return &store->items[insertPos];
}

const CBItem *cb_store_find_by_id(const CBHistoryStore *store, uint64_t id, size_t *outIndex) {
    if (!store || id == 0) return NULL;
    for (size_t i = 0; i < store->count; i++) {
        if (store->items[i].id == id) {
            if (outIndex) *outIndex = i;
            return &store->items[i];
        }
    }
    return NULL;
}

bool cb_store_toggle_pin(CBHistoryStore *store, uint64_t id) {
    if (!store || id == 0) return false;
    size_t idx = 0;
    if (!cb_store_find_by_id(store, id, &idx)) return false;

    CBItem item = store->items[idx];
    // Remove from current slot
    if (idx + 1 < store->count) {
        memmove(&store->items[idx], &store->items[idx + 1],
                (store->count - idx - 1) * sizeof(CBItem));
    }
    store->count--;

    item.pinned = !item.pinned;
    size_t dest = item.pinned ? 0 : cb_store_pinned_count(store);
    if (dest < store->count) {
        memmove(&store->items[dest + 1], &store->items[dest],
                (store->count - dest) * sizeof(CBItem));
    }
    store->items[dest] = item;
    store->count++;
    return true;
}

bool cb_store_promote_by_id(CBHistoryStore *store, uint64_t id, int64_t nowTs) {
    if (!store || id == 0) return false;
    size_t idx = 0;
    if (!cb_store_find_by_id(store, id, &idx)) return false;

    CBItem item = store->items[idx];
    item.timestamp = nowTs;
    size_t dest = item.pinned ? 0 : cb_store_pinned_count(store);
    if (dest >= store->count) dest = store->count - 1;

    if (idx > dest) {
        memmove(&store->items[dest + 1], &store->items[dest], (idx - dest) * sizeof(CBItem));
        store->items[dest] = item;
    } else {
        store->items[idx] = item;
    }
    return true;
}

bool cb_store_delete_by_id(CBHistoryStore *store, uint64_t id,
                           CBEvictFileCallback onEvict, void *ctx) {
    if (!store || id == 0) return false;
    size_t idx = 0;
    if (!cb_store_find_by_id(store, id, &idx)) return false;

    cb_item_release_fields(&store->items[idx], onEvict, ctx);
    if (idx + 1 < store->count) {
        memmove(&store->items[idx], &store->items[idx + 1],
                (store->count - idx - 1) * sizeof(CBItem));
    }
    store->count--;
    return true;
}

size_t cb_store_clear_unpinned(CBHistoryStore *store, CBEvictFileCallback onEvict, void *ctx) {
    if (!store) return 0;
    size_t removed = 0;
    size_t writeIdx = 0;
    for (size_t i = 0; i < store->count; i++) {
        if (store->items[i].pinned) {
            if (writeIdx != i) store->items[writeIdx] = store->items[i];
            writeIdx++;
        } else {
            cb_item_release_fields(&store->items[i], onEvict, ctx);
            removed++;
        }
    }
    store->count = writeIdx;
    return removed;
}

size_t cb_store_clear_all(CBHistoryStore *store, CBEvictFileCallback onEvict, void *ctx) {
    if (!store) return 0;
    size_t removed = store->count;
    for (size_t i = 0; i < store->count; i++) {
        cb_item_release_fields(&store->items[i], onEvict, ctx);
    }
    store->count = 0;
    return removed;
}

// -----------------------------------------------------------------------------
// Fast Multi-Token + Fuzzy Search
// -----------------------------------------------------------------------------

static int score_token_in_str(const char *hay, const char *tok, size_t tokLen) {
    if (!hay || !hay[0] || !tok || tokLen == 0) return 0;

    // 1. Exact case-insensitive substring match (fastest & highest relevance)
    for (const char *p = hay; *p; p++) {
        size_t j = 0;
        while (j < tokLen && p[j] &&
               tolower((unsigned char)p[j]) == tolower((unsigned char)tok[j])) {
            j++;
        }
        if (j == tokLen) {
            int score = 100;
            if (p == hay) {
                score += 60; // prefix match
            } else {
                unsigned char prev = (unsigned char)p[-1];
                if (!isalnum(prev)) score += 30; // word boundary
            }
            return score;
        }
    }

    // 2. CamelCase / word-boundary acronym match (e.g. "cb" -> "ClipBar", "gp" -> "git push")
    if (tokLen >= 2 && tokLen <= 8) {
        size_t matched = 0;
        for (const char *p = hay; *p && matched < tokLen; p++) {
            unsigned char cur = (unsigned char)*p;
            bool isBoundary = (p == hay) ||
                              !isalnum((unsigned char)p[-1]) ||
                              (isupper(cur) && islower((unsigned char)p[-1]));
            if (isBoundary && tolower(cur) == tolower((unsigned char)tok[matched])) {
                matched++;
            }
        }
        if (matched == tokLen) {
            return 55;
        }
    }
    return 0;
}

int cb_search_score(const CBItem *item, const char *query) {
    if (!item) return 0;
    if (!query) return 1;
    while (*query && isspace((unsigned char)*query)) query++;
    if (*query == '\0') return 1;

    int totalScore = 0;
    const char *p = query;
    int tokenCount = 0;

    while (*p && tokenCount < 8) {
        while (*p && isspace((unsigned char)*p)) p++;
        if (!*p) break;
        const char *start = p;
        while (*p && !isspace((unsigned char)*p)) p++;
        size_t tokLen = (size_t)(p - start);
        tokenCount++;

        int best = 0;
        // Preview (fast, highest visual priority)
        int sPrev = score_token_in_str(item->preview, start, tokLen);
        if (sPrev > best) best = sPrev + 20;

        // Full inline text (up to 4 KB)
        if (item->text && item->text[0]) {
            int sTxt = score_token_in_str(item->text, start, tokLen);
            if (sTxt > best) best = sTxt;
        }

        // Source app name (e.g. searching "safari" or "terminal" finds clips from that app!)
        if (item->sourceApp[0]) {
            int sApp = score_token_in_str(item->sourceApp, start, tokLen);
            if (sApp > 0) {
                int weighted = sApp - 15;
                if (weighted < 20) weighted = 20;
                if (weighted > best) best = weighted;
            }
        }

        // Kind keyword matching ("image", "png", "file", "url", "color", "pin")
        if (item->kind == CBItemKindImage &&
            ((tokLen <= 5 && strncasecmp("image", start, tokLen) == 0) ||
             (tokLen <= 3 && strncasecmp("png", start, tokLen) == 0))) {
            if (best < 40) best = 40;
        } else if (item->kind == CBItemKindFiles &&
                   tokLen <= 5 && strncasecmp("files", start, tokLen) == 0) {
            if (best < 40) best = 40;
        } else if (item->isURL && tokLen <= 3 && strncasecmp("url", start, tokLen) == 0) {
            if (best < 40) best = 40;
        } else if (item->hasColor && tokLen <= 5 && strncasecmp("color", start, tokLen) == 0) {
            if (best < 40) best = 40;
        } else if (item->pinned && tokLen <= 6 && strncasecmp("pinned", start, tokLen) == 0) {
            if (best < 40) best = 40;
        }

        if (best <= 0) return 0; // All tokens must match
        totalScore += best;
    }

    if (tokenCount == 0) return 1;
    if (item->pinned) totalScore += 15;
    return totalScore;
}

typedef struct {
    size_t index;
    int    score;
} CBMatchEntry;

static int cmp_match_entries(const void *a, const void *b) {
    const CBMatchEntry *ma = (const CBMatchEntry *)a;
    const CBMatchEntry *mb = (const CBMatchEntry *)b;
    if (ma->score != mb->score) return (mb->score - ma->score);
    return (ma->index < mb->index) ? -1 : (ma->index > mb->index ? 1 : 0);
}

size_t cb_store_filter(const CBHistoryStore *store, const char *query,
                       size_t *outIndices, size_t maxOut) {
    if (!store || !outIndices || maxOut == 0) return 0;

    bool hasQuery = false;
    if (query) {
        const char *p = query;
        while (*p && isspace((unsigned char)*p)) p++;
        hasQuery = (*p != '\0');
    }

    if (!hasQuery) {
        size_t n = (store->count < maxOut) ? store->count : maxOut;
        for (size_t i = 0; i < n; i++) outIndices[i] = i;
        return n;
    }

    CBMatchEntry matches[kCBMaxCapacity + 4];
    size_t matchCount = 0;
    size_t scanMax = store->count;
    if (scanMax > kCBMaxCapacity + 4) scanMax = kCBMaxCapacity + 4;

    for (size_t i = 0; i < scanMax; i++) {
        int sc = cb_search_score(&store->items[i], query);
        if (sc > 0) {
            matches[matchCount].index = i;
            matches[matchCount].score = sc;
            matchCount++;
        }
    }

    if (matchCount > 1) {
        qsort(matches, matchCount, sizeof(CBMatchEntry), cmp_match_entries);
    }

    size_t outN = (matchCount < maxOut) ? matchCount : maxOut;
    for (size_t i = 0; i < outN; i++) {
        outIndices[i] = matches[i].index;
    }
    return outN;
}

// -----------------------------------------------------------------------------
// Compact Atomic Binary Persistence (0600 Private File)
// -----------------------------------------------------------------------------

#define CB_BIN_MAGIC   0x42504C43u  // "CLPB" little-endian
#define CB_BIN_VERSION 1u

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t count;
    uint32_t reserved;
    uint64_t nextId;
} CBFileHeader;

typedef struct {
    uint64_t id;
    uint64_t contentHash;
    int64_t  timestamp;
    uint32_t kind;
    uint32_t flags;      // bit0=pinned, bit1=externalBlob, bit2=hasColor, bit3=isURL
    uint32_t colorRGB;   // 0x00RRGGBB
    uint32_t byteLength;
    uint32_t charCount;
    uint32_t lineCount;
    uint32_t imgWidth;
    uint32_t imgHeight;
    uint32_t textLen;
    char     preview[kCBPreviewCap];
    char     sourceApp[kCBAppNameCap];
    char     blobFile[kCBBlobFileCap];
    char     thumbFile[kCBThumbFileCap];
} CBItemDiskRecord;

static bool write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t w = write(fd, p, len);
        if (w < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        p += (size_t)w;
        len -= (size_t)w;
    }
    return true;
}

static bool read_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t r = read(fd, p, len);
        if (r < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (r == 0) return false;
        p += (size_t)r;
        len -= (size_t)r;
    }
    return true;
}

bool cb_store_save_file(const CBHistoryStore *store, const char *path) {
    if (!store || !path || !path[0]) return false;

    char tmpPath[1024];
    int n = snprintf(tmpPath, sizeof(tmpPath), "%s.tmp", path);
    if (n <= 0 || (size_t)n >= sizeof(tmpPath)) return false;

    int fd = open(tmpPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    if (fd < 0) return false;

    CBFileHeader hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic = CB_BIN_MAGIC;
    hdr.version = CB_BIN_VERSION;
    hdr.count = (uint32_t)store->count;
    hdr.nextId = store->nextId;

    bool ok = write_all(fd, &hdr, sizeof(hdr));
    for (size_t i = 0; ok && i < store->count; i++) {
        const CBItem *it = &store->items[i];
        CBItemDiskRecord rec;
        memset(&rec, 0, sizeof(rec));
        rec.id = it->id;
        rec.contentHash = it->contentHash;
        rec.timestamp = it->timestamp;
        rec.kind = (uint32_t)it->kind;
        rec.flags = (it->pinned ? 1u : 0u) |
                    (it->hasExternalBlob ? 2u : 0u) |
                    (it->hasColor ? 4u : 0u) |
                    (it->isURL ? 8u : 0u);
        rec.colorRGB = ((uint32_t)it->colorR << 16) | ((uint32_t)it->colorG << 8) | (uint32_t)it->colorB;
        rec.byteLength = it->byteLength;
        rec.charCount = it->charCount;
        rec.lineCount = it->lineCount;
        rec.imgWidth = it->imgWidth;
        rec.imgHeight = it->imgHeight;
        rec.textLen = it->text ? it->textLen : 0;
        memcpy(rec.preview, it->preview, sizeof(rec.preview));
        memcpy(rec.sourceApp, it->sourceApp, sizeof(rec.sourceApp));
        memcpy(rec.blobFile, it->blobFile, sizeof(rec.blobFile));
        memcpy(rec.thumbFile, it->thumbFile, sizeof(rec.thumbFile));

        ok = write_all(fd, &rec, sizeof(rec));
        if (ok && rec.textLen > 0) {
            ok = write_all(fd, it->text, rec.textLen);
        }
    }

    if (ok) {
        if (fsync(fd) != 0) ok = false;
    }
    close(fd);

    if (!ok) {
        unlink(tmpPath);
        return false;
    }
    if (rename(tmpPath, path) != 0) {
        unlink(tmpPath);
        return false;
    }
    return true;
}

bool cb_store_load_file(CBHistoryStore *store, const char *path) {
    if (!store || !path || !path[0]) return false;

    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return false;

    CBFileHeader hdr;
    if (!read_all(fd, &hdr, sizeof(hdr)) ||
        hdr.magic != CB_BIN_MAGIC ||
        hdr.version != CB_BIN_VERSION ||
        hdr.count > kCBMaxCapacity) {
        close(fd);
        return false;
    }

    CBHistoryStore loaded;
    cb_store_init(&loaded, store->maxItems);
    loaded.nextId = (hdr.nextId > 0) ? hdr.nextId : 1;

    if (hdr.count > 0 && !cb_store_ensure_capacity(&loaded, hdr.count)) {
        close(fd);
        cb_store_free(&loaded);
        return false;
    }

    bool ok = true;
    for (uint32_t i = 0; i < hdr.count; i++) {
        CBItemDiskRecord rec;
        if (!read_all(fd, &rec, sizeof(rec)) ||
            rec.kind > CBItemKindFiles ||
            rec.textLen > kCBInlineTextCap) {
            ok = false;
            break;
        }
        CBItem it;
        memset(&it, 0, sizeof(it));
        it.id = rec.id;
        it.contentHash = rec.contentHash;
        it.timestamp = rec.timestamp;
        it.kind = (CBItemKind)rec.kind;
        it.pinned = (rec.flags & 1u) != 0;
        it.hasExternalBlob = (rec.flags & 2u) != 0;
        it.hasColor = (rec.flags & 4u) != 0;
        it.isURL = (rec.flags & 8u) != 0;
        it.colorR = (uint8_t)((rec.colorRGB >> 16) & 0xFF);
        it.colorG = (uint8_t)((rec.colorRGB >> 8) & 0xFF);
        it.colorB = (uint8_t)(rec.colorRGB & 0xFF);
        it.byteLength = rec.byteLength;
        it.charCount = rec.charCount;
        it.lineCount = rec.lineCount;
        it.imgWidth = rec.imgWidth;
        it.imgHeight = rec.imgHeight;
        memcpy(it.preview, rec.preview, sizeof(it.preview));
        it.preview[sizeof(it.preview) - 1] = '\0';
        memcpy(it.sourceApp, rec.sourceApp, sizeof(it.sourceApp));
        it.sourceApp[sizeof(it.sourceApp) - 1] = '\0';
        memcpy(it.blobFile, rec.blobFile, sizeof(it.blobFile));
        it.blobFile[sizeof(it.blobFile) - 1] = '\0';
        memcpy(it.thumbFile, rec.thumbFile, sizeof(it.thumbFile));
        it.thumbFile[sizeof(it.thumbFile) - 1] = '\0';

        // Guard against any path traversal in persisted blob filenames
        if (strstr(it.blobFile, "..") != NULL || it.blobFile[0] == '/') it.blobFile[0] = '\0';
        if (strstr(it.thumbFile, "..") != NULL || it.thumbFile[0] == '/') it.thumbFile[0] = '\0';

        if (rec.textLen > 0) {
            it.text = (char *)malloc(rec.textLen + 1);
            if (!it.text || !read_all(fd, it.text, rec.textLen)) {
                free(it.text);
                ok = false;
                break;
            }
            it.text[rec.textLen] = '\0';
            it.textLen = rec.textLen;
        }
        if (it.id >= loaded.nextId) loaded.nextId = it.id + 1;
        loaded.items[loaded.count++] = it;
    }

    close(fd);
    if (!ok) {
        cb_store_free(&loaded);
        return false;
    }

    // Replace existing store cleanly
    cb_store_free(store);
    *store = loaded;
    cb_store_trim(store, NULL, NULL);
    return true;
}

// -----------------------------------------------------------------------------
// Formatting Helpers
// -----------------------------------------------------------------------------

void cb_format_relative_time(int64_t itemTs, int64_t nowTs, char *out, size_t cap) {
    if (!out || cap == 0) return;
    int64_t diff = nowTs - itemTs;
    if (diff < 0) diff = 0;
    if (diff < 45) {
        strlcpy(out, "just now", cap);
    } else if (diff < 3600) {
        snprintf(out, cap, "%lldm ago", (long long)((diff + 15) / 60));
    } else if (diff < 86400) {
        snprintf(out, cap, "%lldh ago", (long long)(diff / 3600));
    } else if (diff < 86400 * 30) {
        snprintf(out, cap, "%lldd ago", (long long)(diff / 86400));
    } else {
        snprintf(out, cap, "%lldmo ago", (long long)(diff / (86400 * 30)));
    }
}

void cb_format_byte_size(uint32_t bytes, char *out, size_t cap) {
    if (!out || cap == 0) return;
    if (bytes < 1024u) {
        snprintf(out, cap, "%u B", bytes);
    } else if (bytes < 1024u * 1024u) {
        double kb = (double)bytes / 1024.0;
        if (kb < 10.0) snprintf(out, cap, "%.1f KB", kb);
        else snprintf(out, cap, "%.0f KB", kb);
    } else {
        snprintf(out, cap, "%.1f MB", (double)bytes / (1024.0 * 1024.0));
    }
}

void cb_format_item_meta(const CBItem *item, int64_t nowTs, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = '\0';
    if (!item) return;

    char ago[20];
    cb_format_relative_time(item->timestamp, nowTs, ago, sizeof(ago));
    const char *app = item->sourceApp[0] ? item->sourceApp : "Clipboard";

    if (item->kind == CBItemKindImage) {
        char sz[20];
        cb_format_byte_size(item->byteLength, sz, sizeof(sz));
        if (item->imgWidth > 0 && item->imgHeight > 0) {
            snprintf(out, cap, "%.16s \xC2\xB7 %s \xC2\xB7 %u\xC3\x97%u \xC2\xB7 %s",
                     app, ago, item->imgWidth, item->imgHeight, sz);
        } else {
            snprintf(out, cap, "%.16s \xC2\xB7 %s \xC2\xB7 Image \xC2\xB7 %s", app, ago, sz);
        }
    } else if (item->kind == CBItemKindFiles) {
        if (item->charCount == 1) {
            snprintf(out, cap, "%.16s \xC2\xB7 %s \xC2\xB7 1 file", app, ago);
        } else {
            snprintf(out, cap, "%.16s \xC2\xB7 %s \xC2\xB7 %u files", app, ago, item->charCount);
        }
    } else {
        if (item->lineCount > 1) {
            snprintf(out, cap, "%.16s \xC2\xB7 %s \xC2\xB7 %u chars \xC2\xB7 %u lines",
                     app, ago, item->charCount, item->lineCount);
        } else if (item->hasColor) {
            snprintf(out, cap, "%.16s \xC2\xB7 %s \xC2\xB7 Color (%u,%u,%u)",
                     app, ago, item->colorR, item->colorG, item->colorB);
        } else if (item->isURL) {
            snprintf(out, cap, "%.16s \xC2\xB7 %s \xC2\xB7 URL \xC2\xB7 %u chars",
                     app, ago, item->charCount);
        } else {
            snprintf(out, cap, "%.16s \xC2\xB7 %s \xC2\xB7 %u chars",
                     app, ago, item->charCount);
        }
    }
}

void cb_format_exact_time(int64_t itemTs, int64_t nowTs, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = '\0';
    time_t itT = (time_t)itemTs;
    time_t nwT = (time_t)nowTs;
    struct tm itTM, nwTM;
    if (!localtime_r(&itT, &itTM) || !localtime_r(&nwT, &nwTM)) {
        cb_format_relative_time(itemTs, nowTs, out, cap);
        return;
    }

    char rel[20];
    cb_format_relative_time(itemTs, nowTs, rel, sizeof(rel));

    int hr12 = itTM.tm_hour % 12;
    if (hr12 == 0) hr12 = 12;
    const char *ampm = (itTM.tm_hour >= 12) ? "PM" : "AM";

    if (itTM.tm_year == nwTM.tm_year && itTM.tm_yday == nwTM.tm_yday) {
        snprintf(out, cap, "Today %d:%02d %s (%s)", hr12, itTM.tm_min, ampm, rel);
    } else if (itTM.tm_year == nwTM.tm_year && itTM.tm_yday + 1 == nwTM.tm_yday) {
        snprintf(out, cap, "Yesterday %d:%02d %s", hr12, itTM.tm_min, ampm);
    } else {
        static const char *const kMonths[12] = {
            "Jan", "Feb", "Mar", "Apr", "May", "Jun",
            "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
        };
        int mon = (itTM.tm_mon >= 0 && itTM.tm_mon < 12) ? itTM.tm_mon : 0;
        snprintf(out, cap, "%s %d, %d:%02d %s", kMonths[mon], itTM.tm_mday, hr12, itTM.tm_min, ampm);
    }
}

// -----------------------------------------------------------------------------
// Preview Sidecar Geometry & Presentation Helpers
// -----------------------------------------------------------------------------

int cb_clamp_preview_delay_ms(int ms) {
    if (ms < 100) return 100;
    if (ms > 5000) return 5000;
    return ms;
}

int cb_preview_scroll_step(double *accum,
                           double deltaY,
                           bool precise,
                           double lineHeight,
                           int currentLine,
                           int maxLine) {
    if (!accum || maxLine <= 0) {
        if (accum) *accum = 0.0;
        return 0;
    }
    if (!(deltaY == deltaY) || deltaY > 1e6 || deltaY < -1e6) return 0;

    double thresh = (lineHeight > 1.0) ? lineHeight : 16.5;
    double dy = precise ? deltaY : (deltaY * thresh * 2.0);
    *accum += dy;

    if (currentLine <= 0 && *accum > 0.0) {
        *accum = 0.0;
        return 0;
    }
    if (currentLine >= maxLine && *accum < 0.0) {
        *accum = 0.0;
        return 0;
    }

    double rawSteps = -(*accum) / thresh;
    double limit = (double)maxLine + 1.0;
    if (rawSteps > limit) rawSteps = limit;
    if (rawSteps < -limit) rawSteps = -limit;
    int step = (int)rawSteps;
    if (step == 0) return 0;

    *accum += (double)step * thresh;
    int next = currentLine + step;
    if (next <= 0) {
        next = 0;
        if (*accum > 0.0) *accum = 0.0;
    } else if (next >= maxLine) {
        next = maxLine;
        if (*accum < 0.0) *accum = 0.0;
    }
    return next - currentLine;
}

CBRect cb_compute_preview_rect(CBRect popoverRect,
                               CBRect anchorRowRect,
                               CBRect screenVisible,
                               double previewW,
                               double previewH,
                               double gap,
                               bool *outFlippedLeft) {
    const double margin = 6.0;
    double maxX = screenVisible.x + screenVisible.w - margin;
    double minX = screenVisible.x + margin;
    double maxY = screenVisible.y + screenVisible.h - margin;
    double minY = screenVisible.y + margin;

    double rightX = popoverRect.x + popoverRect.w + gap;
    double leftX  = popoverRect.x - gap - previewW;
    double x = rightX;
    bool flipped = false;

    if (rightX + previewW <= maxX) {
        x = rightX;
        flipped = false;
    } else if (leftX >= minX) {
        x = leftX;
        flipped = true;
    } else {
        // Choose whichever side has more room and clamp into visibleFrame
        double spaceRight = (screenVisible.x + screenVisible.w) - (popoverRect.x + popoverRect.w);
        double spaceLeft  = popoverRect.x - screenVisible.x;
        if (spaceLeft > spaceRight) {
            x = leftX;
            flipped = true;
        } else {
            x = rightX;
            flipped = false;
        }
        if (x + previewW > maxX) x = maxX - previewW;
        if (x < minX) x = minX;
    }

    // Align card top near highlighted row top (with gentle offset), clamped inside screenVisible
    double desiredTop = anchorRowRect.y + anchorRowRect.h + 24.0;
    if (anchorRowRect.h <= 0.0) {
        desiredTop = popoverRect.y + popoverRect.h;
    }
    double y = desiredTop - previewH;
    if (y + previewH > maxY) y = maxY - previewH;
    if (y < minY) y = minY;

    if (outFlippedLeft) *outFlippedLeft = flipped;
    CBRect out = { x, y, previewW, previewH };
    return out;
}

void cb_rgb_to_hsl(uint8_t r8, uint8_t g8, uint8_t b8, int *outH, int *outS, int *outL) {
    double r = (double)r8 / 255.0;
    double g = (double)g8 / 255.0;
    double b = (double)b8 / 255.0;

    double mx = r;
    if (g > mx) mx = g;
    if (b > mx) mx = b;
    double mn = r;
    if (g < mn) mn = g;
    if (b < mn) mn = b;

    double l = (mx + mn) * 0.5;
    double h = 0.0, s = 0.0;
    double d = mx - mn;

    if (d > 1e-6) {
        s = (l > 0.5) ? (d / (2.0 - mx - mn)) : (d / (mx + mn));
        if (mx == r) {
            h = (g - b) / d + (g < b ? 6.0 : 0.0);
        } else if (mx == g) {
            h = (b - r) / d + 2.0;
        } else {
            h = (r - g) / d + 4.0;
        }
        h *= 60.0;
    }

    int hi = (int)(h + 0.5) % 360;
    if (hi < 0) hi += 360;
    int si = (int)(s * 100.0 + 0.5);
    int li = (int)(l * 100.0 + 0.5);
    if (si < 0) si = 0; else if (si > 100) si = 100;
    if (li < 0) li = 0; else if (li > 100) li = 100;

    if (outH) *outH = hi;
    if (outS) *outS = si;
    if (outL) *outL = li;
}

bool cb_looks_like_code(const char *s, size_t len) {
    if (!s || len < 4) return false;
    size_t scan = len < 512 ? len : 512;
    int codeSignals = 0;

    // Leading JSON / shebang / CLI prefixes
    size_t i = 0;
    while (i < scan && isspace((unsigned char)s[i])) i++;
    if (i < scan) {
        if (s[i] == '{' || s[i] == '[' || s[i] == '<') codeSignals += 2;
        if (i + 1 < scan && s[i] == '#' && s[i + 1] == '!') return true;
        if ((scan - i >= 4 && strncmp(s + i, "git ", 4) == 0) ||
            (scan - i >= 4 && strncmp(s + i, "ssh ", 4) == 0) ||
            (scan - i >= 5 && strncmp(s + i, "curl ", 5) == 0) ||
            (scan - i >= 5 && strncmp(s + i, "make ", 5) == 0) ||
            (scan - i >= 7 && strncasecmp(s + i, "SELECT ", 7) == 0) ||
            (scan - i >= 7 && strncmp(s + i, "import ", 7) == 0) ||
            (scan - i >= 9 && strncmp(s + i, "#include ", 9) == 0)) {
            return true;
        }
    }

    for (size_t k = i; k < scan; k++) {
        char c = s[k];
        if (c == '{' || c == '}' || c == ';' || c == '`' || c == '|') codeSignals++;
        if (k + 1 < scan) {
            char n = s[k + 1];
            if ((c == '=' && n == '=') || (c == '-' && n == '>') ||
                (c == '=' && n == '>') || (c == '&' && n == '&') ||
                (c == ':' && n == ':') || (c == '/' && n == '/')) {
                codeSignals += 2;
            }
        }
        if (codeSignals >= 3) return true;
    }
    return false;
}

// -----------------------------------------------------------------------------
// URL Automation (clipbar://) & Single-Instance Lock Path
// -----------------------------------------------------------------------------

static bool percent_decode_strict(const char *src, size_t srcLen, char *dst, size_t dstCap) {
    if (!src || !dst || dstCap == 0) return false;
    size_t outLen = 0;
    for (size_t i = 0; i < srcLen; i++) {
        unsigned char ch = (unsigned char)src[i];
        if (ch == '%') {
            if (i + 2 >= srcLen) return false;
            int hi = hex_nibble(src[i + 1]);
            int lo = hex_nibble(src[i + 2]);
            if (hi < 0 || lo < 0) return false;
            ch = (unsigned char)((hi << 4) | lo);
            i += 2;
        }
        if (ch < 0x20 || ch >= 0x7F) return false;
        if (outLen + 1 >= dstCap) return false;
        dst[outLen++] = (char)ch;
    }
    dst[outLen] = '\0';
    return true;
}

static bool parse_strict_int(const char *s, int minVal, int maxVal, int *outVal) {
    if (!s || !s[0] || !outVal) return false;
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (end == s || *end != '\0' || v < minVal || v > maxVal) return false;
    *outVal = (int)v;
    return true;
}

bool cb_parse_url_command(const char *urlStr, CBURLAction *outAction, int *outValue) {
    if (outAction) *outAction = CBURLActionNone;
    if (outValue) *outValue = 0;
    if (!urlStr) return false;

    while (*urlStr && isspace((unsigned char)*urlStr)) urlStr++;
    if (strncasecmp(urlStr, "clipbar://", 10) != 0) return false;

    const char *rest = urlStr + 10;
    while (*rest == '/') rest++;
    if (*rest == '\0') return false;

    const char *limit = rest + strlen(rest);
    const char *hash = strchr(rest, '#');
    if (hash && hash < limit) limit = hash;
    const char *qmark = strchr(rest, '?');
    if (qmark && qmark < limit) limit = qmark;
    while (limit > rest && (isspace((unsigned char)limit[-1]) || limit[-1] == '/')) limit--;
    if (limit == rest) return false;

    const char *slash = memchr(rest, '/', (size_t)(limit - rest));
    const char *cmdEnd = slash ? slash : limit;
    const char *argStart = slash ? (slash + 1) : NULL;
    size_t argLen = slash ? (size_t)(limit - argStart) : 0;

    char cmd[32];
    if (!percent_decode_strict(rest, (size_t)(cmdEnd - rest), cmd, sizeof(cmd))) return false;

    char arg[32];
    arg[0] = '\0';
    if (argLen > 0) {
        if (!percent_decode_strict(argStart, argLen, arg, sizeof(arg))) return false;
    }

    if (strcasecmp(cmd, "open") == 0) {
        if (argLen > 0) return false;
        if (outAction) *outAction = CBURLActionOpen;
        return true;
    }
    if (strcasecmp(cmd, "pause") == 0) {
        if (argLen > 0) return false;
        if (outAction) *outAction = CBURLActionPause;
        return true;
    }
    if (strcasecmp(cmd, "resume") == 0) {
        if (argLen > 0) return false;
        if (outAction) *outAction = CBURLActionResume;
        return true;
    }
    if (strcasecmp(cmd, "toggle-pause") == 0) {
        if (argLen > 0) return false;
        if (outAction) *outAction = CBURLActionTogglePause;
        return true;
    }
    if (strcasecmp(cmd, "clear") == 0) {
        if (argLen == 0) {
            if (outAction) *outAction = CBURLActionClearUnpinned;
            return true;
        }
        if (strcasecmp(arg, "all") == 0) {
            if (outAction) *outAction = CBURLActionClearAll;
            return true;
        }
        return false;
    }
    if (strcasecmp(cmd, "copy") == 0) {
        int idx = 1;
        if (argLen > 0) {
            if (!parse_strict_int(arg, 1, kCBMaxCapacity, &idx)) return false;
        }
        if (outAction) *outAction = CBURLActionCopyIndex;
        if (outValue) *outValue = idx;
        return true;
    }
    if (strcasecmp(cmd, "autopaste") == 0) {
        if (strcasecmp(arg, "on") == 0 || strcmp(arg, "1") == 0) {
            if (outAction) *outAction = CBURLActionSetAutoPaste;
            if (outValue) *outValue = 1;
            return true;
        }
        if (strcasecmp(arg, "off") == 0 || strcmp(arg, "0") == 0) {
            if (outAction) *outAction = CBURLActionSetAutoPaste;
            if (outValue) *outValue = 0;
            return true;
        }
        return false;
    }
    return false;
}

void cb_build_lock_path(char *out, size_t cap) {
    if (!out || cap == 0) return;
    char tmpDir[256];
    size_t n = confstr(_CS_DARWIN_USER_TEMP_DIR, tmpDir, sizeof(tmpDir));
    if (n > 0 && n < sizeof(tmpDir)) {
        size_t len = strlen(tmpDir);
        while (len > 1 && tmpDir[len - 1] == '/') tmpDir[--len] = '\0';
        snprintf(out, cap, "%s/clipbar.lock", tmpDir);
    } else {
        snprintf(out, cap, "/tmp/clipbar-%u.lock", (unsigned)getuid());
    }
}

// -----------------------------------------------------------------------------
// Out-of-Process Update Check (zero CFNetwork / NSURLSession in RAM)
// -----------------------------------------------------------------------------

bool cb_parse_semver(const char *s, int *maj, int *min, int *pat) {
    if (!s || !maj || !min || !pat) return false;
    if (*s == 'v' || *s == 'V') s++;
    char *e1 = NULL, *e2 = NULL, *e3 = NULL;
    long a = strtol(s, &e1, 10);
    if (e1 == s || *e1 != '.' || a < 0 || a > 999) return false;
    long b = strtol(e1 + 1, &e2, 10);
    if (e2 == e1 + 1 || b < 0 || b > 999) return false;
    long c = 0;
    if (*e2 == '.') {
        c = strtol(e2 + 1, &e3, 10);
        if (e3 == e2 + 1 || (*e3 != '\0' && *e3 != '\r' && *e3 != '\n') || c < 0 || c > 999) return false;
    } else if (*e2 != '\0' && *e2 != '\r' && *e2 != '\n') {
        return false;
    }
    *maj = (int)a;
    *min = (int)b;
    *pat = (int)c;
    return true;
}

bool cb_is_version_newer(const char *candidate, const char *current) {
    int c1 = 0, c2 = 0, c3 = 0, r1 = 0, r2 = 0, r3 = 0;
    if (!cb_parse_semver(candidate, &c1, &c2, &c3) || !cb_parse_semver(current, &r1, &r2, &r3)) {
        return false;
    }
    if (c1 != r1) return c1 > r1;
    if (c2 != r2) return c2 > r2;
    return c3 > r3;
}

bool cb_extract_github_release_tag(const char *headers, char outTag[16]) {
    if (!headers || !outTag) return false;
    const size_t prefixLen = sizeof(kCBReleaseTagPrefix) - 1;
    const char *p = headers;
    while (*p) {
        const char *lineEnd = strchr(p, '\n');
        size_t lineLen = lineEnd ? (size_t)(lineEnd - p) : strlen(p);
        if (lineLen > 9 && strncasecmp(p, "location:", 9) == 0) {
            const char *v = p + 9;
            const char *limit = p + lineLen;
            while (v < limit && (*v == ' ' || *v == '\t')) v++;
            if ((size_t)(limit - v) > prefixLen && strncmp(v, kCBReleaseTagPrefix, prefixLen) == 0) {
                const char *tagStart = v + prefixLen;
                size_t tagLen = 0;
                while (tagStart + tagLen < limit) {
                    char ch = tagStart[tagLen];
                    if (ch == '\r' || ch == '\n' || ch == ' ' || ch == '?' || ch == '#' || ch == '/') break;
                    tagLen++;
                }
                if (tagLen > 0 && tagLen < 16) {
                    char tmp[16];
                    memcpy(tmp, tagStart, tagLen);
                    tmp[tagLen] = '\0';
                    int a = 0, b = 0, c = 0;
                    if (cb_parse_semver(tmp, &a, &b, &c)) {
                        snprintf(outTag, 16, "v%d.%d.%d", a, b, c);
                        return true;
                    }
                }
            }
        }
        if (!lineEnd) break;
        p = lineEnd + 1;
    }
    return false;
}

bool cb_fetch_latest_version_sync(char outTag[16]) {
    if (!outTag) return false;
    int fds[2];
    if (pipe(fds) != 0) return false;

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, fds[0]);
    posix_spawn_file_actions_addclose(&actions, fds[1]);

    char *const argv[] = {
        (char *)"curl",
        (char *)"--proto", (char *)"=https",
        (char *)"--max-redirs", (char *)"0",
        (char *)"--connect-timeout", (char *)"4",
        (char *)"--max-time", (char *)"6",
        (char *)"-sI",
        (char *)kCBReleasesLatestURL,
        NULL
    };

    pid_t pid = 0;
    int rc = posix_spawn(&pid, "/usr/bin/curl", &actions, NULL, argv, NULL);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[1]);

    if (rc != 0) {
        close(fds[0]);
        return false;
    }

    char buf[2048];
    size_t total = 0;
    while (total < sizeof(buf) - 1) {
        ssize_t n = read(fds[0], buf + total, sizeof(buf) - 1 - total);
        if (n <= 0) break;
        total += (size_t)n;
    }
    buf[total] = '\0';
    close(fds[0]);

    int status = 0;
    waitpid(pid, &status, 0);
    return cb_extract_github_release_tag(buf, outTag);
}
