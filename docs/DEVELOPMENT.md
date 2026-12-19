# Разработка Sone

Версия Flutter зафиксирована в [`.fvmrc`](../.fvmrc): Flutter 3.38.5 / Dart 3.10.4.

## Запуск из исходников

```sh
flutter pub get --enforce-lockfile
flutter run -d linux
```

Сборка обычного приложения: `flutter build linux --release`. Запускай
`./build/linux/x64/release/bundle/sone`, не отделяя бинарник от `lib/` и `data/`.

### Системные зависимости Linux

Для сборки на Linux нужны [инструменты Flutter](https://docs.flutter.dev/platform-integration/linux/setup)
(Clang, CMake, Ninja, pkg-config, GTK 3). Для запуска нужны сеанс Wayland или X11,
пользовательская шина D-Bus, `libmpv.so.2` и `libsqlite3.so`. Для Telegram также
нужны `secret-tool` и разблокированная связка ключей с Secret Service. На Arch
это пакеты `mpv`, `sqlite`, `libsecret` и провайдер Secret Service, например
GNOME Keyring. В Debian/Ubuntu `libsqlite3.so` предоставляет `libsqlite3-dev`,
а `secret-tool` — `libsecret-tools`.

Для паузы при отключении активного аудиовыхода нужен `pactl` с поддержкой JSON
(Arch: `libpulse`, Debian/Ubuntu: `pulseaudio-utils`) или, для нативного
PipeWire, `pw-dump` из PipeWire 0.3.52+. Без этих инструментов плеер работает,
но автоматически не реагирует на отключение выхода.

## Деморежим и переводы

Для просмотра интерфейса с демонстрационной музыкой, без Telegram и доступа к
локальной медиатеке, есть opt-in деморежим через `--dart-define=SONE_DEMO=true`:

```sh
flutter run -d <id> --dart-define=SONE_DEMO=true
# APK для Android ARM64 (debug или release):
flutter build apk --debug --target-platform android-arm64 --dart-define=SONE_DEMO=true
```

Переводы лежат в `lib/l10n/app_{en,ru}.arb`. После правки запусти
`flutter gen-l10n`; файлы в `lib/l10n/generated/` в Git не добавляются.

## Проверки и диагностика

```sh
flutter analyze
flutter test
flutter build linux --release --target lib/linux_spike.dart
./build/linux/x64/release/bundle/sone --check-tdlib
```

Последняя команда должна вывести `TDLib 1.8.70`. При первом запуске
сборочного хука нужен доступ к npm registry: хук получает и проверяет
архив TDLib. Если HTTP-прокси перехватывает loopback при `flutter test`,
исключи `127.0.0.1` из проксирования.

Тест медиакоманд macOS запускается и в Linux CI: он явно выбирает
транспорт `MethodChannel` и ждёт публикации состояния. Доставку с
физической клавиатуры проверяй отдельно в macOS.

Без GTK терминальный сценарий запускается из собранного бинарника
`./build/linux/x64/release/bundle/sone` (после сборки с `--target lib/linux_spike.dart`).
Для проверки аудио без аккаунта выполни
`./build/linux/x64/release/bundle/sone --local FIRST SECOND`,
передав пути к двум локальным аудиофайлам. Не запускай диагностику одновременно
с плеером в одной сессии D-Bus: они используют одно имя MPRIS `sone`.

### Медиаклавиши Linux

`playerctl -p sone play-pause` отправляет команду прямо Sone. Без `-p sone`
выбор зависит от окружения и может попасть в браузер. Для приоритета Sone
укажи `-p sone` в привязке медиаклавиши (например, в Hyprland); приложение
не меняет глобальные привязки и не забирает клавиши у других плееров.

### Медиаклавиши macOS и Windows

Запусти трек в Sone и проверь play/pause, next и previous из системной
панели воспроизведения (Now Playing на macOS, SMTC на Windows), в том числе
когда окно Sone не в фокусе. Если на клавиатуре есть Stop, проверь, что после
него Play снова запускает выбранный трек. Система сама выбирает, какому
активному плееру отправить медиаклавишу.

### Отказ запуска yt-dlp на macOS

Проверяй собранный Runner напрямую, не через `flutter run`: обработка
[`SIGPIPE`](https://github.com/dart-lang/sdk/issues/62679) может отличаться.
Для проверки подставь в `PATH` файл без права исполнения:

```sh
flutter build macos --release && (
  probe=$(mktemp -d "$HOME/Downloads/sone-probe.XXXXXX") || exit 1
  touch "$probe/yt-dlp" || exit 1
  PATH="$probe:$PATH" build/macos/Build/Products/Release/sone.app/Contents/MacOS/sone
  rm "$probe/yt-dlp"
  rmdir "$probe"
)
```

На вкладке «Поиск» отправь запрос. Ожидается ошибка запуска `yt-dlp`
с кодом ОС, окно должно остаться открытым. Закрой приложение, запусти
его без подмены `PATH` и проверь поиск с установленным `yt-dlp`.

## Проверка на реальном аккаунте

1. [Подключи Telegram на Linux](../README.md#music-from-telegram). Для проверки добавь в
   «Избранное» два обычных музыкальных аудиосообщения — не голосовые и не файлы с таймером.
2. Проверь появление треков по мере индексации и повторную синхронизацию после прерывания.
3. Двойным кликом запусти трек. В том же сеансе проверь MPRIS через `playerctl`:

   ```sh
   playerctl -p sone status
   playerctl -p sone metadata
   playerctl -p sone pause
   playerctl -p sone position 5
   playerctl -p sone play
   playerctl -p sone next
   playerctl -p sone previous
   ```

4. Закрой и снова открой Sone. Чат и проиндексированные треки должны загрузиться
   без ручной синхронизации, а сохранённая сессия TDLib — не просить код заново.

Этот сценарий с реальным аккаунтом ещё не проверяли.

## Данные профиля

API-данные и случайный ключ шифрования базы TDLib хранятся в системной связке
ключей. При ошибке входа в GUI можно изменить API-данные, не меняя ключ базы.
Номер, коды и пароль 2FA не сохраняются как настройки Sone. База TDLib,
скачанные медиа и каталог Telegram лежат в `$XDG_DATA_HOME/sone-spike`
(по умолчанию `~/.local/share/sone-spike`); каталог доступен только владельцу
(`0700`). Медиа и SQLite-каталог не зашифрованы Sone. Не добавляй профиль или
связку ключей в Git, логи и релизные сборки. В MPRIS на пользовательской шине
попадают название и исполнитель, но не путь к файлу.

## CI и выпуск релизов

[CI](../.github/workflows/ci.yml) запускает `flutter analyze` и `flutter test`
на push в ветку, используя `pubspec.lock`. Тег `vMAJOR.MINOR.PATCH` запускает
[релизный workflow](../.github/workflows/release.yml): проверки и сборки Linux x64,
Android, Windows x64 и macOS Universal. GitHub Release публикуется после успеха
всех сборок; описание берётся из раздела версии в [CHANGELOG.md](../CHANGELOG.md).
Файлы релиза содержат тег: `sone-v1.2.3-linux-x64.tar.gz`,
`sone-v1.2.3-android.apk` и т. д. Дополнительно публикуются `sone-android.apk`
для сборок, которые ищут старое имя (апдейтер принимает оба варианта), и файл
`SHA256SUMS` для проверки контрольных сумм релизных артефактов.

Встроенная проверка обращается к `0x0FACED/sone` без токена. Перед публичным
выпуском проверь, что репозиторий и стабильный GitHub Release доступны без
входа в аккаунт. Приватный репозиторий не годится как канал обновлений.
Для Android нужен такой же ключ, каким подписана уже установленная сборка:
локальный APK с отладочной подписью нельзя обновить релизным APK поверх.

Перед первым тегом добавь в **Settings → Secrets and variables → Actions**
`ANDROID_KEYSTORE_BASE64` (файл keystore в Base64), `ANDROID_KEYSTORE_PASSWORD`,
`ANDROID_KEY_ALIAS` и `ANDROID_KEY_PASSWORD`. Храни резервную копию ключа вне
репозитория и используй тот же ключ для следующих выпусков APK. Без ключа релиз
не публикуется.

Релизный workflow восстанавливает ключ скриптом
`scripts/configure_android_signing.py` в `android/key.properties` и
`android/ci-release-key.jks`; Gradle подписывает APK этими данными, а шаг
`apksigner verify` проверяет результат. Оба файла в `.gitignore`, после сборки
удаляются, а без `key.properties` локальная release-сборка подписывается
отладочным ключом.

1. Перед публичным выпуском проверь запуск на чистых целевых системах и
   [условия распространения библиотек и Telegram API](ARCHITECTURE.md#risk-register).
2. Обнови `version` в `pubspec.yaml`, например `1.0.0+1`. Увеличивай номер сборки
   после `+` с каждым выпуском: он уходит в Android `versionCode`, но в интерфейсе
   показывается только `MAJOR.MINOR.PATCH`.
3. Перенеси записи из `## [Unreleased]` в `## [1.0.0] - YYYY-MM-DD` с фактической
   датой, оставив `[Unreleased]` сверху. Используй непустые группы `Added`,
   `Changed`, `Deprecated`, `Removed`, `Fixed`, `Security`; добавь ссылку на
   первый тег или сравнение с предыдущим тегом для следующих версий.
4. Отправь подготовленный коммит в GitHub, затем поставь и отправь тег:

   ```sh
   git tag -a v1.0.0 -m 'Release v1.0.0'
   git push origin v1.0.0
   ```
