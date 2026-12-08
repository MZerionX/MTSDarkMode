<p align="center">
  <img src="assets/logo.png" width="144" height="144" alt="MTSDarkMode Logo" />
</p>

<h1 align="center">MTSDarkMode</h1>

<p align="center">
  <img src="https://img.shields.io/badge/iOS-15.0%2B-007AFF?logo=apple&logoColor=white" alt="iOS 15.0+" />
  <img src="https://img.shields.io/badge/arch-arm64-2ea44f" alt="Arch arm64" />
  <img src="https://img.shields.io/badge/version-v4.2.0-E30611" alt="Version v4.2.0" />
  <img src="https://img.shields.io/badge/dependencies-none-6e5494" alt="Zero Dependencies" />
  <img src="https://img.shields.io/badge/license-MIT-blue" alt="License MIT" />
  <a href="https://github.com/MZerionX/MTSDarkMode/actions/workflows/build.yml"><img src="https://github.com/MZerionX/MTSDarkMode/actions/workflows/build.yml/badge.svg" alt="Build" /></a>
</p>

<p align="center">
  Тёмная тема (OKLab Metal-шейдер), <b>Liquid Glass</b>-навигация и sideload-фикс Keychain <code>-34018</code> для <b>«Мой МТС (Беларусь)»</b>
</p>

Автономный `.dylib`-твик **без внешних зависимостей** (не требуются Substrate, ElleKit, Theos или джейлбрейк), добавляющий полноценную тёмную тему, опциональную **Liquid Glass**-навигацию и встроенный sideload-фикс Keychain `-34018` для приложения **«Мой МТС (Беларусь)»** (`by.mts.mymts` v3.6.0, Flutter 3.38 / Impeller).

