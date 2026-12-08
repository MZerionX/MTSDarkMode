# Технический лог анализа и верификации сборки (`MTSDarkMode` v4.0.0)

> Документ содержит только технические результаты статического анализа архитектуры, параметры сборки и проверок Mach-O/Metal. Проприетарные файлы `.ipa`, ресурсы приложения и ключи/секреты в репозиторий не включаются.

---

## 1. Целевое приложение

| Параметр | Значение |
|---|---|
| Приложение | «Мой МТС (Беларусь)» (`id979883510`) |
| Bundle ID | `by.mts.mymts` |
| Версия | `3.6.0` (build `4`) |
| Min iOS / SDK | `15.0` / `iphoneos26.2` |
| Движок UI | Flutter 3.38 / Impeller (Dart `3.10.1`) |
| Metal-слой | `FlutterMetalLayer` / `FlutterDrawable` (`flutterPrepareForPresent:`) |
| Встроенные нативные модули | `MTSMoneyBY.framework` (27 цветов `MTS*`), `YMKMapView` (Яндекс.Карты), `WKWebView` (`flutter_inappwebview_ios`) |
| Свободный padding заголовка `Runner` | `2 352` Б (`LC_LOAD_DYLIB` занимает `56` Б, остаётся `2 296` Б) |

---

## 2. Ключевые архитектурные решения и найденные проблемы

1. **Impeller не использует `CAMetalLayer -presentDrawable:`:**
   - Кадр передаётся через `-[FlutterDrawable flutterPrepareForPresent:]` (`0x2bc50` в `Flutter.framework`).
   - Текстуры `BGRA8Unorm_sRGB` / `BGRA10_XR` не поддерживают `access::read_write` compute-шейдеры → используется `MTLBlitCommandEncoder` в private scratch-текстуру + полноэкранный render pass (1 треугольник без vertex-буфера).
   - Учитывается premultiplied alpha, чтобы `FlutterOverlayView` поверх карт/WebView не заливался чёрным.

2. **Причина зависания при сайдлоаде (`errSecMissingEntitlement = -34018`):**
   - Оригинальный Team ID `N5NX4355DU` зашит в `keychain-access-groups` (`N5NX4355DU.by.mts.mymts.keychain`) и `Runner.KeychainService`.
   - При переподписи сторонним сертификатом (LCSign / ESign / Feather / Sideloadly / AltStore) пустая строка `kSecAttrAccessGroup = ""` **тоже** возвращает `-34018` — ключ необходимо полностью удалять из словаря.
   - Секция `DYLD_INTERPOSE` должна объявляться как `section("__DATA,__interpose,interposing")` (`S_INTERPOSING = 0x0d`), иначе `ld64.lld` создаёт `S_REGULAR`.
   - На iOS 26 `__DATA_CONST` защищён от прямой записи → GOT-ребинд выполняется только после успешного `vm_protect(..., VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) == KERN_SUCCESS`.

3. **Причина белой заставки на старте:**
   - В `LaunchScreen.storyboardc/01J-lp-oVM-view-Ze5-6b-2t3.nib` (`NIBArchive`, 50 объектов, `2 984` Б):
     - `obj#6 (UIView)`: белый `UIBackgroundColor` (`obj#33`, `1, 1, 1, 1`).
     - `obj#8 (UIImageView)`: растянут на весь экран (`constraints 41–44`), ресурс `LaunchBackground` (сплошной белый 1×1).
     - `obj#11 (UIImageView)`: `LaunchImage` (`1057×256`, 100% красные непрозрачные пиксели — `153 040` px).
     - `obj#14 (UIImageView)`: `BrandingImage` (`708×306`, 100% тёмные непрозрачные пиксели — `12 479` px, требует перекраски в `#C8CCD2`).
   - В `Main.storyboardc/BYZ-38-t0r-view-8bC-Xf-vdC.nib` (`1 835` Б): `obj#24 (UIColor)` — белый фон корневого `UIView`.
   - Первый статический кадр рисуется процессом `SpringBoard` (`SplashBoard`) до загрузки любых `.dylib` → устраняется через `patch_ipa.py --dark-splash` (7 правок в `LaunchScreen` nib, 4 правки в `Main` nib, без изменения длины и смещений).

4. **Причина невидимого статус-бара в светлой теме (исправлено в v4):**
   - `FlutterViewController -preferredStatusBarStyle` (`0x627d4`) читает ivar `_statusBarStyle` (`setStatusBarStyle:` @ `0x64970`), обновляемый из `FlutterPlatformPlugin -setSystemChromeSystemUIOverlayStyle:` (`0x2da24`).
   - В v3 перехват в тёмной теме перезаписывал кэш на `UIStatusBarStyleLightContent`, а при возврате в светлую тему он не сбрасывался; дополнительно `UIStatusBarStyleDefault` при системной тёмной теме iOS рисует белый текст на белом фоне.
   - В v4 возвращается строго `UIStatusBarStyleLightContent` (тёмная) или `UIStatusBarStyleDarkContent` (светлая).

