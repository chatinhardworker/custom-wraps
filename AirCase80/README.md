# AirCase 80 — iOS 16+
AirPods Pro 1. nesil **şarj kutusu** için %80 uyarısı. Uygulama açıkken BLE manufacturer advertising üzerinden yaklaşık %10 adımlı seviye okumayı **dener**. iOS pil bilgisini üçüncü taraf uygulamalar için garanti etmez. Arka planda tarama vaat edilmez. Tahmini yöntem yerel bildirim planlar; uygulama kapatılsa bile iOS bildirimi işleyebilir.

## Build
GitHub Actions macOS/Xcode runner'ında XcodeGen ile imzasız iOS IPA oluşturulur. Actions sayfasındaki AirCase 80 unsigned IPA çalışma çıktısı AirCase80-unsigned-ipa eserini indir. LiveContainer'a aktar. İmzalı IPA değildir.

## Güvenlik
Bu proje private API kullanmaz, kullanıcı verilerini sunucuya göndermez. Kutudan gelen BLE model/batarya paketi başka aynı model cihazlara ait olabilir. Yakınlık ve kararlı iki ölçüm filtresi kullanılır; kesin cihaz kimliği doğrulanamaz.
