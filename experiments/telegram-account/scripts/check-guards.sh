#!/usr/bin/env bash
# Статические ограничения спайка: никаких вызовов чтения истории/просмотра/пересылки
# и никаких путей записи секретов на диск. Проверяем отсутствие форм TDLib 1.8.0.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Sources"

fail=0
if grep -RInE 'viewMessages|getChatHistory|forwardMessages|deleteMessages|api\.telegram\.org|Bot API|WebKit|MAX' "$SRC"; then
  echo "GUARD_FAIL: найдены запрещённые вызовы/интеграции" >&2
  fail=1
fi
if grep -RInE 'UserDefaults|write\(to:|writeToFile|SecItemAdd|kSecValueData' "$SRC/TelegramAccountCore"; then
  echo "GUARD_FAIL: ядро не должно писать секреты на диск" >&2
  fail=1
fi
# Единственный запрос отправки — конструктор в TDLibRequests, используется только через SendGate.
send_count="$(grep -RIl '@type.*sendMessage' "$SRC/TelegramAccountCore" | wc -l | tr -d ' ')"
if [[ "$send_count" != "1" ]]; then
  echo "GUARD_FAIL:.sendMessage определён более чем в одном файле ($send_count)" >&2
  fail=1
fi
# Отдельного шага шифрования и прежних полей в рабочих запросах больше нет.
REQUESTS="$SRC/TelegramAccountCore/TDLibRequests.swift"
if grep -nE 'checkAuthenticationPhoneNumber|checkDatabaseEncryptionKey|"parameters"|offset_order|offset_chat_id|disable_web_page_preview' "$REQUESTS" \
   || ! grep -q '"database_encryption_key".*\.bytes' "$REQUESTS"; then
  echo "GUARD_FAIL: форма запросов расходится с закреплённым td_api.tl" >&2
  fail=1
fi
# Нативный лог должен глушиться до создания клиента и до любых секретов.
if ! grep -q 'logStreamEmpty' "$SRC/TelegramAccountCore/TDLibTransport.swift" \
   || ! grep -q 'td_set_log_verbosity_level' "$SRC/TelegramAccountCore/TDLibTransport.swift"; then
  echo "GUARD_FAIL: подавление нативного лога TDLib отсутствует" >&2
  fail=1
fi
# Проба не должна отправлять setTdlibParameters (это инициировало бы сетевой обмен).
if grep -qE 'transport\.send\(.*setTdlibParameters' "$SRC/tdlib-probe/main.swift"; then
  echo "GUARD_FAIL: проба отправляет setTdlibParameters" >&2
  fail=1
fi
if [[ "$fail" != "0" ]]; then exit 1; fi
echo "GUARD_OK: история/просмотр/пересылка/MAX, запись секретов и старые формы запросов отсутствуют"
