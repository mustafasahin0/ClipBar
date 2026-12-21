#ifndef CB_ENGINE_H
#define CB_ENGINE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// -----------------------------------------------------------------------------
// Constants & Limits
// -----------------------------------------------------------------------------

#define kCBMaxCapacity         500
#define kCBDefaultHistoryLimit 200
#define kCBInlineTextCap       4096
#define kCBPreviewCap          192
#define kCBAppNameCap          48
#define kCBBlobFileCap         64
#define kCBThumbFileCap        64
#define kCBMaxTextBytes        (8u * 1024u * 1024u)   // 8 MB cap per text item
#define kCBMaxImageBytes       (32u * 1024u * 1024u)  // 32 MB cap per image item
#define kCBDefaultPreviewDelayMs 1500
#define kCBSwitchPreviewDelayMs  120
#define kCBPreviewHoverGraceMs   280

#define kCBReleasesLatestURL   "https://github.com/mustafasahin0/ClipBar/releases/latest"
#define kCBReleaseTagPrefix    "https://github.com/mustafasahin0/ClipBar/releases/tag/"

// -----------------------------------------------------------------------------
// Enums
// -----------------------------------------------------------------------------

typedef enum {
    CBItemKindText  = 0,
    CBItemKindImage = 1,
    CBItemKindFiles = 2
} CBItemKind;

typedef enum {
    CBPopupPosCursor  = 0,
    CBPopupPosMenuBar = 1,
    CBPopupPosCenter  = 2
} CBPopupPosition;

typedef enum {
    CBPreviewModeAuto   = 0,
    CBPreviewModeManual = 1,
    CBPreviewModeOff    = 2
} CBPreviewMode;

typedef struct {
    double x;
    double y;
    double w;
    double h;
} CBRect;

typedef enum {
    CBUpdateStateIdle      = 0,
    CBUpdateStateChecking  = 1,
    CBUpdateStateUpToDate  = 2,
    CBUpdateStateAvailable = 3,
    CBUpdateStateOffline   = 4
} CBUpdateCheckState;

typedef enum {
    CBURLActionNone          = 0,
    CBURLActionOpen          = 1,
    CBURLActionPause         = 2,
    CBURLActionResume        = 3,
    CBURLActionTogglePause   = 4,
    CBURLActionClearUnpinned = 5,
    CBURLActionClearAll      = 6,
    CBURLActionCopyIndex     = 7,
    CBURLActionSetAutoPaste  = 8
} CBURLAction;

// -----------------------------------------------------------------------------
// Data Structures
// -----------------------------------------------------------------------------

typedef struct {
    uint64_t   id;
    uint64_t   contentHash;
    int64_t    timestamp;
    CBItemKind kind;
    bool       pinned;
    bool       hasExternalBlob;
    bool       hasColor;
    bool       isURL;
    uint8_t    colorR;
    uint8_t    colorG;
    uint8_t    colorB;
    uint32_t   byteLength;
    uint32_t   charCount;
    uint32_t   lineCount;
    uint32_t   imgWidth;
    uint32_t   imgHeight;
    char       preview[kCBPreviewCap];
    char       sourceApp[kCBAppNameCap];
    char       blobFile[kCBBlobFileCap];
    char       thumbFile[kCBThumbFileCap];
    char      *text;       // Heap-allocated UTF-8 (<= kCBInlineTextCap), NULL for images
    uint32_t   textLen;
} CBItem;

typedef struct {
    CBItem  *items;
    size_t   count;
    size_t   capacity;
    size_t   maxItems;
    uint64_t nextId;
} CBHistoryStore;

typedef void (*CBEvictFileCallback)(const char *relPath, void *ctx);

// -----------------------------------------------------------------------------
// Hashing, UTF-8, Preview, Color & Privacy Helpers
// -----------------------------------------------------------------------------

uint64_t cb_hash_bytes(const void *data, size_t len);
size_t   cb_utf8_truncate_len(const char *s, size_t maxBytes);
size_t   cb_utf8_prev_char_index(const char *s, size_t len);
void     cb_normalize_preview(const char *src, size_t srcLen,
                              char *dst, size_t dstCap,
                              uint32_t *outLines, uint32_t *outChars);
