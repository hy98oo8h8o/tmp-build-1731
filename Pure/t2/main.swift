// Plain check without Xcode: copy this file as main.swift, then: swiftc Sources/Services/CodeFinder.swift main.swift -o t && ./t
import Foundation

let cases: [(String, String?)] = [
    ("Your verification code is 123456", "123456"),
    ("G-582931 is your Google verification code.", "582931"),
    ("123-456 is your code", "123456"),
    ("Your code: 123 456. Don't share it.", "123456"),
    ("کد تایید شما: ۱۲۳۴۵", "12345"),
    ("کد ورود شما به دیجی\u{200C}کالا: ۵۸۲۱۴۴", "582144"),
    ("كد تأييد: ٤٥٦٧٨٩", "456789"),
    ("بانک ملت\nخرید\nمبلغ: 1,250,000 ریال\nرمز پویا: 48291734\nزمان: 14:05", "48291734"),
    ("مبلغ:1250000\nرمز:12345\nتاریخ:1403/05/12-14:05", "12345"),
    ("رمز\u{200C}پویا 7654321 مبلغ 500000 ریال", "7654321"),
    ("بانک ملی\nبرداشت 1,500,000\nمانده: 25,000,000\n1403/10/05", nil),
    ("برداشت 500000 ریال مانده 1200000 ریال", nil),
    ("کد پیگیری: 12345678", nil),
    ("کد پستی 71345678", nil),
    ("کد ملی 12345678", nil),
    ("کد تخفیف 123456", nil),
    ("Telegram code: 54321\n\nYou can also tap on this link to log in:\nhttps://t.me/login/54321", "54321"),
    ("Your OTP for card 1234 is 567890. Valid for 5 minutes", "567890"),
    ("Account 1234: 556677 is your OTP", "556677"),
    ("Call me at 0912 000 0000", nil),
    ("Call 88881234 for the code", nil),
    ("See you in 2026", nil),
    ("Your code is 2026", "2026"),
    ("2026 is your code", "2026"),
    ("The code of conduct was written back in 2019", nil),
    ("کد تایید سفارش: 1234", "1234"),
    ("سفارش 123456 ارسال شد", nil),
    ("پرداخت شما تایید شد 123456", nil),
    ("Your order 45678 has shipped. Amount $1200", nil),
    ("رمز یکبار مصرف: 958372\nاعتبار 120 ثانیه", "958372"),
    ("کد فعالسازی شما 4821 می باشد", "4821"),
    ("Your Apple ID Code is: 123456. Don't share it with anyone.\n@apple.com #123456", "123456"),
    ("<#> 1234 is your Uber code. abC12345xyz", "1234"),
    ("برای شارژ *780*1234# را بگیرید کد", nil),
    ("Hello 1234", nil),
    ("Password: 654321", "654321"),
    ("رمز ۱۴۰۳۰۵۱۲", "14030512"),
    ("کد شعبه 1234", nil),
    ("Use 735201 to verify your WhatsApp", "735201"),
    ("رمز التحقق هو ١٢٣٤٥٦", "123456"),
    ("کد:۱۲۳۴\u{200F}", "1234"),
    ("Security code 9911, expires at 2026-12-24 10:30", "9911"),
    ("Your code will arrive within 1800 seconds", nil),
    ("کدام 1234", nil),
    ("Hello from the test", nil),
    ("1234", nil),
    ("شماره کارت 6037 رمز دوم 998877", "998877"),
    ("Do not share this code with anyone! Snapp: 48213", "48213"),
]
var wrong = 0
for (text, wanted) in cases where CodeFinder.find(in: text) != wanted {
    wrong += 1
    print("WRONG", text, "wanted", wanted ?? "nil", "got", CodeFinder.find(in: text) ?? "nil")
}
print(cases.count, "cases,", wrong, "wrong")
exit(wrong == 0 ? 0 : 1)