---

## 3. Цветовые кривые OKLab (`MTSDarkMode.metal`)

| Исходный цвет | `Graphite` (`inv^0.64`) | `OLED Black` (`0.96 * inv^0.48`) |
|---|---|---|
| `#FFFFFF` (фон) | `#101010` | `#000000` |
| `#F2F3F7` (карточка) | `#252628` | `#141417` |
| `#1D2023` (основной текст) | `#C3C7CB` | `#C7CBCF` |
| `#E30611` (красный МТС) | `#F33C33` (оттенок сохранён) | `#F33C33` (оттенок сохранён) |

### Эффект Liquid Glass (`glassMode = 1`)
- Размер uniform-буфера: `sizeof(MTSDarkUniforms) == 32` Б (`_Static_assert`).
- Размытие подложки: 17-точечный диск (`Vogel disc` под золотым углом) с зеркальным продолжением контента выше панели вкладок и радиальным краевым преломлением.
- Автоматическая проверка 3 краевых точек бара (`flatErr < 0.055`, `barLuma > 0.80`, `barChroma < 0.07`) — эффект активируется только на плоской светлой панели навигации.
- Отделение иконок и подписей от фона по `distToBg` (`smoothstep(0.025, 0.135)`), мягкое растворение верхней разделительной линии (`56–62 pt`).

---

## 4. Лог верификации сборки `v4.0.0` (Linux cross-compile, Clang/LLVM 19.1.7, `iPhoneOS16.5.sdk`)

```text
[1] MSL C++ syntax & pixel verification (main MTSDarkMode.metal + inline fallback)
    - Warnings: 0 (-std=c++17 -O2 -Wall -Wextra)
    - Matrix: 24 combos (dark 0..1 x style 0..2 x glass 0..1 x isLinear 0..1), 1152 sample pixels -> 0 NaN/Inf
    - Active MTS red tab icon RGB (Graphite + Glass): (0.953, 0.236, 0.201) -> preserved crisp
    - Full renders verified: graphite_glass, oled_glass, light_glass

[2] Objective-C + ARC compilation (arm64-apple-ios15.0)
    - With MTSDarkShaderGen.h (18,271 B MSL): 0 warnings (-Wall -Wextra -Wundeclared-selector)
    - Standalone (inline fallback MSL):       0 warnings

[3] Linker & Mach-O normalization (ld64.lld-19)
    - Output: MTSDarkMode.dylib (142,960 bytes, mode 0755)
    - install_name: @rpath/MTSDarkMode.dylib (compat 1.0.0, current 4.0.0)
    - Segments (16 KB aligned):
        __TEXT       vm=0x00000  size=0x18000
        __DATA_CONST vm=0x18000  size=0x04000
        __DATA       vm=0x1c000  size=0x04000
        __LINKEDIT   vm=0x20000  size=0x04000 (normalized from 0x2e70)
    - LC_DYLD_CHAINED_FIXUPS: pointer_format=6 (DYLD_CHAINED_PTR_64_OFFSET)
        682 rebases, 284 binds (141 imports)
    - __DATA,__interpose: section type S_INTERPOSING (0x0d), 64 bytes (4 tuples):
        [0] 0xc78 -> _SecItemAdd          (disasm verified: bl #55956 stub, cmp w0, #-34018)
        [1] 0xd50 -> _SecItemCopyMatching
        [2] 0xe28 -> _SecItemUpdate
        [3] 0xfac -> _SecItemDelete
    - __objc_classlist: MTSFloatingGearView (28 methods), MTSDarkMenuHandler (4 methods)
    - Linked system libraries (9, zero external deps):
        Foundation, CoreFoundation, libobjc.A, UIKit, Metal, WebKit,
        CoreGraphics, Security, libSystem.B
    - CS_CodeDirectory: 35/35 SHA-256 pages valid (4096 B page size)
    - SHA-256: 80d63ee70df31aa918b5d7d9cf01809befb3d5fe73f1de63aa21ce6bfb08573c
    - CDHash:  40af4c5e01dd34806a0084371ceb033943618b0b

[4] IPA patcher end-to-end test (patch_ipa.py --dark-splash & --strip-plugins)
    - LC_LOAD_DYLIB '@rpath/MTSDarkMode.dylib' injected (56 B; 2,296 B header pad left)
    - Info.plist FLTDisablePartialRepaint = true
    - LaunchScreen nib NIBArchive round-trip: 2,984 B, 50/50 objects, 7 exact field diffs
    - Main nib NIBArchive round-trip:         1,835 B, 31/31 objects, 4 exact field diffs
    - Frameworks/MTSDarkMode.dylib permissions: 0755
    - Stale _CodeSignature/ removed
```
