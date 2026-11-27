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

## Безкоштовний тест Bluetooth Classic

CI пакує також SmartRay-Bluetooth-unsigned.ipa з тієї ж непідписаної збірки SDK 1.1.0. Цей варіант декларує External Accessory (com.meta.ar.wearable) без Wi-Fi конфігурації та використовує той самий bundle ID. Підписати звичайним безкоштовним Apple ID через Sideloadly; не додавати Wi-Fi entitlement. Для локального тесту, не для App Store. Працездатність цього транспорту на поточній прошивці Gen 2 та після перепідпису не підтверджена. Встановлювати по одному варіанту; після зміни повторити реєстрацію в Meta AI. Якщо 1.1.0 не працює, наступний експеримент — SDK 0.9.0.

## 0.2.0 — Apple-style interface

Four native tabs, automatic/light/dark themes, camera preview and quick actions, local assistant with spoken results, on-device gallery with saved photos and analysis history. The assistant is still local OCR/classification, not conversational AI. Voice questions, Siri, video and cloud AI are not yet implemented. Simulator screenshot states use sample data and do not prove device connectivity.

## 0.2.1

SDK initialization failure no longer blocks the interface. Offline photo analysis, gallery and settings remain available; SDK diagnostics and retry are shown in the app. Debug screenshot mode skips SDK initialization and uses explicitly simulated data. Device connection itself remains unverified.
