# Changelog

Все заметные изменения в **MTSDarkMode** (`by.mts.mymts` v3.6.0, iOS 15.0+, `arm64`).

---

## [v4.2.1] — 2026-12-08

### Исправлено
- **Зелёное мигание экрана (1–2 сек) при выборе любой настройки (а также при быстром переключении темы и появлении клавиатуры со стеклом):**
  - Убран вызов `[fvc.view.layer setNeedsDisplay]` (и лишний `[fvc.view setNeedsLayout]`) из `MTSRefreshAllUIOnMain`. Так как `FlutterMetalLayer` наследуется напрямую от `CALayer` (не `CAMetalLayer`), `setNeedsDisplay` без мгновенной подмены `layer.contents` заставлял CoreAnimation сбрасывать GPU `IOSurface` в `CABackingStore` через `-[FlutterView drawLayer:inContext:]` → синхронный `takeScreenshot:UncompressedImage`. На экранах Display P3 (`MTLPixelFormatBGRA10_XR`, `552`) в Impeller (Flutter 3.38) `ToScreenshotFormat(kB10G10R10A10XR)` возвращает `kUnknown`, который `FlutterView.mm` рисует как `RGBA8888` — из-за этого белый `#FFFFFF` превращается в `#80DF80`, серые карточки `#F2F3F7` в `#80DB80` / `#00D980`, а тёмный фон `#101010` в `#006800` до следующего Metal-кадра.
- **Мгновенная перерисовка статичного экрана без мигания:** заменено на чистый GPU-запрос следующего кадра через `-[FlutterViewController textureFrameAvailable:]` (`Shell::OnPlatformViewMarkTextureFrameAvailable` → `ScheduleFrame(false)`) с проверками `isViewLoaded`, `view.window`, `isDisplayingFlutterUI` и `engine != nil`.

### Контрольные суммы (`v4.2.1`)
- `MTSDarkMode.dylib`: `143 168` байт (`current_version 4.2.1`, 35/35 SHA-256 страниц `CS_CodeDirectory`)
- SHA-256: `798cfb45936873027433a769341c8f2aa9b1bdbd15483434013a806ce120d145`
- CDHash: `dfd16febd11d974db15ec3516cee4a09380e5bee`

---

## [v4.2.0] — 2026-12-08

### Изменено
- **Жест открытия настроек:** заменён с одиночного тапа тремя пальцами на **двойной тап одним пальцем** (`numberOfTouchesRequired = 1`, `numberOfTapsRequired = 2`).
- Добавлен `UIGestureRecognizerDelegate` (`shouldRecognizeSimultaneouslyWithGestureRecognizer: -> YES`, `shouldReceiveTouch:`): жест устанавливается только на основные окна приложения (`MTSIsMainAppWindow`, не срабатывает на окне клавиатуры), игнорирует касания плавающей кнопки `⚙` и нативных элементов `UIControl` / `UITextField` / `UITextView`, не блокирует скролл и обычные нажатия Flutter.
- Обновлены тексты меню, подсказки при скрытии `⚙` и лог инициализации (`v4.2`).

### Документация
- Добавлен логотип проекта `assets/logo.png` (`512×512` RGBA PNG с прозрачным фоном в стиле МТС Dark Mode + Liquid Glass) и центрированная шапка в `README.md`.

### Контрольные суммы (`v4.2.0`)
- `MTSDarkMode.dylib`: `143 168` байт (`current_version 4.2.0`, 35/35 SHA-256 страниц `CS_CodeDirectory`)
- SHA-256: `52ccecbda5250ab666b053b56ebe4901a6424d4f10af26c404bcdeeb0cabe60d`
- CDHash: `e6e9913bcfa0511165bf9ef356228e647ef96828`

---

## [v4.1.0] — 2026-12-08

