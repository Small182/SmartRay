# SmartRay (GPT-Glasses)

Нативний iOS-застосунок для Ray-Ban Meta Gen 2. Версія 0.1.0 — початкова інтеграція, не перевірена на фізичному пристрої.

## Реалізовано в коді

- Реєстрація в Meta AI, callback smartray://, моніторинг доступності, DeviceSession.
- Камера Meta DAT, live preview, знімок JPEG у Фотографії.
- Apple Vision: OCR та класифікація кадру; озвучення розпізнаного тексту.
- Тест локального аналізу через системний вибір фото навіть без окулярів.
- GitHub Actions: збірка непідписаної IPA.

## Збірка

Xcode 26.4+, iOS 17.2+, XcodeGen. Виконати xcodegen generate, відкрити SmartRay.xcodeproj.
SDK Meta DAT 1.1.0, https://github.com/meta/meta-wearables-dat-ios.
Увімкнути Developer Mode в Meta AI. Для локального тесту MetaAppID=0.

## Підпис і обмеження

IPA з Actions непідписана. Для встановлення на iPhone потрібен підпис, наприклад Sideloadly.
Безкоштовна Apple Personal Team може не підтримувати Hotspot Configuration і Access Wi-Fi Information, потрібні DAT 1.1.0 для камери. Sideloadly не надає відсутніх entitlement. Наявність IPA не гарантує доступу до камери. Для тестування з платною командою підписати з SmartRay.entitlements через Xcode.
Наразі не заявлено підтримку відеозапису, голосових запитань, Siri чи хмарного AI. Apple Vision не є GPT; класифікація повертає англомовні категорії. Подальші функції — після перевірки транспорту та підпису. Фото і локальний аналіз не надсилають кадри до AI-сервера.
