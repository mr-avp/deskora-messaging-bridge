# Два дефекта анимации после WebM128: контракт и блокеры

Проверено 2026-12-05. Производственная логика в этой работе не менялась.
Исходный dirty diff сохранён без отката. Отправок, чтения истории, чтения секретов,
запуска/перезапуска или замены установленного приложения не было.

## Подтверждённая причина и границы

TG→MAX: `AccountSticker.convert` выдаёт анимированные WebP/TGS/WebM как
`kind: .file`, `image/gif`, `sticker.gif`. Relay регистрирует FILE через opcode 87,
ждёт FILE136 и отправляет FILE. Переданный родителем журнал
`818150720 … fileProcessingConfirmed → attachBuilt → sendAccepted → success`
подтверждает доставку файла, но не воспроизведение анимации. Изменение размера
WebM→GIF до 128px устраняет переполнение, а не семантику отображения.

Реальный разрешённый образец вне git:
`~/.local/share/messaging-bridge-investigations/webm-4c46c55d/tg.sample`,
SHA-256 `4c46c55d1cb2d0204f9e25734f3cd6eff9cbf2ada3af0e42e8c58305770c3401`.
Ранее полученный `final-real.gif`: 1450063 bytes, 89 кадров, 128×128.
Наличие кадров не доказывает, что клиент MAX будет их воспроизводить.

MAX→TG: `relay.js/mediaFromAttach` не разрешает STICKER; `unsupportedNativeSticker`
попадает в `AccountTwoRoutes` и даёт `.skippedMedia`. Журнал `818150766` согласуется
с этой веткой. Прочий текст сообщения может пересылаться отдельно. Снятие фильтра
не даст работоспособный маршрут: необходим выбор исходного asset и его формата.
Пока нет реального STICKER-asset выбранного сообщения, исправление не подтверждено.

## Официальный контракт MAX

