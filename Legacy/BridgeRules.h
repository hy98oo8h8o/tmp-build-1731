// The rules behind "old texts, call history, contacts, carrier codes": plain C without iOS, so all of it is tested on the PC
// (D:/arcring/work/data-test). Nothing here writes anything.
#pragma once
#include <stdint.h>
#include <stddef.h>

// ---------- old texts (sms.db, opened read-only) ----------
// ?1 = only rows below this one (0 = from the newest), ?2 = how many rows. Never goes past the newest 500 usable rows, so the
// main app's "next" ends by itself. Our own texts often have no sender row: then the other side is the chat's address, but
// only in a chat with one person (style 45). Group chats: received texts under their sender, our own ones are left out.
#define BR_SMS_USABLE "m.text IS NOT NULL AND LENGTH(m.text) > 0 AND IFNULL(m.item_type,0) = 0"
#define BR_SMS_PAGE \
    "SELECT m.ROWID, m.text, IFNULL(m.date,0), m.is_from_me, IFNULL(m.is_read,0), " \
    "CASE WHEN m.is_from_me = 1 THEN IFNULL((SELECT c.chat_identifier FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id " \
    "WHERE j.message_id = m.ROWID AND c.style = 45 LIMIT 1), " \
    "CASE WHEN EXISTS (SELECT 1 FROM chat_message_join j WHERE j.message_id = m.ROWID) THEN '' ELSE IFNULL(h.id,'') END) " \
    "ELSE IFNULL(h.id,'') END " \
    "FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id " \
    "WHERE " BR_SMS_USABLE " AND (?1 <= 0 OR m.ROWID < ?1) " \
    "AND m.ROWID >= (SELECT IFNULL(MIN(r),0) FROM (SELECT m.ROWID AS r FROM message m WHERE " BR_SMS_USABLE " ORDER BY m.ROWID DESC LIMIT 500)) " \
    "ORDER BY m.ROWID DESC LIMIT ?2"
#define BR_SMS_GUID "SELECT guid, IFNULL(date,0) FROM message WHERE ROWID = ?1"

// ---------- call history (CallHistory.storedata, opened read-only) ----------
// ?1 = skip so many, ?2 = how many. Phone calls only (type 1), no FaceTime.
#define BR_CALLS_PAGE \
    "SELECT Z_PK, IFNULL(ZUNIQUE_ID,''), IFNULL(CAST(ZADDRESS AS TEXT),''), IFNULL(ZDATE,0), IFNULL(ZDURATION,0), IFNULL(ZORIGINATED,0), IFNULL(ZANSWERED,0) " \
    "FROM ZCALLRECORD WHERE IFNULL(ZCALLTYPE,1) = 1 ORDER BY ZDATE DESC, Z_PK DESC LIMIT ?2 OFFSET ?1"
enum { BR_SMS_PER_PAGE = 40, BR_CALLS_PER_PAGE = 40, BR_CALLS_MAX = 200, BR_PAGE_BYTES = 40000, BR_CONTACTS_PER_PAGE = 40, BR_CONTACTS_MAX = 5000 };

// Apple's dates: seconds since 2001, or nanoseconds since iOS 11 (and in restored databases). Returns milliseconds since 1970.
static int64_t br_ms(double d) { if (d > 1e12 || d < -1e12) d /= 1e9; return d <= 0 ? 0 : (int64_t)((d + 978307200.0) * 1000.0); }

