#include "../src/CBEngine.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, msg) do { \
    if (cond) { g_pass++; } \
    else { fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, (msg)); g_fail++; } \
} while (0)

typedef struct {
    int  count;
    char lastEvicted[64];
} EvictTracker;

static void track_evict(const char *relPath, void *ctx) {
    EvictTracker *et = (EvictTracker *)ctx;
    if (!et) return;
    et->count++;
    if (relPath) strlcpy(et->lastEvicted, relPath, sizeof(et->lastEvicted));
}

static CBItem make_text_item(const char *text, const char *app, int64_t ts) {
    CBItem it;
    memset(&it, 0, sizeof(it));
    size_t len = strlen(text);
    it.kind = CBItemKindText;
    it.timestamp = ts;
    it.byteLength = (uint32_t)len;
    it.contentHash = cb_hash_bytes(text, len);
    if (app) strlcpy(it.sourceApp, app, sizeof(it.sourceApp));
    cb_normalize_preview(text, len, it.preview, sizeof(it.preview), &it.lineCount, &it.charCount);
    it.hasColor = cb_parse_hex_color(text, len, &it.colorR, &it.colorG, &it.colorB);
    it.isURL = !it.hasColor && cb_looks_like_url(text, len);
    return it;
}

static void test_hashing_and_utf8(void) {
    uint64_t h1 = cb_hash_bytes("hello", 5);
    uint64_t h2 = cb_hash_bytes("hello", 5);
    uint64_t h3 = cb_hash_bytes("hello!", 6);
    CHECK(h1 == h2, "identical bytes produce identical hash");
    CHECK(h1 != h3, "different bytes produce different hash");

    // Multi-byte UTF-8: Turkish + emoji ("şğü 🚀")
    const char *utf8 = "\xC5\x9F\xC4\x9F\xC3\xBC \xF0\x9F\x9A\x80";
    // Bytes: 2 + 2 + 2 + 1 + 4 = 11 bytes
    CHECK(cb_utf8_truncate_len(utf8, 3) == 2, "truncate never splits 2-byte UTF-8 char");
    CHECK(cb_utf8_truncate_len(utf8, 9) == 7, "truncate never splits 4-byte emoji");
    CHECK(cb_utf8_truncate_len(utf8, 11) == 11, "truncate preserves full string");
    CHECK(cb_utf8_prev_char_index(utf8, 11) == 7, "prev_char steps back across 4-byte emoji");
    CHECK(cb_utf8_prev_char_index(utf8, 7) == 6, "prev_char steps back across ASCII space");
    CHECK(cb_utf8_prev_char_index(utf8, 6) == 4, "prev_char steps back across 2-byte char");
}

static void test_preview_color_url(void) {
    char prev[128];
    uint32_t lines = 0, chars = 0;
    const char *multi = "  hello\n\tworld  \n  ClipBar  \n";
    cb_normalize_preview(multi, strlen(multi), prev, sizeof(prev), &lines, &chars);
    CHECK(strcmp(prev, "hello world ClipBar") == 0, "preview collapses whitespace & newlines");
    CHECK(lines == 3, "line count ignores single trailing newline");
    CHECK(chars == (uint32_t)strlen(multi), "ASCII char count matches");

    // Whitespace-only input
    cb_normalize_preview("   \n\t ", 6, prev, sizeof(prev), &lines, &chars);
    CHECK(strstr(prev, "whitespace") != NULL, "whitespace-only preview gets readable placeholder");

    // Hex colors
    uint8_t r = 0, g = 0, b = 0;
    CHECK(cb_parse_hex_color("#FF453A", 7, &r, &g, &b) && r == 255 && g == 69 && b == 58, "6-digit hex color");
    CHECK(cb_parse_hex_color("  #0af ", 7, &r, &g, &b) && r == 0 && g == 0xAA && b == 0xFF, "3-digit hex color with whitespace");
    CHECK(!cb_parse_hex_color("#12345", 6, &r, &g, &b), "reject invalid 5-digit hex");
    CHECK(!cb_parse_hex_color("hello", 5, &r, &g, &b), "reject non-hex");

    // URL detection
    CHECK(cb_looks_like_url("https://github.com/p0deje/Maccy", 31), "detects https URL");
    CHECK(cb_looks_like_url("http://localhost:8080/test", 26), "detects http URL");
    CHECK(!cb_looks_like_url("https://example.com with spaces", 31), "rejects sentence containing URL");
    CHECK(!cb_looks_like_url("ftp://files.local", 17), "rejects non-http scheme");
}

