// Does this text message contain a verification code? Plain C, no system calls: tested on the PC (work/code-test).
// Careful on purpose: a missed code costs a look at the SIM phone's texts, a wrong hit sends a private text around.
// A number counts when it has 4-8 digits, stands alone, and a word like "code" or "رمز" is close by.
#pragma once
#include <stdint.h>

#define CD_MAX 1500
typedef struct { const uint16_t *w; int kind; } cd_word;         // 2 strong, 1 weak, -1 "the number after this is something else"
#define CD(k, s) { (const uint16_t *)u##s, k }

// Spelled the way cd_clean leaves them: small letters, Persian ی and ک, no hamza, no half-spaces.
static const cd_word cd_words[] = {
    // other kinds of "code" (longer phrases win over the plain word)
    CD(-1, "کد تخفیف"), CD(-1, "کد پستی"), CD(-1, "کدپستی"), CD(-1, "کد رهگیری"), CD(-1, "کد پیگیری"), CD(-1, "کد ملی"), CD(-1, "کد مرسوله"),
    CD(-1, "کد سفارش"), CD(-1, "کد هدیه"), CD(-1, "کد مشتری"), CD(-1, "کد اشتراک"), CD(-1, "کد پذیرش"), CD(-1, "کد دستوری"), CD(-1, "کد معرف"),
    CD(-1, "کد شعبه"), CD(-1, "کد قرعه کشی"), CD(-1, "کد محصول"), CD(-1, "کد کالا"), CD(-1, "کد نوبت"),
    CD(-1, "discount code"), CD(-1, "promo code"), CD(-1, "zip code"), CD(-1, "postal code"), CD(-1, "gift code"), CD(-1, "tracking code"),
    CD(-1, "coupon code"), CD(-1, "voucher code"), CD(-1, "area code"), CD(-1, "referral code"), CD(-1, "order code"), CD(-1, "product code"),
    // real codes
    CD(2, "کد"), CD(2, "کدتایید"), CD(2, "کدورود"), CD(2, "کدفعالسازی"), CD(2, "رمز"), CD(2, "رمزپویا"), CD(2, "رمزعبور"), CD(2, "رمزیکبار"),
    CD(2, "پویا"), CD(2, "گذرواژه"), CD(2, "پسورد"), CD(2, "code"), CD(2, "otp"), CD(2, "passcode"), CD(2, "password"), CD(2, "pin"), CD(2, "2fa"),
    CD(1, "تایید"), CD(1, "ورود"), CD(1, "فعالسازی"), CD(1, "verification"), CD(1, "verify"), CD(1, "login"), CD(1, "log in"), CD(1, "sign in"), CD(1, "authentication"),
    // what other numbers are called
    CD(-1, "مبلغ"), CD(-1, "مانده"), CD(-1, "موجودی"), CD(-1, "برداشت"), CD(-1, "واریز"), CD(-1, "خرید"), CD(-1, "کارت"), CD(-1, "تلفن"), CD(-1, "تماس"),
    CD(-1, "شماره"), CD(-1, "سفارش"), CD(-1, "فاکتور"), CD(-1, "قبض"), CD(-1, "پلاک"), CD(-1, "پیگیری"), CD(-1, "رهگیری"), CD(-1, "بدهی"), CD(-1, "تاریخ"),
    CD(-1, "سال"), CD(-1, "قیمت"), CD(-1, "پیامک"), CD(-1, "سرشماره"), CD(-1, "قسط"), CD(-1, "شناسه"),
    CD(-1, "amount"), CD(-1, "balance"), CD(-1, "card"), CD(-1, "ending"), CD(-1, "phone"), CD(-1, "call"), CD(-1, "tel"), CD(-1, "order"), CD(-1, "invoice"),
    CD(-1, "ref"), CD(-1, "reference"), CD(-1, "tracking"), CD(-1, "total"), CD(-1, "flight"), CD(-1, "price"), CD(-1, "bill"), CD(-1, "text"), CD(-1, "year"),
};
static const uint16_t *const cd_units[] = {                      // directly after a number: an amount, a time span, a size
    (const uint16_t *)u"ریال", (const uint16_t *)u"تومان", (const uint16_t *)u"تومن", (const uint16_t *)u"درصد", (const uint16_t *)u"هزار", (const uint16_t *)u"میلیون",
    (const uint16_t *)u"گیگ", (const uint16_t *)u"مگ", (const uint16_t *)u"امتیاز", (const uint16_t *)u"روز", (const uint16_t *)u"دقیقه", (const uint16_t *)u"ثانیه",
    (const uint16_t *)u"rial", (const uint16_t *)u"irr", (const uint16_t *)u"toman", (const uint16_t *)u"usd", (const uint16_t *)u"eur", (const uint16_t *)u"dollar",
    (const uint16_t *)u"$", (const uint16_t *)u"€", (const uint16_t *)u"%", (const uint16_t *)u"gb", (const uint16_t *)u"mb", (const uint16_t *)u"point", (const uint16_t *)u"minute", (const uint16_t *)u"second",
};