// ---------- phone numbers ----------
// Digits only (Persian and Arabic digits too). Returns how many, at most 32.
static int br_digits(const uint16_t *s, int n, char *out) {
    int k = 0;
    for (int i = 0; i < n && k < 32; i++) {
        uint16_t c = s[i];
        if (c >= 0x06F0 && c <= 0x06F9) c = (uint16_t)(c - 0x06F0 + '0'); else if (c >= 0x0660 && c <= 0x0669) c = (uint16_t)(c - 0x0660 + '0');
        if (c >= '0' && c <= '9') out[k++] = (char)c;
    }
    return k;
}
// Same line? Equal digits, or +98 912... = 0098 912... = 0912...: what is left without 00/0 at the front must be the end of the
// other one, and at least 10 digits long. Strict on purpose: this decides which contact is changed or deleted.
static int br_same_number(const uint16_t *a, int na, const uint16_t *b, int nb) {
    char x[32], y[32]; int p = br_digits(a, na, x), q = br_digits(b, nb, y), i = 0, j = 0;
    if (!p || !q) return 0;
    if (p == q) { int k = 0; while (k < p && x[k] == y[k]) k++; if (k == p) return 1; }
    int plusA = 0, plusB = 0;                                  // written with a country code?
    for (int k = 0; k < na; k++) if (a[k] == '+') plusA = 1;
    for (int k = 0; k < nb; k++) if (b[k] == '+') plusB = 1;
    if (!plusA && p > 2 && x[0] == '0' && x[1] == '0') { i = 2; plusA = 1; } else if (!plusA && x[0] == '0') i = 1;
    if (!plusB && q > 2 && y[0] == '0' && y[1] == '0') { j = 2; plusB = 1; } else if (!plusB && y[0] == '0') j = 1;
    int l = p - i, m = q - j, n = l < m ? l : m;
    if (n < 10) return 0;
    if (l != m && (plusA && plusB)) return 0;                  // two full numbers of different length
    if (l != m && (l > m ? !plusA : !plusB)) return 0;         // the longer one must be the one with the country code
    if ((l > m ? l - m : m - l) > 3) return 0;                 // country codes have 1 to 3 digits
    for (int k = 1; k <= n; k++) if (x[p - k] != y[q - k]) return 0;
    return 1;
}

// ---------- carrier codes ----------
// Writes the clean code (*141#) to out (64 bytes) and returns its length. 0 = not a carrier code, -1 = refused.
// Refused: everything that changes the PIN or uses the PUK (**04, **042, **05, **052): a typing error there locks the SIM card.
static int br_carrier_code(const uint16_t *s, int n, char *out) {
    int k = 0, digits = 0;
    for (int i = 0; i < n; i++) {
        uint16_t c = s[i];
        if (c >= 0x06F0 && c <= 0x06F9) c = (uint16_t)(c - 0x06F0 + '0'); else if (c >= 0x0660 && c <= 0x0669) c = (uint16_t)(c - 0x0660 + '0');
        if (c == ' ') continue;
        if (!((c >= '0' && c <= '9') || c == '*' || c == '#') || k >= 60) return 0;
        if (c >= '0' && c <= '9') digits++;
        out[k++] = (char)c;
    }
    out[k] = 0;
    if (k < 3 || !digits || (out[0] != '*' && out[0] != '#') || out[k - 1] != '#') return 0;   // without # at the end it would be a normal call
    int i = 0; while (out[i] == '*' || out[i] == '#') i++;
    if (out[i] == '0' && (out[i + 1] == '4' || out[i + 1] == '5') && (out[i + 2] == '*' || (out[i + 2] == '2' && out[i + 3] == '*'))) return -1;
    return k;
}

// ---------- fingerprint of the contacts (FNV-1a, 64 bit) ----------
#define BR_HASH_START 0xCBF29CE484222325ULL
static uint64_t br_hash(uint64_t h, const void *data, size_t n) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 0x100000001B3ULL; }
    h ^= 0xFF; h *= 0x100000001B3ULL;                          // end mark: "ab"+"c" is not "a"+"bc"
    return h;
}

// ---------- the "find my phone" sound: 44.1 kHz, two tones in turn, a pause each second ----------
static int16_t br_tone(uint32_t i) {
    uint32_t t = i % 44100; if (t >= 35280) return 0;
    uint32_t f = (t / 4410) & 1 ? 2600 : 2000, ph = (uint32_t)(((uint64_t)t * f * 65536u) / 44100u) & 0xFFFF;
    int32_t v = ph < 32768 ? (int32_t)ph * 2 - 32768 : 98304 - (int32_t)ph * 2;    // triangle: loud on a small speaker, no libm
    v = v * 2; if (v > 30000) v = 30000; if (v < -30000) v = -30000;
    return (int16_t)v;
}