static void test_privacy_filters(void) {
    CHECK(cb_is_concealed_pasteboard_type("org.nspasteboard.ConcealedType"), "concealed type detected");
    CHECK(cb_is_concealed_pasteboard_type("org.nspasteboard.TransientType"), "transient type detected");
    CHECK(cb_is_concealed_pasteboard_type("com.agilebits.onepassword"), "1Password marker detected");
    CHECK(!cb_is_concealed_pasteboard_type("public.utf8-plain-text"), "plain text allowed");

    CHECK(cb_is_ignored_bundle_id("com.apple.Passwords"), "Apple Passwords ignored");
    CHECK(cb_is_ignored_bundle_id("com.1password.1password"), "1Password ignored");
    CHECK(cb_is_ignored_bundle_id("com.bitwarden.desktop"), "Bitwarden ignored");
    CHECK(!cb_is_ignored_bundle_id("com.apple.Terminal"), "Terminal allowed");
}

static void test_store_dedupe_pin_evict(void) {
    CBHistoryStore st;
    cb_store_init(&st, 50);
    EvictTracker ev;
    memset(&ev, 0, sizeof(ev));

    CBItem t1 = make_text_item("first clip", "Safari", 1000);
    CBItem t2 = make_text_item("second clip", "Terminal", 1010);
    CBItem t3 = make_text_item("first clip", "Notes", 1020); // duplicate of t1

    bool dup = false;
    const CBItem *a1 = cb_store_add_item(&st, &t1, "first clip", 10, &dup, track_evict, &ev);
    CHECK(a1 != NULL && !dup && st.count == 1, "added first item");
    uint64_t id1 = a1->id;

    const CBItem *a2 = cb_store_add_item(&st, &t2, "second clip", 11, &dup, track_evict, &ev);
    CHECK(a2 != NULL && !dup && st.count == 2, "added second item");
    CHECK(st.items[0].id == a2->id, "newest item sits at index 0");
    uint64_t id2 = a2->id;

    // Adding duplicate of first promotes it back to index 0 and updates sourceApp & timestamp
    const CBItem *a3 = cb_store_add_item(&st, &t3, "first clip", 10, &dup, track_evict, &ev);
    CHECK(a3 != NULL && dup && st.count == 2, "duplicate collapsed without increasing count");
    CHECK(st.items[0].id == id1, "duplicate promoted to top");
    CHECK(strcmp(st.items[0].sourceApp, "Notes") == 0 && st.items[0].timestamp == 1020, "duplicate updated metadata");

    // Pin second item -> moves above unpinned first item!
    CHECK(cb_store_toggle_pin(&st, id2), "pin succeeded");
    CHECK(st.items[0].id == id2 && st.items[0].pinned, "pinned item moves to top");
    CHECK(st.items[1].id == id1 && !st.items[1].pinned, "unpinned follows pinned");

    // Clear unpinned preserves pinned item
    size_t cleared = cb_store_clear_unpinned(&st, track_evict, &ev);
    CHECK(cleared == 1 && st.count == 1 && st.items[0].id == id2, "clear unpinned keeps pinned");

    // Fill beyond limit (50) and verify eviction callback fires on oldest unpinned blob
    for (int i = 0; i < 60; i++) {
        char buf[64];
        snprintf(buf, sizeof(buf), "item number %d", i);
        CBItem ti = make_text_item(buf, "Code", 2000 + i);
        snprintf(ti.blobFile, sizeof(ti.blobFile), "blobs/%d.txt", i);
        ti.hasExternalBlob = true;
        cb_store_add_item(&st, &ti, buf, strlen(buf), &dup, track_evict, &ev);
    }
    CHECK(st.count == 50, "store clamped to maxItems=50");
    CHECK(st.items[0].id == id2 && st.items[0].pinned, "pinned item survives overflow eviction");
    CHECK(ev.count == 11, "eviction callback invoked for each evicted item (60+1-50 = 11)");

    // Clear all removes everything including pinned
    size_t allCleared = cb_store_clear_all(&st, track_evict, &ev);
    CHECK(allCleared == 50 && st.count == 0, "clear all empties store");

    cb_store_free(&st);
}