[Uploads API](https://dev.max.ru/docs-api/methods/POST/uploads): GIF разрешён как
image, WebM/MP4/MOV/MKV как video. Это API ботов; его нельзя выдавать за доказательство
account wire-протокола или конкретного клиентского воспроизведения FILE.
[Требования к стикерам](https://help.max.ru/help/bots/nastroiki_chat-bota/kak_zagruzit_svoi_stikery)
предусматривают native-анимацию TGS/JSON до 64 КБ, 512×512 и 3 секунд.
Загрузка набора в бота @stickers не равна пересылке произвольного asset как STICKER.

Публичный account-бандл:
https://web.max.ru/_app/immutable/chunks/D0OzoqHp.js
SHA-256 `3d300974d8508a3674a5f56e4be618249fb4dea8661044398fbc96f91b32a181`,
1315605 bytes. Исследован обычными shell-инструментами и изолированным Node VM,
без исполнения приложения MAX. REA MCP в этой сессии не доступен; REA Evidence нет.
Имена ниже относятся только к этому хешу.

- Входящая PHOTO (`fd`) имеет `gif`, `mp4Url`, `url`, `baseUrl`, `previewUrl`.
  `PM` выбирает `RM` при наличии `mp4Url`, иначе `LM`. `RM` сохраняет `mp4Url`.
- FILE (`gd`) содержит `preview`. `UM` строит PHOTO-превью через `LM`, который
  не сохраняет `mp4Url`. FILE остаётся в `files`, а не `photosVideos`.
  Это подтверждённая модель статичного PHOTO-превью FILE в этом веб-клиенте,
  но не запрет анимации скачанного GIF во внешнем просмотрщике и не проверка iOS/Android.
- Официальный image upload выбирается по `file.type.startsWith('image/') && !asFile`;
  GIF пропускает compression. FILE uploader `nH` явно ставит `asFile: true`.
  `eN` сериализует image как `{_type: PHOTO, photoToken}`, VIDEO как
  `{_type: VIDEO, videoId, token}`, FILE как `{_type: FILE, fileId}`.
- STICKER (`Cd`): обязательные `stickerId`, `width`, `height`, `url`;
  optional `stickerToken`, `mp4Url`, `videoUrl`, `firstUrl`, `previewUrl`,
  `stickerType` (`STATIC`/`LIVE`/`LOTTIE`), `lottieUrl`, `audio`, `setId`, `setLink`,
  `authorType`, `deleted`, `tags`. Это схема, не утверждение, что все поля есть
  у выбранного сообщения. `HM` отдельно сохраняет `url`, `lottieUrl`, `mp4Url`.
  Исходящий native STICKER в `eN` ссылается на существующий `stickerId`.

## Варианты отображения и компромиссы

| Путь | Что подтверждено | Компромисс / недостающая проверка |
| --- | --- | --- |
| GIF FILE (сейчас) | Доставка FILE; обычное PHOTO-превью | Анимация файла не равна анимации в ленте |
| GIF через image/PHOTO | Официальный image uploader принимает GIF; PHOTO+mp4Url имеет отдельную модель | Нет ответа сервера для нашего GIF: нельзя обещать mp4Url/автовоспроизведение |
| Native STICKER | Существующий stickerId; анимация TGS/JSON | Нет проверенного импорта наших WebM/WebP как native sticker; загрузка набора меняет MAX |
| Animated VIDEO fallback | Поддерживаемые WebM/MP4; существующий VIDEO82→POST→136→64 | Отображение видео, возможная кнопка Play; зацикливание, autoplay и alpha не гарантированы |

Предпочтительно сначала проверить GIF image/PHOTO на разрешённом адресном образце.
Если этот путь непригоден, честный fallback — VIDEO с явным статусом «анимация как
видео», без обещаний native sticker. Для исходного WebM возможна отправка того же
контейнера после ограниченной проверки декодером. Для TGS/WebP/GIF нужен bounded
video encoder: текущий StickerFFmpeg собран только с GIF encoder/muxer. Простая
подмена MIME на video/mp4 не является конвертацией. Sandbox, CPU/FSIZE/time/input,
две conversion slots, lease/cache, VIDEO136, очередь и антипетля должны сохраняться.

## Адресное получение MAX: найденный путь и точный блокер

Opaque суффикс `AaJC7IwnP0w` не должен сравниваться с wire `message.id`.
В официальном router путь `/c/[chatId]/[messageId]` вызывает `GI`, а тот выполняет
`send(89, {link})`; ответ содержит `chat`, `message` (для комментариев также `post`).
Для данного образца точный payload:
`{link: '/c/-81679480342664/AaJC7IwnP0w'}`. Ни декодирование base64 наугад,
ни перечисление истории для этого не нужны.

Текущая изолированная `--diagnose-allowlisted-stickers` диагностика допускает
исходящие только handshake opcode 6/19/23, не делает 89 и ищет opaque суффикс
как wire-ID. Её повторный неизменённый запуск не решает блокер.
Подключённого bridge RPC-инструмента здесь нет; прямое чтение хранилища токенов
или вмешательство в работающий app не выполнялось. Реального ответа 89 и asset нет.

Следующий адресный диагностический шаг для родителя: отдельный кандидат/процесс
после разрешения его запуска, ровно один 89 по фиксированной ссылке, корреляция
seq/cmd/socket/deadline, проверка возвращённого chat и protection, без subscribe,
markRead, history, send. Сначала экспортировать только allowlisted shape:
наличие/тип перечисленных asset-полей и enum stickerType, без значений URL/token/ID,
текста и неизвестных ключей. Asset получать только из коррелированного ответа
выбранного сообщения, с host allowlist, redirect:error, ограничением размера и
времени; исходники хранить вне git с 0600. Не подключать broad passive сбор по чатам.
Этот диагностический RPC в данной работе не запускался и не добавлялся в app.

## RED/GREEN и воспроизведение

```
curl -fSs https://web.max.ru/_app/immutable/chunks/D0OzoqHp.js -o /tmp/max-official.js
MAX_EXPECT_FILE_ANIMATION=1 node scripts/test-max-animation-contract.js /tmp/max-official.js
node scripts/test-max-animation-contract.js /tmp/max-official.js
```

Первый запуск должен быть RED: ошибочное ожидание, что FILE попадёт в
`photosVideos`, не выполняется (0 вместо 1). Второй GREEN проверяет фактические
классы `PM/UM/LM/RM/HM`, сохранение animation sources у PHOTO/STICKER и точный
opcode/payload resolver. Код моделей извлекается из закреплённого официального
артефакта, а не переписывается в mock. Никакого browser/session/network в probe нет.
GREEN — подтверждение контракта, а не исправление живых дефектов.

Соседние JS-проверки: `test-sticker-diagnostic`, `test-two-routes`, `test-max-filter`,
`test-emoji-gif`. Они проверяют синтетический транспорт, включая VIDEO136 и
фильтрацию native STICKER, но не серверную конвертацию и UI MAX.

Полный новый build-unified не создавался: производственного исправления нет.
Старый WebM128 candidate из предыдущей работы нельзя объявлять решением этих
двух дефектов. Изменения этого этапа — только данный отчёт и офлайн contract probe.

Фактический результат этого прогона: намеренный contract-red exit 1 (0 вместо 1),
contract-green exit 0; все четыре соседних JS-скрипта exit 0; `git diff --check` PASS.
ImageIO повторно подтвердил 1450063 bytes, 89 кадров, complete, 2.96 секунды;
SHA исходного WebM совпадает. Первоначальная попытка проверки через Pillow была
недоступна (модуль PIL отсутствует); проверка выполнена штатным ImageIO, без установки
пакетов. Swift test не запускался: Swift/production code не менялся.
Логи и закреплённый публичный бандл находятся в
`/Users/apetrischev/.local/share/messaging-bridge-investigations/max-animation-contract/`.
Исходный tracked `git diff --binary` побайтно совпал с baseline.diff этого этапа.

Следующий адресный implementation-кандидат и его отдельные результаты: [MAX_RESOLVER_PHOTO_CANDIDATE.md](MAX_RESOLVER_PHOTO_CANDIDATE.md).