static int cd_digit(uint16_t c) { return c >= '0' && c <= '9'; }
static int cd_latin(uint16_t c) { return c >= 'a' && c <= 'z'; }
static int cd_letter(uint16_t c) { return cd_latin(c) || (c >= 0x0621 && c <= 0x064A) || (c >= 0x066E && c <= 0x06D3); }

static int cd_clean(const uint16_t *s, int n, uint16_t *o) {
    int m = 0;
    for (int i = 0; i < n && m < CD_MAX; i++) {
        uint16_t c = s[i];
        if ((c >= 0x064B && c <= 0x065F) || c == 0x0670 || c == 0x0640) continue;                    // vowel marks, stretched letters
        if (c == 0x200E || c == 0x200F || (c >= 0x202A && c <= 0x202E) || (c >= 0x2066 && c <= 0x2069) || c == 0xFEFF || c == 0x200D) continue;   // invisible
        if (c >= 'A' && c <= 'Z') c += 32;
        else if (c >= 0x06F0 && c <= 0x06F9) c = (uint16_t)(c - 0x06F0 + '0');
        else if (c >= 0x0660 && c <= 0x0669) c = (uint16_t)(c - 0x0660 + '0');
        else if (c == 0x0623 || c == 0x0625 || c == 0x0622) c = 0x0627;
        else if (c == 0x0626 || c == 0x064A || c == 0x0649) c = 0x06CC;
        else if (c == 0x0643) c = 0x06A9;
        else if (c == 0x066B) c = '.'; else if (c == 0x066C) c = ',';
        else if (c == 0x060C) c = ';';
        else if (c == 0x200C || c == 0x00A0 || c == '\n' || c == '\r' || c == '\t') c = ' ';
        else if (c == 0x2013 || c == 0x2014 || c == 0x2011 || c == 0x2212) c = '-';
        if (c == ' ' && m && o[m - 1] == ' ') continue;
        o[m++] = c;
    }
    return m;
}
static int cd_match(const uint16_t *t, int n, int at, const uint16_t *w) {      // length when the word starts here, else 0
    int k = 0; while (w[k]) { if (at + k >= n || t[at + k] != w[k]) return 0; k++; }
    return k;
}
static int cd_is_amount(const uint16_t *t, int n, int from, int to) {
    int a = to; while (a < n && a < to + 2 && (t[a] == ' ' || t[a] == '/' || t[a] == '-')) a++;
    for (unsigned i = 0; i < sizeof(cd_units) / sizeof(*cd_units); i++) if (cd_match(t, n, a, cd_units[i])) return 1;
    int b = from - 1; if (b >= 0 && t[b] == ' ') b--;
    return b >= 0 && (t[b] == '$' || t[b] == 0x20AC || t[b] == 0xA3);
}
// Part of something longer: an amount, date, time, phone or card number, link, USSD code, order name?
static int cd_is_part(const uint16_t *t, int n, int from, int to) {
    uint16_t l = from > 0 ? t[from - 1] : ' ', r = to < n ? t[to] : ' ';
    int ld = from > 1 && cd_digit(t[from - 2]), rd = to + 1 < n && cd_digit(t[to + 1]);
    if (l == '+' || l == '*' || r == '*' || r == '#' || l == '/' || l == '=' || l == '?' || l == '&' || l == '_' || r == '_' || r == '@') return 1;
    if (cd_latin(l) || cd_latin(r)) return 1;
    if (l == '-' && from > 1 && cd_latin(t[from - 2]) && !(from == 2 || !cd_latin(t[from - 3]))) return 1;     // "ord-1234", but not "g-123456"
    if (ld && (l == ',' || l == '.' || l == ':' || l == '-' || l == '\'')) return 1;
    if (rd && (r == ',' || r == '.' || r == ':' || r == '-' || r == '/' || r == '\'')) return 1;
    // groups with spaces: 0912 345 6789, 6037 9911 2233 4455
    int a = from, b = to, digits = 0;
    while (a > 1 && t[a - 1] == ' ' && cd_digit(t[a - 2])) { a--; while (a > 0 && cd_digit(t[a - 1])) a--; }
    while (b + 1 < n && t[b] == ' ' && cd_digit(t[b + 1])) { b++; while (b < n && cd_digit(t[b])) b++; }
    for (int i = a; i < b; i++) digits += cd_digit(t[i]);
    if (digits > to - from && digits >= 9 && (t[a] == '0' || (a > 0 && t[a - 1] == '+') || digits == 16)) return 1;
    return 0;
}