static void test_search_and_ranking(void) {
    CBHistoryStore st;
    cb_store_init(&st, 200);
    bool dup = false;

    CBItem a = make_text_item("git push origin main", "Terminal", 100);
    CBItem b = make_text_item("https://github.com/mustafasahin0/ClipBar", "Safari", 101);
    CBItem c = make_text_item("#FF453A", "Figma", 102);
    CBItem d = make_text_item("general notes about meetings", "Notes", 103);

    cb_store_add_item(&st, &a, "git push origin main", 20, &dup, NULL, NULL);
    cb_store_add_item(&st, &b, "https://github.com/mustafasahin0/ClipBar", 40, &dup, NULL, NULL);
    cb_store_add_item(&st, &c, "#FF453A", 7, &dup, NULL, NULL);
    cb_store_add_item(&st, &d, "general notes about meetings", 28, &dup, NULL, NULL);

    size_t out[16];
    CHECK(cb_store_filter(&st, "", out, 16) == 4, "empty query returns all 4");
    CHECK(cb_store_filter(&st, "git main", out, 16) == 1, "multi-token search matches git + main");
    CHECK(strcmp(st.items[out[0]].preview, "git push origin main") == 0, "multi-token matched exact clip");
    CHECK(cb_store_filter(&st, "safari", out, 16) == 1, "sourceApp search finds Safari clip");
    CHECK(cb_store_filter(&st, "color", out, 16) == 1, "kind keyword 'color' finds hex swatch");
    CHECK(cb_store_filter(&st, "url", out, 16) == 1, "kind keyword 'url' finds URL");
    CHECK(cb_store_filter(&st, "cb", out, 16) >= 1, "fuzzy subsequence 'cb' matches ClipBar");
    CHECK(cb_store_filter(&st, "zzzznotfound", out, 16) == 0, "non-matching query returns 0");

    cb_store_free(&st);
}

static void test_binary_persistence(void) {
    const char *path = "/tmp/test_clipbar_history.bin";
    unlink(path);

    CBHistoryStore s1;
    cb_store_init(&s1, 200);
    bool dup = false;

    CBItem t1 = make_text_item("pinned secret-free snippet", "Notes", 1700000000);
    const CBItem *p1 = cb_store_add_item(&s1, &t1, "pinned secret-free snippet", 26, &dup, NULL, NULL);
    cb_store_toggle_pin(&s1, p1->id);

    CBItem img;
    memset(&img, 0, sizeof(img));
    img.kind = CBItemKindImage;
    img.timestamp = 1700000100;
    img.contentHash = 0xDEADBEEFCAFEBABEULL;
    img.byteLength = 54321;
    img.imgWidth = 1920;
    img.imgHeight = 1080;
    img.hasExternalBlob = true;
    strlcpy(img.preview, "Image 1920x1080 (53 KB)", sizeof(img.preview));
    strlcpy(img.sourceApp, "Preview", sizeof(img.sourceApp));
    strlcpy(img.blobFile, "images/abc.png", sizeof(img.blobFile));
    strlcpy(img.thumbFile, "images/abc_thumb.png", sizeof(img.thumbFile));
    cb_store_add_item(&s1, &img, NULL, 0, &dup, NULL, NULL);

    CHECK(cb_store_save_file(&s1, path), "atomic binary save succeeds");

    CBHistoryStore s2;
    cb_store_init(&s2, 200);
    CHECK(cb_store_load_file(&s2, path), "binary load succeeds");
    CHECK(s2.count == 2, "loaded item count matches");
    CHECK(s2.items[0].pinned && strcmp(s2.items[0].text, "pinned secret-free snippet") == 0, "pinned text preserved");
    CHECK(s2.items[1].kind == CBItemKindImage && s2.items[1].imgWidth == 1920 &&
          strcmp(s2.items[1].blobFile, "images/abc.png") == 0, "image metadata preserved");

    // Corrupt file should fail gracefully without crashing
    FILE *f = fopen(path, "wb");
    if (f) { fwrite("BAD!", 1, 4, f); fclose(f); }
    CHECK(!cb_store_load_file(&s2, path), "corrupt file rejected cleanly");
    CHECK(s2.count == 2, "existing store untouched when corrupt load fails");

    unlink(path);
    cb_store_free(&s1);
    cb_store_free(&s2);
}