bool     cb_parse_hex_color(const char *s, size_t len, uint8_t *r, uint8_t *g, uint8_t *b);
bool     cb_looks_like_url(const char *s, size_t len);

bool     cb_is_concealed_pasteboard_type(const char *uti);
bool     cb_is_ignored_bundle_id(const char *bundleId);
size_t   cb_clamp_history_limit(size_t limit);

// -----------------------------------------------------------------------------
// History Store Operations
// -----------------------------------------------------------------------------

void     cb_store_init(CBHistoryStore *store, size_t maxItems);
void     cb_store_free(CBHistoryStore *store);
void     cb_store_set_max_items(CBHistoryStore *store, size_t maxItems,
                                CBEvictFileCallback onEvict, void *ctx);

// Returns pointer to added/promoted item inside store (valid until next mutation), or NULL on failure.
// If duplicate existed, updates timestamp/sourceApp, promotes to top of its section, and sets *outWasDuplicate = true.
const CBItem *cb_store_add_item(CBHistoryStore *store,
                                const CBItem *templateItem,
                                const char *inlineText, size_t inlineTextLen,
                                bool *outWasDuplicate,
                                CBEvictFileCallback onEvict, void *ctx);

const CBItem *cb_store_find_by_id(const CBHistoryStore *store, uint64_t id, size_t *outIndex);
bool     cb_store_toggle_pin(CBHistoryStore *store, uint64_t id);
bool     cb_store_promote_by_id(CBHistoryStore *store, uint64_t id, int64_t nowTs);
bool     cb_store_delete_by_id(CBHistoryStore *store, uint64_t id,
                               CBEvictFileCallback onEvict, void *ctx);
size_t   cb_store_clear_unpinned(CBHistoryStore *store, CBEvictFileCallback onEvict, void *ctx);
size_t   cb_store_clear_all(CBHistoryStore *store, CBEvictFileCallback onEvict, void *ctx);

// -----------------------------------------------------------------------------
// Fast Pure-C Multi-Token & Fuzzy Search
// -----------------------------------------------------------------------------

int      cb_search_score(const CBItem *item, const char *query);
size_t   cb_store_filter(const CBHistoryStore *store, const char *query,
                         size_t *outIndices, size_t maxOut);

// -----------------------------------------------------------------------------
// Compact Atomic Binary Persistence
// -----------------------------------------------------------------------------

bool     cb_store_save_file(const CBHistoryStore *store, const char *path);
bool     cb_store_load_file(CBHistoryStore *store, const char *path);

// -----------------------------------------------------------------------------
// Formatting, URL Automation, Lock Path & Out-of-Process Update Check
// -----------------------------------------------------------------------------

void     cb_format_relative_time(int64_t itemTs, int64_t nowTs, char *out, size_t cap);
void     cb_format_exact_time(int64_t itemTs, int64_t nowTs, char *out, size_t cap);
void     cb_format_byte_size(uint32_t bytes, char *out, size_t cap);
void     cb_format_item_meta(const CBItem *item, int64_t nowTs, char *out, size_t cap);

// Preview Sidecar Geometry & Presentation Helpers
CBRect   cb_compute_preview_rect(CBRect popoverRect,
                                 CBRect anchorRowRect,
                                 CBRect screenVisible,
                                 double previewW,
                                 double previewH,
                                 double gap,
                                 bool *outFlippedLeft);
void     cb_rgb_to_hsl(uint8_t r, uint8_t g, uint8_t b, int *outH, int *outS, int *outL);
bool     cb_looks_like_code(const char *s, size_t len);
int      cb_clamp_preview_delay_ms(int ms);
int      cb_preview_scroll_step(double *accum,
                                double deltaY,
                                bool precise,
                                double lineHeight,
                                int currentLine,
                                int maxLine);

bool     cb_parse_url_command(const char *urlStr, CBURLAction *outAction, int *outValue);
void     cb_build_lock_path(char *out, size_t cap);

bool     cb_parse_semver(const char *s, int *maj, int *min, int *pat);
bool     cb_is_version_newer(const char *candidate, const char *current);
bool     cb_extract_github_release_tag(const char *headers, char outTag[16]);
bool     cb_fetch_latest_version_sync(char outTag[16]);

#ifdef __cplusplus
}
#endif

#endif // CB_ENGINE_H
