# 3x-ui для Keenetic ARM64 / Entware

Адаптированная версия **3x-ui v3.12.0** для роутеров Keenetic с архитектурой **ARM64 (aarch64)** и установленным **Entware**.

Версия **3x-ui v3.12.0** с **Xray v26.11.9** успешно протестирована на **Keenetic Ultra (KN-1811) EAEU**.

Проверены:

- Обновление с версии 3.11.0 с сохранением настроек.
- Работа VLESS и AmneziaWG.
- Работа подписок.
- Перезапуск Xray.
- Корректное отображение дискового пространства Entware.
- Доступ к YouTube и WhatsApp через VPN.

Дополнительно выполнено тестирование в ARM64-эмуляции:

- Запуск панели и Xray.
- Загрузка базы данных предыдущей версии.
- Автоматическое восстановление Xray после остановки процесса.

Чистая установка v3.12.0 непосредственно на Keenetic и автозапуск после перезагрузки роутера пока отдельно не проверены.

## 📦 Чистая установка

Если 3x-ui уже установлен, ознакомьтесь с соответствующим разделом ниже.

Подключитесь к Keenetic по SSH и выполните:

```sh
opkg update
opkg install bash curl libcurl unzip coreutils
mkdir -p /opt/tmp
curl -fsSL https://raw.githubusercontent.com/larmaxval-cpu/3x-ui-keenetic-arm64/main/install.sh -o /opt/tmp/install-3x-ui.sh
sh /opt/tmp/install-3x-ui.sh
```

Установщик автоматически:

- Загружает исправленный бинарник из [релиза проекта](https://github.com/larmaxval-cpu/3x-ui-keenetic-arm64/releases/tag/v3.12.0-keenetic.1).
- Проверяет контрольную сумму SHA256.
- Устанавливает необходимые компоненты 3x-ui и Xray v26.11.9.

Перед использованием ознакомьтесь с [`install.sh`](install.sh).

После завершения установки запустите панель:

```sh
/opt/etc/init.d/S99x-ui start
```

## 🔄 Обновление адаптированной сборки с v3.11.0 до v3.12.0

Если у вас уже установлена предыдущая версия данного проекта, удалять существующую установку не требуется.

Обновление выполняется заменой двух исполняемых файлов:

- `xui`
- `bin/xray-linux-arm64`

База данных, клиенты, маршрутизация, сертификаты, пользовательские файлы GeoIP и GeoSite сохраняются.

> [!IMPORTANT]
> Выполняйте обновление через SSH из локальной сети.
>
> На время обновления панель и VPN будут недоступны.
>
> Инструкция предназначена для адаптированной сборки данного проекта v3.11.0 с каталогом установки `/opt/etc/x-ui`.

### 1. Подготовка файлов обновления

```sh
(
set -eu

DIR=/opt/tmp/xui-update-v312
mkdir -p "$DIR"

curl -fL --retry 2 \
  -o "$DIR/xui" \
  https://github.com/larmaxval-cpu/3x-ui-keenetic-arm64/releases/download/v3.12.0-keenetic.1/xui-linux-arm64

echo "98ec1a03b43d0642a59cf3aadbd75480d2c9868fb7f5fe907b28d630d280b0fc  $DIR/xui" | sha256sum -c -

curl -fL --retry 2 \
  -o "$DIR/xray.zip" \
  https://github.com/XTLS/Xray-core/releases/download/v26.11.9/Xray-linux-arm64-v8a.zip

unzip -o "$DIR/xray.zip" xray -d "$DIR"
chmod 755 "$DIR/xui" "$DIR/xray"

"$DIR/xui" -v
"$DIR/xray" version
)
```

Ожидаемые версии:

- 3x-ui: `3.12.0`
- Xray: `26.11.9`

Если загрузка файлов с GitHub недоступна, используйте действующее VPN-подключение или скачайте файлы на другом устройстве и перенесите их на роутер.

### 2. Резервное копирование и обновление

```sh
(
set -eu
umask 077

DIR=/opt/etc/x-ui
NEW=/opt/tmp/xui-update-v312
BACKUP=/opt/backup/xui-before-v312-$(date +%Y%m%d-%H%M%S)
SERVICE=/opt/etc/init.d/S99x-ui

[ "$("$DIR/xui" -v)" = "3.11.0" ]
[ -s "$DIR/db/x-ui.db" ]
[ -x "$NEW/xui" ]
[ -x "$NEW/xray" ]

echo "98ec1a03b43d0642a59cf3aadbd75480d2c9868fb7f5fe907b28d630d280b0fc  $NEW/xui" | sha256sum -c -

command -v sqlite3 >/dev/null
command -v pidof >/dev/null

mkdir -p "$BACKUP"

echo "=== BACKUP DATABASE ==="
sqlite3 "$DIR/db/x-ui.db" ".backup '$BACKUP/x-ui.db'"
[ "$(sqlite3 "$BACKUP/x-ui.db" 'PRAGMA integrity_check;')" = "ok" ]

echo "=== BACKUP INSTALLATION ==="
tar -czf "$BACKUP/x-ui.tar.gz" \
  -C /opt/etc \
  --exclude='x-ui/db/x-ui.db' \
  --exclude='x-ui/db/x-ui.db-wal' \
  --exclude='x-ui/db/x-ui.db-shm' \
  --exclude='x-ui/db/system_metrics.gob' \
  x-ui

gzip -t "$BACKUP/x-ui.tar.gz"

echo "=== BACKUP LOCATION ==="
echo "$BACKUP"

echo "=== STOP SERVICE ==="
"$SERVICE" stop || true
sleep 5

if pidof xui >/dev/null || pidof xray-linux-arm64 >/dev/null; then
    echo "ERROR: Processes still running"
    exit 1
fi

echo "=== FINAL DATABASE BACKUP ==="
sqlite3 "$DIR/db/x-ui.db" ".backup '$BACKUP/x-ui-final.db'"
[ "$(sqlite3 "$BACKUP/x-ui-final.db" 'PRAGMA integrity_check;')" = "ok" ]

echo "=== VERIFY BACKUP ==="
cd "$BACKUP"
sha256sum x-ui.db x-ui-final.db x-ui.tar.gz > SHA256SUMS
sha256sum -c SHA256SUMS

echo "=== INSTALL NEW BINARIES ==="
cp "$NEW/xui" "$DIR/xui.new"
cp "$NEW/xray" "$DIR/bin/xray-linux-arm64.new"

chmod 755 "$DIR/xui.new" "$DIR/bin/xray-linux-arm64.new"

mv -f "$DIR/xui.new" "$DIR/xui"
mv -f "$DIR/bin/xray-linux-arm64.new" "$DIR/bin/xray-linux-arm64"

echo "=== CHECK VERSIONS ==="
"$DIR/xui" -v
"$DIR/bin/xray-linux-arm64" version

echo "=== START SERVICE ==="
"$SERVICE" start || true
sleep 15

echo "=== PROCESSES ==="
ps w | grep -E '[x]ui|[x]ray' || true

echo "=== DATABASE ==="
[ "$(sqlite3 "$DIR/db/x-ui.db" 'PRAGMA integrity_check;')" = "ok" ]

if pidof xui >/dev/null && pidof xray-linux-arm64 >/dev/null; then
    echo "UPDATE SUCCESS"
else
    echo "ERROR: Service startup failed"
    echo "Backup: $BACKUP"
    exit 1
fi

echo "=== BACKUP LOCATION ==="
echo "$BACKUP"
)
```

Для создания согласованной резервной копии базы данных необходим `sqlite3`. При его отсутствии установите пакет `sqlite3-cli` через Entware.

После обновления проверьте:

- Доступность панели.
- Наличие клиентов и настроек.
- Работу входящих и исходящих подключений.
- Работу подписок.
- Перезапуск Xray.
- Отображение дискового пространства.

Резервная копия сохраняется в каталоге `/opt/backup`.

> [!NOTE]
> Служебный скрипт может возвращать ненулевой код завершения даже при успешном запуске или остановке панели. Поэтому инструкция дополнительно проверяет состояние процессов.

### 3. Откат на предыдущую версию

Если после обновления возникли проблемы, можно восстановить предыдущие бинарники и базу данных.

Укажите фактический путь к резервной копии, созданной при обновлении.

```sh
(
set -eu
umask 077

DIR=/opt/etc/x-ui
SERVICE=/opt/etc/init.d/S99x-ui

# Укажите свой каталог резервной копии
BACKUP=/opt/backup/xui-before-v312-YYYYMMDD-HHMMSS

echo "=== VERIFY BACKUP ==="
cd "$BACKUP"
sha256sum -c SHA256SUMS

echo "=== PREPARE RESTORE ==="
RESTORE=$(mktemp -d /opt/tmp/xui-restore.XXXXXX)

tar -xzf "$BACKUP/x-ui.tar.gz" \
  -C "$RESTORE" \
  x-ui/xui \
  x-ui/bin/xray-linux-arm64

[ -s "$RESTORE/x-ui/xui" ]
[ -s "$RESTORE/x-ui/bin/xray-linux-arm64" ]
[ "$(sqlite3 "$BACKUP/x-ui-final.db" 'PRAGMA integrity_check;')" = "ok" ]

echo "=== STOP SERVICE ==="
"$SERVICE" stop || true
sleep 5

if pidof xui >/dev/null || pidof xray-linux-arm64 >/dev/null; then
    echo "ERROR: Processes still running"
    exit 1
fi

echo "=== SAVE CURRENT DATABASE ==="
sqlite3 "$DIR/db/x-ui.db" ".backup '$RESTORE/x-ui-v312.db'"

echo "=== RESTORE BINARIES ==="
cp "$RESTORE/x-ui/xui" "$DIR/xui.new"
cp "$RESTORE/x-ui/bin/xray-linux-arm64" "$DIR/bin/xray-linux-arm64.new"

chmod 755 "$DIR/xui.new" "$DIR/bin/xray-linux-arm64.new"

mv -f "$DIR/xui.new" "$DIR/xui"
mv -f "$DIR/bin/xray-linux-arm64.new" "$DIR/bin/xray-linux-arm64"

echo "=== RESTORE DATABASE ==="
cp "$BACKUP/x-ui-final.db" "$DIR/db/x-ui.db.new"
chmod 600 "$DIR/db/x-ui.db.new"

rm -f "$DIR/db/x-ui.db-wal" "$DIR/db/x-ui.db-shm"
mv -f "$DIR/db/x-ui.db.new" "$DIR/db/x-ui.db"

echo "=== CHECK VERSIONS ==="
"$DIR/xui" -v
"$DIR/bin/xray-linux-arm64" version

echo "=== START SERVICE ==="
"$SERVICE" start || true
sleep 15

if pidof xui >/dev/null && pidof xray-linux-arm64 >/dev/null; then
    echo "ROLLBACK SUCCESS"
else
    echo "ERROR: Service startup failed"
    exit 1
fi

echo "=== PROCESSES ==="
ps w | grep -E '[x]ui|[x]ray'

echo "Database before rollback: $RESTORE/x-ui-v312.db"
)
```

> [!WARNING]
> При откате восстанавливается база данных на момент обновления. Изменения настроек, внесённые после обновления, не будут перенесены в восстановленную базу.
>
> Процедура отката подготовлена, но отдельно на реальном Keenetic пока не проверена.

## 🔁 Переход с другой сборки 3x-ui

Установщик предназначен только для чистой установки и не изменяет существующую установку 3x-ui.

Если установлена сторонняя сборка, для перехода на адаптированную версию с использованием данного установщика необходимо предварительно удалить старую установку.

**1. Сохраните резервную копию.**

Создайте резервную копию настроек через интерфейс действующей панели и скачайте её на компьютер.

Дополнительно сохраните каталог `/opt/etc/x-ui`, пользовательские файлы GeoIP и GeoSite, сертификаты и другие файлы конфигурации.

**2. Остановите старую панель.**

```sh
/opt/etc/init.d/S99x-ui stop
```

Убедитесь, что процессы панели и Xray остановлены:

```sh
ps w | grep -E '[x]ui|[x]ray'
```

**3. Удалите старую установку.**

Перед удалением убедитесь, что резервные копии сохранены и доступны.

```sh
rm -rf /opt/etc/x-ui
rm -f /opt/etc/init.d/S99x-ui
rm -f /opt/bin/x-ui
```

**4. Установите адаптированную сборку.**

Выполните команды из раздела [«Чистая установка»](#-чистая-установка).

**5. Восстановите настройки.**

Импортируйте сохранённую резервную копию через интерфейс новой панели, если формат базы данных совместим.

При необходимости восстановите пользовательские файлы GeoIP, GeoSite и сертификаты.

> [!WARNING]
> Удаление каталога `/opt/etc/x-ui` уничтожает базу данных, настройки и файлы старой панели.
>
> Обязательно сохраните резервную копию до удаления.
>
> Совместимость баз данных сторонних сборок не гарантируется.
>
> Переустанавливать Entware не требуется.

## 🖼️ Скриншот

![3x-ui v3.12.0 на Keenetic ARM64](images/dashboard.png?v=3.12.0)

## 🛠️ Что исправлено

- Корректное отображение свободного места на накопителе Keenetic.
- Защита от запуска нового процесса Xray при ошибке остановки предыдущего.
- Совместимость служебного скрипта с различными расположениями `pidof`.
- Запуск панели без обязательного повышения приоритета процесса через `nice -n -19`.
- Статическая компиляция ARM64 с использованием musl.

## ⚙️ Управление

После установки команда управления панелью:

```sh
x-ui
```

Управление службой:

```sh
/opt/etc/init.d/S99x-ui start
/opt/etc/init.d/S99x-ui stop
/opt/etc/init.d/S99x-ui restart
```

Автозапуск предусмотрен через `/opt/etc/init.d/S99x-ui`.

## 📥 Скачать релиз

**[3x-ui v3.12.0-keenetic.1](https://github.com/larmaxval-cpu/3x-ui-keenetic-arm64/releases/tag/v3.12.0-keenetic.1)**

В релизе опубликованы:

- `xui-linux-arm64` — готовый бинарник для ARM64.
- `3x-ui-v3.12.0-keenetic-source.tar.gz` — исходный код с применёнными исправлениями.
- `SHA256SUMS` — контрольные суммы файлов.

Для проверки контрольных сумм скачайте все три файла в один каталог и выполните:

```sh
sha256sum -c SHA256SUMS
```

## 📜 Исходный код и лицензия

Сборка основана на оригинальном проекте [3x-ui](https://github.com/MHSanaei/3x-ui).

Исходный код с применёнными исправлениями доступен в архиве релиза.

Патчи находятся в каталоге [`patches`](patches), скрипт самостоятельной сборки — [`build.sh`](build.sh).

Для сборки версии v3.12.0 используются:

- Go 1.27.4.
- Node.js 26.
- Кросс-компилятор ARM64 с musl.

Лицензия: **GNU General Public License v3.0 (GPL-3.0)**.

Проект является неофициальной адаптацией 3x-ui для Keenetic ARM64 / Entware.

## ❤️ Поддержать проект

Если проект оказался полезен, можно поддержать его развитие.

**Альфа-Банк:** `2200 1535 1418 2378`

Спасибо за поддержку!