static void test_url_and_updater(void) {
    CBURLAction act = CBURLActionNone;
    int val = 0;

    CHECK(cb_parse_url_command("clipbar://open", &act, &val) && act == CBURLActionOpen, "url open");
    CHECK(cb_parse_url_command("clipbar://pause", &act, &val) && act == CBURLActionPause, "url pause");
    CHECK(cb_parse_url_command("clipbar://resume", &act, &val) && act == CBURLActionResume, "url resume");
    CHECK(cb_parse_url_command("clipbar://clear", &act, &val) && act == CBURLActionClearUnpinned, "url clear");
    CHECK(cb_parse_url_command("clipbar://clear/all", &act, &val) && act == CBURLActionClearAll, "url clear/all");
    CHECK(cb_parse_url_command("clipbar://copy/3", &act, &val) && act == CBURLActionCopyIndex && val == 3, "url copy/3");
    CHECK(cb_parse_url_command("clipbar://autopaste/on", &act, &val) && act == CBURLActionSetAutoPaste && val == 1, "url autopaste/on");
    CHECK(cb_parse_url_command("clipbar://autopaste/off", &act, &val) && act == CBURLActionSetAutoPaste && val == 0, "url autopaste/off");
    CHECK(!cb_parse_url_command("quietbar://open", &act, &val), "rejects wrong scheme");
    CHECK(!cb_parse_url_command("clipbar://copy/9999", &act, &val), "rejects out-of-range copy index");

    CHECK(cb_is_version_newer("v1.0.1", "v1.0.0"), "semver patch upgrade");
    CHECK(cb_is_version_newer("v1.2.0", "v1.1.9"), "semver minor upgrade");
    CHECK(!cb_is_version_newer("v1.0.0", "v1.0.0"), "same version not newer");
    CHECK(!cb_is_version_newer("v0.9.9", "v1.0.0"), "older version not newer");

    char tag[16] = {0};
    const char *hdr = "HTTP/2 302 \r\nlocation: https://github.com/mustafasahin0/ClipBar/releases/tag/v1.2.3\r\n";
    CHECK(cb_extract_github_release_tag(hdr, tag) && strcmp(tag, "v1.2.3") == 0, "extracts GitHub release tag");

    char rel[32];
    cb_format_relative_time(1000, 1020, rel, sizeof(rel));
    CHECK(strcmp(rel, "just now") == 0, "relative time just now");
    cb_format_relative_time(1000, 1300, rel, sizeof(rel));
    CHECK(strcmp(rel, "5m ago") == 0, "relative time 5m ago");
}

