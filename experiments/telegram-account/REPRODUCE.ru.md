# Воспроизведение сборки и проверок

Команды выполняются из корня репозитория `messaging-bridge`. Нужны macOS arm64, Xcode/Swift 6, CMake, Ninja, Git, Perl, Make, Python 3 и curl. Выберите новый каталог кэша для каждой сборки.

```bash
SPIKE_CACHE_DIR="$(mktemp -d "$HOME/.hermes/cache/scratch/telegram-tdlib.XXXXXXXX")"
experiments/telegram-account/scripts/fetch-tdlib.sh "$SPIKE_CACHE_DIR"
experiments/telegram-account/scripts/build.sh "$SPIKE_CACHE_DIR"
experiments/telegram-account/scripts/test.sh "$SPIKE_CACHE_DIR"
```

`fetch-tdlib.sh` проверяет полный Git SHA, версию и MTProto layer официального TDLib. OpenSSL 3.6.4 и GNU gperf 3.3 скачиваются как исходники и проверяются по закреплённым SHA-256. Сборка использует до четырёх параллельных задач, `-O1` для C++ TDLib и отключённый LTO. OpenSSL встраивается статически, gperf используется для генерации MIME-таблицы при сборке. Происхождение зависимостей и SHA-256 dylib записываются в `manifest.json`.

`build.sh` создаёт `TelegramAccountSpike.app` и `TelegramAccountSpike-arm64.zip` с целевой версией macOS 14.0. Приложение и TDLib подписываются ad hoc. SHA-256 архива и исполняемых файлов записываются в `artifacts.sha256`.

`test.sh` запускает Swift-тесты, статические проверки, пробу нативного JSON-парсера и инициализацию на синтетической БД. Пробы загружают библиотеку из пакета приложения и выполняются в `sandbox-exec` с запретом сети и доступа к обоим каталогам реальных сессий. Журналы — `tests.log`, `guards.log`, `probe.log`, `native-init.log` в кэше. Оба файла `*.stderr.log` должны быть пустыми.

Ручная проверка входа выполняется пользователем в приложении с собственными [api_id и api_hash](https://my.telegram.org/apps). После применения параметров TDLib может подключиться к Telegram.
