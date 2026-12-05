# TG → MAX: обработка видео и статусы стикеров (2026-12-04)

Подтверждённый дефект протокола: обычное VIDEO отправлялось сразу после HTTP POST.
Публичный [официальный web-бандл MAX](https://web.max.ru/_app/immutable/chunks/D0OzoqHp.js)
(проверен 2026-12-04, SHA256 `3d300974d8508a3674a5f56e4be618249fb4dea8661044398fbc96f91b32a181`)
в `tH` регистрирует `{count:1}` через opcode 82, сохраняет `videoId`/token,
добавляет видео в `pendingUploads.videos`. POST завершает передачу, но не обработку.
Обработчик `CB` завершает её по opcode 136 с `videoId`; строковый `error`
означает отказ. Сериализатор `TM` передаёт `_type:VIDEO`, исходные `videoId` и token.
Новые duration/videoType/thumbhash для обычного видео не требуются.

Исправление использует существующее ожидание FILE136 с отдельным ключом типа/ID.
Ожидание ставится до POST, связано с сокетом, отменой и дедлайном. Проверяются
полнота POST и error_code; отправка opcode 64 возможна только после обоих подтверждений.
Код отправки не повторяется. Небезопасный числовой ID отклоняется, bigint сохраняется.
Добавлены фиксированные videoPostIncomplete/videoPostRejected/videoProcessingConfirmed/
videoProcessingRejected/videoProcessingTimeout; значения ответа, ID, URL и содержимое не журналируются.

Исторический журнал `sendRejectedWithError → mediaSendUnknownError` не содержит
точный код отказа: связь конкретного живого отказа с найденной гонкой остаётся
неподтверждённой до проверки пользователем/родителем. Живых отправок в ходе работы нет.

Стикеры: прежний ненулевой exit helper всегда становился invalidImage, включая
преднамеренный отказ TGS с внешними ресурсами/неподдерживаемыми слоями. Теперь этот
отказ имеет отдельный exit 2 (только для TGS) и skippedStickerUnsupported.
Прочий отказ helper — skippedStickerConversion, без заявления, что исходник повреждён.
Сохраняются лимиты, sandbox и запрет внешних ресурсов. Статические WebP проходят PNG,
анимированные WebP/TGS/WebM — GIF как FILE. Успех фиксируется только после подтверждения MAX.
Журнал живого skippedStickerInvalid не содержит формат/exit: конкретный стикер
по нему диагностировать невозможно. Для остальных ограничений конвертера поведение не расширялось.

Регрессии: test-two-routes.js до исправления падает на преждевременном VIDEO;
после ждёт точный videoId, игнорирует fileId/чужой ID, проверяет отказ обработки,
неполный POST, error_code и отсутствие повтора. Соседние JS-тесты обновлены явным
синтетическим VIDEO136. Codec smoke до исправления падает на статусе TGS с внешним
ресурсом; после должен явно пропустить его, сохранив четыре успешных конвертации.

Фактическая верификация: 245 Swift-тестов с BRIDGE_STICKER_TEST_APP нового полного
кандидата — 0 ошибок, 0 пропусков (codec smoke GREEN); TelegramAccountCore — 69/69.
Все четыре JS-скрипта test-max-filter/test-two-routes/test-emoji-gif/test-group-observation прошли.
scripts/build-unified.sh завершён успешно: arm64, TDLib 1.8.71, оба подписанных helper,
локализации, лицензии и manifest. codesign --verify --deep --strict, dlopen + 5 символов
успешны; отдельный sandbox-процесс подтвердил NETWORK_DENIED, TDLIB_1.8.71 и MEDIA_OPTIONS.
Кандидат: ~/.local/share/messaging-bridge-builds/outputs/messaging-bridge-unified-20261204T203534Z-5f43/MessagingBridge.app.
Полный ZIP рядом: MessagingBridge-full.zip, SHA256 57cc6c8ad691e29fc166bff70b7a9e944fdce90eb332e6ba4c4b15878334be8c.
Журналы проверок сохранены в validation/. Установленное приложение не заменялось и не перезапускалось.
Commit/push и живые сообщения не выполнялись; исходный dirty diff и confirmed-rejection очередь сохранены.