static void test_preview_geometry_and_helpers(void) {
    CBRect screen = { 0.0, 0.0, 1440.0, 900.0 };

    // 1. Normal right-side placement when popover sits near left/center
    CBRect popL = { 200.0, 300.0, 356.0, 412.0 };
    CBRect row1 = { 208.0, 620.0, 340.0, 30.0 };
    bool flipped = true;
    CBRect r1 = cb_compute_preview_rect(popL, row1, screen, 360.0, 220.0, 8.0, &flipped);
    CHECK(!flipped, "places preview on right when room exists");
    CHECK(r1.x == 564.0, "right placement is popover right edge + 8pt gap");
    CHECK(r1.y >= 6.0 && r1.y + r1.h <= 894.0, "right placement stays inside screen bounds");

    // 2. Automatic left flip when popover sits near right edge (e.g. menu bar status icon!)
    CBRect popR = { 1070.0, 450.0, 356.0, 412.0 };
    CBRect row2 = { 1078.0, 780.0, 340.0, 30.0 };
    CBRect r2 = cb_compute_preview_rect(popR, row2, screen, 360.0, 240.0, 8.0, &flipped);
    CHECK(flipped, "flips preview to left near right screen edge");
    CHECK(r2.x == 702.0, "left placement is popover left edge - gap - width");
    CHECK(r2.y + r2.h <= 894.0 && r2.y >= 6.0, "left flip clamped cleanly vertically");

    // 3. Secondary display with negative X origin and bottom edge clamping
    CBRect secScreen = { -1920.0, 0.0, 1920.0, 1080.0 };
    CBRect popBot = { -1600.0, 20.0, 356.0, 412.0 };
    CBRect rowBot = { -1592.0, 80.0, 340.0, 30.0 };
    CBRect r3 = cb_compute_preview_rect(popBot, rowBot, secScreen, 360.0, 300.0, 8.0, &flipped);
    CHECK(!flipped && r3.x == -1236.0, "handles negative secondary display coordinates");
    CHECK(r3.y == 6.0, "clamps bottom edge cleanly to screenVisible.y + margin");

    // 4. RGB -> HSL conversions
    int h = 0, s = 0, l = 0;
    cb_rgb_to_hsl(255, 0, 0, &h, &s, &l);
    CHECK(h == 0 && s == 100 && l == 50, "pure red -> HSL(0, 100, 50)");
    cb_rgb_to_hsl(0, 255, 0, &h, &s, &l);
    CHECK(h == 120 && s == 100 && l == 50, "pure green -> HSL(120, 100, 50)");
    cb_rgb_to_hsl(10, 132, 255, &h, &s, &l); // #0A84FF Apple systemBlue
    CHECK(h >= 208 && h <= 212 && s == 100 && l >= 51 && l <= 53, "#0A84FF -> ~HSL(210, 100, 52)");
    cb_rgb_to_hsl(128, 128, 128, &h, &s, &l);
    CHECK(s == 0 && l == 50, "neutral gray has 0 saturation");

    // 5. Code vs prose heuristic
    CHECK(cb_looks_like_code("{\"name\": \"ClipBar\", \"ram\": 11.5}", 34), "detects JSON as code");
    CHECK(cb_looks_like_code("git push origin main", 20), "detects git CLI as code");
    CHECK(cb_looks_like_code("SELECT id FROM items WHERE pinned = 1;", 38), "detects SQL as code");
    CHECK(!cb_looks_like_code("Remember to pick up groceries on the way home.", 46), "treats plain sentence as prose");

    // 6. Preview delay clamping & exact time formatting
    CHECK(cb_clamp_preview_delay_ms(20) == 100, "clamps min delay to 100ms");
    CHECK(cb_clamp_preview_delay_ms(1500) == 1500, "preserves Maccy default 1500ms");
    CHECK(cb_clamp_preview_delay_ms(99999) == 5000, "clamps max delay to 5000ms");

    char exact[64];
    cb_format_exact_time(1700000000, 1700000120, exact, sizeof(exact));
    CHECK(strstr(exact, "Today ") != NULL && strstr(exact, "2m ago") != NULL, "formats today exact + relative time");

    // 7. Preview scroll stepping (precise trackpad + discrete wheel + boundary clamping)
    double accum = 0.0;
    CHECK(cb_preview_scroll_step(&accum, -8.0, true, 16.5, 0, 20) == 0, "sub-line trackpad delta accumulates without stepping");
    CHECK(cb_preview_scroll_step(&accum, -9.0, true, 16.5, 0, 20) == 1, "accumulated trackpad delta steps down 1 line");
    CHECK(cb_preview_scroll_step(&accum, -50.0, true, 16.5, 1, 20) == 3, "fast trackpad swipe steps multiple lines down");
    CHECK(cb_preview_scroll_step(&accum, 34.0, true, 16.5, 4, 20) == -2, "trackpad upward swipe steps lines up");

    // Boundary overshoot clamping ensures immediate direction reversal
    accum = 0.0;
    CHECK(cb_preview_scroll_step(&accum, -100.0, true, 16.5, 18, 20) == 2, "clamps downward scroll at maxLine");
    CHECK(accum == 0.0, "zeroes downward overshoot at bottom bound");
    CHECK(cb_preview_scroll_step(&accum, 16.5, true, 16.5, 20, 20) == -1, "reversing upward from bottom responds immediately");
    accum = 0.0;
    CHECK(cb_preview_scroll_step(&accum, 50.0, true, 16.5, 0, 20) == 0 && accum == 0.0, "clamps upward scroll at top bound");

    // Discrete mouse wheel notches & non-scrollable guard
    accum = 0.0;
    CHECK(cb_preview_scroll_step(&accum, -1.0, false, 16.5, 0, 20) == 2, "discrete wheel notch scrolls 2 lines down");
    CHECK(cb_preview_scroll_step(&accum, 1.0, false, 16.5, 2, 20) == -2, "discrete wheel notch scrolls 2 lines up");
    CHECK(cb_preview_scroll_step(&accum, -50.0, true, 16.5, 0, 0) == 0 && accum == 0.0, "non-scrollable content never steps");
}

int main(void) {
    test_hashing_and_utf8();
    test_preview_color_url();
    test_privacy_filters();
    test_store_dedupe_pin_evict();
    test_search_and_ranking();
    test_binary_persistence();
    test_url_and_updater();
    test_preview_geometry_and_helpers();

    printf("ClipBar tests: %d passed, %d failed\n", g_pass, g_fail);
    return (g_fail == 0) ? 0 : 1;
}
