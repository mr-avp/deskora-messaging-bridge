# Кандидат: адресный MAX resolver и GIF PHOTO

2026-12-05. Продолжение MAX_ANIMATION_CONTRACT.md; его результаты остаются историческим baseline.
Dirty diff сохранён, commit/push/делегации нет. /Applications не менялся, приложения не
запускались/перезапускались. MAX upload, send и диагностический live RPC не выполнялись.
Секреты и session storage не читались. Сборка и тесты работают с локальными синтетическими
транспортами и ранее разрешёнными файлами; загрузки build-зависимостей публичные.

## Готово

`--diagnose-allowlisted-stickers` по умолчанию выключен. Отдельный процесс не создаёт
Model/routes/UI/IPC. TG-диагностика отключена полностью: уже имеющийся tg.sample не
требует повторного запуска TDLib или чтения Telegram credentials/keychain.

После совпавшего seq/opcode ответа handshake 19/23 на том же WSS socket запрашивается
одноразовый host-grant. Swift выдаёт его максимум один раз за процесс, включая reload
документа. JS выполняет ровно один `89` с payload
`{link:'/c/-81679480342664/AaJC7IwnP0w'}`. Без авторизации — ноль запросов.
Повторы, reconnect и timeout не вызывают retry. Внешние исходящие WS операции
блокируются, кроме handshake 6/19/23. Нет history, subscribe, markRead, send.

Ответ принимается только на том же socket, seq, opcode 89, cmd 1, до deadline 85s.
Проверяются frame version/length, лимит frame 1 МиБ и decompression 8 МиБ.
Возвращённый chat.id обязан совпасть с allowlist; message.chatId при наличии тоже.
Opaque суффикс не сравнивается с wire message.id. Protected/isProtected/noForward/
forwardRestricted/canBeForwarded/canBeSaved и chat.options.DISABLE_FORWARD запрещают
извлечение. Неверные типы положительных protection-флагов также запрещены.
Forward/comment/post не раскрываются; переход к другому сообщению не выполняется.
Официальный DISABLE_FORWARD проверяется независимо от server feature flag.

Shape содержит только наличие/тип разрешённых полей: url, mp4Url, videoUrl, firstUrl,
previewUrl, lottieUrl, stickerToken, stickerId, width, height, stickerType.
Значение разрешено только для stickerType STATIC/LIVE/LOTTIE. Swift повторно валидирует
ключи/типы/enum перед записью. URL/token/text/ID и неизвестные ключи не экспортируются.

Один asset выбирается из этого STICKER: lottieUrl → mp4Url → videoUrl → url.
Нет fallback к preview или другому сообщению. Только HTTPS hosts max.ru/oneme.ru и
их поддомены, без credentials/port в URL, fetch credentials:omit, redirect:error,
максимум 8 МиБ, timeout до 15s и общего deadline. Артефакты только в свежем временном
каталоге 0700, файлы 0600, O_EXCL|O_NOFOLLOW. Эти исходники не попадают в git.

Анимированные WebP/TGS/WebM теперь возвращают `.photo`, `image/gif`, `sticker.gif`.
Декодер, sandbox, лимиты, slots/lease/cache, очередь, protection и антипетля сохранены.
Image uploader relay уже отправлял bytes напрямую: Blob исходного GIF → opcode 80 →
POST multipart → photos token → opcode 64 PHOTO. Canvas/first-frame compression нет.
FILE/VIDEO ветки и ожидание 136 для них сохранены.

Контракт подтверждён локальным pinned официальным bundle из предыдущего этапа
SHA-256 3d300974d8508a3674a5f56e4be618249fb4dea8661044398fbc96f91b32a181.
Probe исполняет официальные sk/Pce: image/gif распознаётся как image, asFile переключает
классификацию, compression возвращает ТОТ ЖЕ File со skipped. Проверяется официальный
PHOTO/photoToken serializer, а также PHOTO+mp4Url и FILE preview модели.

## Требует live

Не получены реальный ответ 89 и native STICKER asset. MAX→TG native STICKER по-прежнему
не включён в рабочий маршрут. Следующий шаг — запуск кандидата родителем для этого
единственного resolver, анализ max-shape.json/max.sample вне git.