> **Готовый `.dylib`:** скачайте из раздела [Releases](https://github.com/MZerionX/MTSDarkMode/releases) или соберите с предкомпилированным `.metallib` через вкладку [Actions](https://github.com/MZerionX/MTSDarkMode/actions).
>
> **История версий:** [CHANGELOG.md](CHANGELOG.md) • **Технический лог и проверки сборки:** [BUILD_LOG.md](BUILD_LOG.md)

---

## Возможности (v4.2.0)

- **Управление настройками — двойной тап одним пальцем + стеклянная кнопка `⚙`:**
  - **Двойной тап одним пальцем** в любом месте экрана мгновенно открывает меню настроек (не перехватывает нажатия клавиатуры, кнопки `⚙` и нативных полей ввода).
  - **Плавающая кнопка `⚙`** (`38×38 pt`): на **iOS 26+** использует нативный **`UIGlassEffect` (Liquid Glass)** с интерактивной реакцией, на **iOS 15–25** — `UIVisualEffectView` с размытием.
    - **Тап** — открыть меню настроек.
    - **Удержание (~0.45 с)** — быстрое переключение **Тёмная ↔ Светлая**.
    - **Перетаскивание** — прилипает к левому/правому краю с учётом выреза / Dynamic Island и полоски Home, сохраняет позицию.
    - **Автоприглушение** до `alpha 0.42` через `3.5 с` бездействия (кнопку можно скрыть прямо в меню).
- **Стекло для навигации *(опционально, вкл/выкл в меню)*:**
  - Превращает нижнюю панель вкладок Flutter в парящую **Liquid Glass**-капсулу с мягким **5×5 Gaussian**-размытием прокручиваемого контента, краевым преломлением, бликом по контуру (Fresnel rim) и мягкой тенью.
  - Иконки и подписи вкладок отделяются маской и остаются **абсолютно чёткими**.
  - Работает **и в тёмной (`Graphite` / `OLED` / `Classic`), и в светлой теме**.
  - Автоматически скрывается при открытой клавиатуре и на полноэкранных экранах без светлой панели вкладок (камера, карты, фото).
  - Добавляет лёгкую стеклянную подложку под верхний статус-бар и blur-оформление `UINavigationBar` / `UITabBar` в нативном модуле **«МТС Деньги»**.
- **Основной интерфейс (Flutter / Impeller, OKLab Metal-шейдер):**
  - Перехватывает кадр в `-[FlutterDrawable flutterPrepareForPresent:]` (blit в private scratch + fullscreen render pass) и инвертирует только перцептивную яркость в пространстве **OKLab**.
  - Фирменный **красный МТС**, синий, зелёный, оранжевый и жёлтый **сохраняют оттенки**.
  - Полностью **асинхронная неблокирующая компиляция Metal** — не подвешивает главный/объединённый поток Flutter 3.38.
  - Корректно обрабатывает premultiplied alpha (`FlutterOverlayView`), sRGB и Wide Gamut P3 (`BGRA10_XR` / `BGR10_XR`).
  - Автоматически включает `FLTDisablePartialRepaint = YES` (без мерцания от частичной перерисовки Impeller).
- **Тёмная заставка МТС при запуске:**
  - **Внутри `.dylib` (3 слоя):** перехват `+[UIImage imageNamed:*]` (`LaunchBackground` → `#101011`/`#000000`, `BrandingImage` → `#C8CCD2`, красный `LaunchImage` без изменений), все splash-хуки `FlutterViewController`, а также тёмный экран-переход на время холодной компиляции Metal (максимум `1.2 с`).
  - **Статический кадр iOS SpringBoard (с 0-й секунды):** флаг `--dark-splash` в `patch_ipa.py` (и переключатель в GitHub Actions) безопасно патчит `LaunchScreen.storyboardc` и `Main.storyboardc` в вашем `.ipa` без сдвига смещений `NIBArchive`.
- **Корректный статус-бар в любой теме:**
  - В тёмной теме — всегда белый (`UIStatusBarStyleLightContent`), в светлой — всегда чёткий чёрный (`UIStatusBarStyleDarkContent`), включая сценарий *«iOS тёмная + в твике Всегда светлая»*.
- **Встроенный sideload-фикс зависания (`errSecMissingEntitlement = -34018`):**
  - 3 уровня перехвата (`DYLD_INTERPOSE` `S_INTERPOSING` для `SecItem*`, чистый ObjC-хук `SwiftFlutterSecureStoragePlugin` для `dlopen`/LoadControl, защищённый GOT-ребинд через `vm_protect(..., VM_PROT_COPY)` без `SIGBUS` на iOS 26). В **TrollStore** (при сохранённых правах) запросы проходят без изменений.
  - Sandbox-fallback для `NSFileManager -containerURLForSecurityApplicationGroupIdentifier:` (`Library/Application Support/MTSGroupFallback/`).
- **Нативные подмодули:**
  - **«МТС Деньги» (`MTSMoneyBY.framework`):** подмена всех 27 цветов `MTS*` и светлых фонов `UIViewController`.
  - **Яндекс.Карты (`YMKMapView`):** официальный ночной режим `nightModeEnabled = YES`.
  - **Веб-страницы (`WKWebView` / `flutter_inappwebview_ios`):** тёмный CSS с защитой изображений и видео (отключается в меню).

---

## Управление и пункты меню

| Действие | Результат |
|---|---|
| Тап по кнопке **`⚙`** | Открыть меню настроек |
| Удержание **`⚙`** (`~0.45 с`) | Быстрое переключение **Тёмная ↔ Светлая** |
| Перетаскивание **`⚙`** | Переместить к левому/правому краю (сохраняется) |
| **Двойной тап одним пальцем** | Открыть меню настроек (работает даже при скрытой `⚙`) |

**Настройки в меню:**
- **Режим:** `Авто (как в iOS)` / `Всегда тёмная` / `Всегда светлая`
- **Стиль:** `Graphite` (`#101010` / `#252628`) / `OLED Black` (`#000000` / `#141417`) / `Classic HSL Invert`
- **Стекло для навигации:** `Выкл` / `Вкл ✓`
- **Яркость акцентов:** `Обычная` / `Приглушённая ✓`
- **Веб-страницы (`WebView`):** `Вкл ✓` / `Выкл`
- **Иконка `⚙` на экране:** `Показана ✓` / `Скрыта`

---

## Состав репозитория

| Файл | Назначение |
|---|---|
| `MTSDarkMode.m` | Исходный код `.dylib` (ObjC + ARC + встроенный резервный MSL) |
| `MTSDarkMode.metal` | Metal-шейдер (OKLab `Graphite`/`OLED`, Classic HSL, 5×5 Gaussian Liquid Glass) |
| `gen_shader_header.py` | Генератор `MTSDarkShaderGen.h` (встраивает `.metallib` и MSL-исходник) |
| `build.sh` | Сборка `.dylib` на macOS с Xcode в одну команду |
| `patch_ipa.py` | Кроссплатформенный патчер `.ipa` (только Python 3: `LC_LOAD_DYLIB`, `--dark-splash`, `--strip-plugins`, `--team-id`) |
| `.github/workflows/build.yml` | Облачная сборка на `macos-latest` (с предкомпилированным `.metallib`) |
| `assets/logo.png` | Логотип проекта в стиле МТС Dark Mode (`512×512` RGBA PNG) |
| `CHANGELOG.md` | Полная история изменений (`v1.0.0` → `v4.2.0`) и контрольные суммы |
| `BUILD_LOG.md` | Технический лог анализа `by.mts.mymts` v3.6.0 и верификации сборки |

---

## Сборка

### Вариант 1: GitHub Actions (без Mac, ~1 мин)
1. Откройте **Actions → Build MTSDarkMode.dylib → Run workflow**.
2. Оставьте поля пустыми, чтобы собрать только `MTSDarkMode.dylib` (с предкомпилированным Apple `.metallib` внутри), и скачайте артефакт **`MTSDarkMode-dylib`**.
3. *(Опционально)* Укажите прямую ссылку в `ipa_url` (плюс флаги `dark_splash`, `strip_plugins`, `team_id`), чтобы сразу получить пропатченный `.ipa`.

### Вариант 2: macOS + Xcode
```bash
chmod +x build.sh

# Только собрать MTSDarkMode.dylib:
./build.sh

# Собрать и пропатчить расшифрованный .ipa (с тёмным статическим сплэшем):
./build.sh "MyMTS-3.6.0.ipa" --dark-splash
```

---

## Установка в `.ipa`

### Через `patch_ipa.py` *(рекомендуется — полностью убирает белый сплэш SpringBoard)*
```bash
# Для LCSign / ESign / Feather / TrollStore (с тёмной статической заставкой):
python3 patch_ipa.py "MyMTS-3.6.0.ipa" MTSDarkMode.dylib --dark-splash -o MyMTS_Dark.ipa

# Для бесплатного 7-дневного Apple ID (дополнительно удалить виджеты/уведомления):
python3 patch_ipa.py "MyMTS-3.6.0.ipa" MTSDarkMode.dylib --dark-splash --strip-plugins -o MyMTS_Dark.ipa
```

### Быстрая инъекция только `.dylib` при подписи
- **LCSign:** импортируйте `.ipa` и `MTSDarkMode.dylib` → добавьте в основной исполняемый файл `Runner` (обычный `LC_LOAD_DYLIB`) → подпишите и установите.
- **ESign / Feather / KSign:** *Подпись → Добавить библиотеку (`Add Library`)* → `MTSDarkMode.dylib` → *Подписать → Установить*.
- **Sideloadly:** *Advanced Options → Inject dylibs/frameworks* → `MTSDarkMode.dylib` → *Start*.

> **Сброс кэша заставки iOS (`SplashBoard`):** после установки версии с `--dark-splash` **удалите старую копию** приложения перед установкой. Если при первом запуске iOS всё ещё показывает старый белый кадр — один раз перезагрузите iPhone.

---

## Частые вопросы

- **Странные цвета на странице оплаты (3-D Secure / bePaid):** нажмите `⚙` (или сделайте **двойной тап одним пальцем**) и временно отключите *«Веб-страницы (WebView)»* или переключите режим на *«Всегда светлая»*.
- **Apple Pay и push-уведомления:** при обычной переподписи сторонним сертификатом недоступны из-за ограничений iOS; в **TrollStore** оригинальные права сохраняются.
- **Обновление статичного экрана после смены стиля:** твик сам инициирует перерисовку Flutter; если экран остался прежним, слегка прокрутите список.

---

## Примечание

Репозиторий содержит **только** исходный код твика и инструменты сборки/патчинга. Оригинальные `.ipa`-файлы, ресурсы сторонних приложений и сертификаты в репозитории не размещаются. Проект распространяется по лицензии [MIT](LICENSE) в образовательных и личных целях.