### Исправлено
- **Позиция и масштаб стеклянной капсулы навигации (`@2x` / `@3x`):** `UIWindow.contentScaleFactor` на iOS всегда возвращает `1.0`, из-за чего на `@3x`-экранах (например, iPhone 16 Pro `1206 px` = `402 pt × 3`) капсула рисовалась в 3 раза меньше и сползала в нижнюю полосу `Home Indicator` под вкладками. Теперь масштаб берётся из `windowScene.screen.scale` с прямой перепроверкой по фактической ширине Metal-текстуры (`tex.width / window.bounds.width`).
- Точная центровка капсулы под реальную 56 pt панель вкладок «Мой МТС» (`pillTop = safeBottom + 56 pt`, `pillBot = safeBottom + 1 pt`, `marginX = 9 pt`, `radius = 28.5 pt`) — симметричные отступы ~10 pt сверху иконок и снизу подписей.

### Улучшено
- Размытие подложки Liquid Glass заменено на мягкий **5×5 Gaussian blur** (пропорционально растущий вглубь капсулы) — без кольцевых артефактов вокруг тонкого текста.
- Усилен контраст Fresnel-блика и плавное сглаживание краёв текста вкладок (`smoothstep(0.02, 0.21)`).

### Контрольные суммы (`v4.1.0`)
- `MTSDarkMode.dylib`: `142 960` байт (`current_version 4.1.0`, 35/35 SHA-256 страниц `CS_CodeDirectory`)
- SHA-256: `3e652b59bef1dca6ed3285c5549ff9e83e10e84e87f0818694adfb60b028a654`
- CDHash: `acbcf0bf9512644fb2a46d4c12e554e09d86cfd3`

---

## [v4.0.0] — 2026-12-08

### Добавлено
- **Опциональное стекло для навигации** (*«Стекло для навигации: Выкл / Вкл ✓»*, ключ `com.mtsdark.glassNav`, по умолчанию выкл):
  - Metal-шейдер рисует парящую **Liquid Glass**-капсулу поверх нижней панели вкладок Flutter с мягким 17-точечным размытием (`Vogel disc`), краевым преломлением, бликом по контуру (Fresnel rim) и мягкой тенью.
  - Иконки и кириллические подписи вкладок отделяются маской от фона и остаются полностью чёткими.
  - Работает **как в тёмной (`Graphite` / `OLED Black` / `Classic`), так и в светлой теме** (в светлой — пропуск инверсии + только стекло).
  - Автоматически скрывается при открытой клавиатуре (`UIKeyboardWillShowNotification` / `UIKeyboardWillHideNotification`) и на экранах без плоской светлой панели вкладок (камера, карты, фото).
  - Лёгкая полупрозрачная подложка под верхний статус-бар.
  - Прозрачный blur-фон (`UINavigationBarAppearance` / `UITabBarAppearance`) для нативного модуля **«МТС Деньги»** (`MTSMoneyBY.framework`).
- **Нативный `UIGlassEffect` (iOS 26+)** для плавающей кнопки **`⚙`** через безопасный динамический поиск класса в runtime (`objc_getClass("UIGlassEffect")`), с автоматическим откатом на `UIBlurEffectStyleSystemThinMaterial*` на iOS 15–25 и при включённом «Понижении прозрачности».
- **3-слойное затемнение сплэш-скрина в `.dylib`:**
  1. Хуки `+[UIImage imageNamed:]`, `imageNamed:inBundle:compatibleWithTraitCollection:`, `imageNamed:inBundle:withConfiguration:` (быстрый путь по длине имени 13/16 символов): `LaunchBackground` → 1×1 `#101011`/`#000000`, `BrandingImage` → `#C8CCD2`.
  2. Все splash-хуки `FlutterViewController`: `splashScreenFromStoryboard:`, `loadDefaultSplashScreenView`, `installSplashScreenViewIfNecessary`, `setSplashScreenView:`, `viewDidLoad`, `viewWillAppear:`.
  3. Плавный тёмный экран-переход при скрытии сплэша, если асинхронный Metal-шейдер ещё компилируется (жёсткий лимит `1.2 с`, без риска зависания).