GIF PHOTO — доказанный upload/send кандидат, не доказанное воспроизведение. Серверный
mp4Url/transcoding/autoplay/loop/alpha и UI MAX ещё не проверены. Для этого нужны
отдельно разрешённые upload/send и UI-подтверждение; в данном этапе их нет.
MIME подмена под video не используется.

## Активация родителем

Установку/остановку текущего процесса выполняет только родитель. Не запускать одновременно
с рабочим bridge. Прямой запуск исполняемого файла (без дополнительных аргументов):

```sh
"/Users/apetrischev/.local/share/messaging-bridge-builds/outputs/messaging-bridge-unified-20261205T081539Z-6ca1/MessagingBridge.app/Contents/MacOS/MessagingBridge" --diagnose-allowlisted-stickers
```

stdout: `STICKER_DIAGNOSTIC_OUTPUT=<свежий каталог>`; выход через 90s.
При запрете параллельного запуска: `STICKER_DIAGNOSTIC_REFUSED`.
При недоступной существующей MAX WebKit-сессии не логиниться в рамках этого read-only
прогона: ноль 89, EXPIRED/NO_ASSET — конкретный live-блокер.

В каталоге: scope.txt, max-resolver_sent.txt (если 89 отправлен), max-shape.json (если
получен допустимый STICKER), max.sample/max.txt (bytes/hash/container hint, если скачан),
max-status.txt, finished.txt. Исходная ссылка и credentials там не сохраняются.
Без asset смотреть фиксированные max-protected/target_rejected/resolver_rejected/
no_sticker/no_allowed_asset/download_failed/size_limit/disconnected/expired.txt.
`CAPTURED` означает скачанный asset, а не работающую пересылку/анимацию.

## Проверки и артефакты

Все журналы этого этапа, baseline.diff и итоговый snapshot:
`/Users/apetrischev/.local/share/messaging-bridge-investigations/resolver-photo-candidate/`.
RED: выключенная chat-allowlist в mutant даёт exit 1; ожидание FILE animation даёт exit 1.
GREEN: resolver 20 сценариев (seq/cmd/socket/deadline/protection/host/redirect/size/privacy,
повтор, неизвестный enum), pinned official contract, все scripts/test-*.js.
PHOTO transport проверяет MIME и полное побайтовое равенство final-real.gif (1450063 bytes),
а не только первый кадр. Codec smoke дополнительно выгружает три синтетических GIF в
локальную папку и передаёт их через синтетический PHOTO uploader.

Фактические итоги:
- build-unified exit 0; arm64, codesign --verify --deep --strict, dlopen + 5 TDLib symbols OK.
- Swift app: 250 tests, 0 failures, 0 skipped с BRIDGE_STICKER_TEST_APP и
  BRIDGE_WEBM_PRIVATE_SAMPLE; TelegramAccountCore: 72 tests, 0 failures.
- Шесть scripts/test-*.js exit 0, плюс PHOTO codec-smoke exit 0.
- Настоящий conversion RED: временно восстановленная старая `.file` ветка дала ровно
  два `.file != .photo` assertion на synthetic/private WebM, exit 1. После восстановления
  `.photo` полный GREEN выше; final source и release candidate содержат `.photo`.
- git diff --check PASS; dirty-preservation.txt подтверждает побайтную сохранность 15
  исходных tracked dirty hunks вне адресно изменённых файлов. baseline.diff сохранён.

Полный bundle:
`/Users/apetrischev/.local/share/messaging-bridge-builds/outputs/messaging-bridge-unified-20261205T081539Z-6ca1/MessagingBridge.app`

Контрольные суммы:
`/Users/apetrischev/.local/share/messaging-bridge-builds/outputs/messaging-bridge-unified-20261205T081539Z-6ca1/artifacts.sha256`

Полный архив для родителя:
`/Users/apetrischev/.local/share/messaging-bridge-investigations/resolver-photo-candidate/MessagingBridge-resolver-photo.zip`

SHA-256 executable: 09607b266816418467f4decbf747851e25fd925fe89818681165d60fb2490ed5.
Snapshot исходного dirty дерева: candidate-sources.tar.gz; tracked diff: candidate.diff.
Эти артефакты включают предшествующий dirty diff, не только текущий этап.