// 1 = yes; *start and *length then say where the number is in the CLEANED text (only the test looks at them).
static int cd_find(const uint16_t *text, int length, uint16_t *t, int *start, int *len) {
    int n = cd_clean(text, length, t);
    struct { int from, to, kind; } an[160]; int na = 0;
    for (int i = 0; i < n && na < 160; ) {
        int best = 0, kind = 0;
        if (i == 0 || !(cd_letter(t[i - 1]) || cd_digit(t[i - 1])))
            for (unsigned w = 0; w < sizeof(cd_words) / sizeof(*cd_words); w++) {
                int k = cd_match(t, n, i, cd_words[w].w);
                if (k > best && (i + k >= n || !cd_letter(t[i + k]))) { best = k; kind = cd_words[w].kind; }
            }
        if (best) { an[na].from = i; an[na].to = i + best; an[na].kind = kind; na++; i += best; } else i++;
    }
    for (int i = 0; i < n; ) {
        if (!cd_digit(t[i])) { i++; continue; }
        int j = i; while (j < n && cd_digit(t[j])) j++;
        int from = i, to = j, digits = j - i; i = j;
        // "123-456" and "123 456"
        if (digits == 3 && j + 4 <= n && (t[j] == '-' || t[j] == ' ') && cd_digit(t[j + 1]) && cd_digit(t[j + 2]) && cd_digit(t[j + 3]) && !(j + 4 < n && cd_digit(t[j + 4]))) { to = j + 4; digits = 6; i = to; }
        if (digits < 4 || digits > 8 || cd_is_part(t, n, from, to) || cd_is_amount(t, n, from, to)) continue;
        // what is the number called? The last word before it, with no other number in between
        int isYour = cd_match(t, n, to, (const uint16_t *)u" is your") != 0;                         // "123456 is your Google verification code"
        int stop = from; while (stop > 0 && !cd_digit(t[stop - 1])) stop--;
        int named = 0, gap = 0, strong = 0, weak = 0;
        for (int a = na - 1; a >= 0; a--) if (an[a].to <= from && an[a].from >= stop) { named = an[a].kind; gap = from - an[a].to; break; }
        for (int a = 0; a < na; a++) {
            if (an[a].kind < 0) continue;
            int before = an[a].to <= from, d = before ? from - an[a].to : an[a].from - to;
            if (an[a].kind == 2 && d <= (before || isYour ? 40 : 25)) strong = 1;
            if (an[a].kind == 1 && d <= (before ? 22 : 12)) weak = 1;
        }
        if (named < 0 && gap <= 15 && !(isYour && strong)) continue;
        if (digits == 4) {                                       // a year, unless it is plainly "code: 2024"
            int y = (t[from] - '0') * 1000 + (t[from + 1] - '0') * 100 + (t[from + 2] - '0') * 10 + (t[from + 3] - '0');
            if (((y >= 1380 && y <= 1420) || (y >= 1990 && y <= 2050)) && !(named == 2 && gap <= 4) && !(isYour && strong)) continue;
        }
        if (strong || weak) { *start = from; *len = to - from; return 1; }
    }
    return 0;
}
static int cd_has_code(const uint16_t *text, int length) { uint16_t clean[CD_MAX]; int a, b; return cd_find(text, length, clean, &a, &b); }