- **Расширенный `--dark-splash` в `patch_ipa.py` и GitHub Actions:** безопасный in-place патч `NIBArchive` (без сдвига смещений) для обоих статических storyboard-файлов — `LaunchScreen.storyboardc/01J-lp-oVM-view-Ze5-6b-2t3.nib` и `Main.storyboardc/BYZ-38-t0r-view-8bC-Xf-vdC.nib`.

### Изменено
- **Жест открытия настроек:** изменён с двойного на **одиночный тап тремя пальцами** (`numberOfTouchesRequired = 3`, `numberOfTapsRequired = 1`).
- Размер структуры `MTSDarkUniforms` зафиксирован через `_Static_assert(sizeof == 32)` (16-байтное выравнивание, синхронно между C и MSL).

### Исправлено
- **Невидимый статус-бар в светлой теме:** устранена ошибка кэширования `_statusBarStyle = LightContent` внутри `FlutterPlatformPlugin` / `FlutterViewController` и поведения `UIStatusBarStyleDefault` при системной тёмной теме iOS. Добавлены хуки `preferredStatusBarStyle`, `statusBarStyle`, `setStatusBarStyle:` и симметричное обновление `setSystemChromeSystemUIOverlayStyle:` — в тёмной теме всегда `UIStatusBarStyleLightContent`, в светлой всегда `UIStatusBarStyleDarkContent`.

### Контрольные суммы (`v4.0.0`)
- `MTSDarkMode.dylib`: `142 960` байт (`current_version 4.0.0`, 9 системных библиотек Apple, 35/35 SHA-256 страниц `CS_CodeDirectory`)
- SHA-256: `80d63ee70df31aa918b5d7d9cf01809befb3d5fe73f1de63aa21ce6bfb08573c`
- CDHash: `40af4c5e01dd34806a0084371ceb033943618b0b`

---

## [v3.0.0] — 2026-12-08

### Добавлено
- **Плавающая кнопка-шестерёнка (`MTSFloatingGearView`, `38×38 pt`):**
  - Нативный `UIVisualEffectView` + SF Symbol `gearshape.fill`, автоматическая адаптация под тёмную/светлую тему.
  - Обычный тап — меню настроек; удержание `0.45 с` — быстрое переключение Тёмная ↔ Светлая; перетаскивание с пружинным прилипанием к левому/правому краю в пределах `safeAreaInsets` и сохранением позиции в `NSUserDefaults`.
  - Автоприглушение до `alpha = 0.42` через `3.5 с` бездействия; переключатель видимости в меню.
  - Автоматический вывод поверх новых `subview` (`UIWindow -didAddSubview:` с защитой от рекурсии) и адаптация при смене размеров/safeArea (`layoutSubviews`).
- **Пиксельная классификация изображений сплэша (`MTSClassifySplashImage`):**
  - `LaunchBackground` (сплошной белый 1×1 `UIImageView`) → `#101011` / `#000000`.
  - `LaunchImage` (красный логотип МТС) → без изменений.
  - `BrandingImage` (чёрный монохромный текст на прозрачном фоне) → перекраска в `#C8CCD2`.
- Опция `--dark-splash` в `patch_ipa.py` для патчинга `LaunchScreen.storyboardc/01J-lp-oVM-view-Ze5-6b-2t3.nib`.

### Исправлено
- Раннее определение системной темы iOS до появления `UIWindow` (`UIWindowScene` → `UIScreen` → кэш `com.mtsdark.lastDark`).
- Ранний фоновый прогрев Metal-шейдера (`MTSWarmupMetalEarly`) ещё на этапе показа заставки.

### Контрольные суммы (`v3.0.0`)
- `MTSDarkMode.dylib`: `125 424` байт
- SHA-256: `4062260742cf352804c0931a2d84723dcdb1050166bcfdedd1d412215ff9bfa6`
- CDHash: `d396ab927372590863f18ec72fa6fc5a993d7774`

---

## [v2.0.0] — 2026-12-08

### Исправлено (зависание на белой заставке при переподписи)
- Выявлена корневая причина зависания даже чистого переподписанного `.ipa` (LCSign / ESign / Sideloadly): жёстко прописанная группа Keychain `N5NX4355DU.by.mts.mymts.keychain` вызывала `errSecMissingEntitlement (-34018)` в `flutter_secure_storage` / `Runner.KeychainService` до снятия сплэша.
- Реализован **3-уровневый zero-crash фикс `-34018`** (при валидных правах TrollStore ничего не подменяется):
  1. `DYLD_INTERPOSE` (`__DATA,__interpose`, тип секции `S_INTERPOSING = 0x0d`) для `SecItemAdd`, `SecItemCopyMatching`, `SecItemUpdate`, `SecItemDelete`.
  2. Чистый ObjC-хук `_TtC22flutter_secure_storage31SwiftFlutterSecureStoragePlugin -handleMethodCall:result:` (работает даже при `dlopen` / LoadControl).
  3. Защищённый GOT-ребинд с `vm_protect(..., VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)` (без `SIGBUS` на iOS 26 с RO-блокировкой `__DATA_CONST`).
- Добавлен sandbox-fallback для `NSFileManager -containerURLForSecurityApplicationGroupIdentifier:` (`Library/Application Support/MTSGroupFallback/`).
- Переведена компиляция Metal-библиотеки и `MTLRenderPipelineState` в полностью **асинхронный неблокирующий режим** (`newLibraryWithSource:completionHandler:` + `newRenderPipelineStateWithDescriptor:completionHandler:`).
- Минимизирован `__attribute__((constructor))` и добавлена защита от двойной инъекции (`MTS_DARK_MODE_LOADED`).
- Удалены лишние хуки `-[NSBundle infoDictionary]` и `-[FlutterMetalLayer tryNextTexture]`, убрана неиспользуемая линковка `QuartzCore`.
- Нормализован `LC_DYLD_CHAINED_FIXUPS` (`pointer_format` `2 → 6`, `DYLD_CHAINED_PTR_64_OFFSET`) и выравнивание `__LINKEDIT.vmsize` по 16 КБ.

### Контрольные суммы (`v2.0.0`)
- `MTSDarkMode.dylib`: `106 960` байт
- SHA-256: `a8833c92d7e1066adc8f1818e474015980c3dd30a4bef59ba7c67d65597df193`
- CDHash: `834295142f5f7ac96b1fd7f732fcca11b897b62a`

---

## [v1.0.0] — 2026-12-08

### Первый релиз
- Автономный zero-dependency `MTSDarkMode.dylib` (`arm64`, iOS 15.0+) для `by.mts.mymts` v3.6.0 (Flutter 3.38 / Impeller).
- Metal-шейдер в цветовом пространстве **OKLab** (`Graphite`, `OLED Black`, `Classic HSL Invert`, приглушение акцентов) через blit в private scratch-текстуру + fullscreen render pass на `-[FlutterDrawable flutterPrepareForPresent:]` (поддержка sRGB и Wide Gamut P3 `BGRA10_XR` / `BGR10_XR`, корректная работа с premultiplied alpha).
- Автоматическое включение `FLTDisablePartialRepaint = YES` и `framebufferOnly = NO` на `FlutterMetalLayer`.
- Нативная тёмная палитра для **«МТС Деньги»** (`MTSMoneyBY.framework`, 27 цветов).
- Ночной режим для **Яндекс.Карт** (`YMKMapView -setNightModeEnabled:YES`).
- Опциональная тёмная CSS-инъекция для `WKWebView` / `flutter_inappwebview_ios`.
- Кроссплатформенный Python-патчер `patch_ipa.py`, скрипт сборки `build.sh` и workflow `.github/workflows/build.yml`.
- Скрытое меню настроек (в v1–v3: двойной тап тремя пальцами).

### Контрольные суммы (`v1.0.0`)
- `MTSDarkMode.dylib`: `88 560` байт (`f2f27c7c...`)
