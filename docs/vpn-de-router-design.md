# VPN De-Router — Спецификация

**Дата:** 2026-05-20  
**Статус:** Утверждена  

---

## Цель

При подключении рабочего VPN (OpenVPN через NetworkManager) трафик к указанным российским AS
(Yandex, VK, Ozon, Avito и др.) должен идти напрямую через локальный шлюз, минуя туннель.
Список AS хранится в конфигурационном файле и легко пополняется.

---

## Окружение

- **ОС:** Arch Linux (ядро 6.18.31-1-lts)
- **VPN-клиент:** OpenVPN, управляется NetworkManager
- **Активное подключение:** `boriswork` (TLS, AES-128-GCM, сервер `178.208.90.218:1194`)
- **Интерфейсы:** `tun0` (VPN), `enp2s0` (физика), локальный шлюз `192.168.110.2`
- **Доступно:** `ip`, `jq`, `python3` — уже установлены

---

## Зависимости

| Пакет  | Источник           | Назначение                        |
|--------|--------------------|-----------------------------------|
| `yq`   | `pacman -S yq`     | Чтение YAML-конфига в shell       |
| `bgpq4`| AUR (`yay -S bgpq4`) | Получение IP-префиксов по ASN   |
| `jq`   | уже установлен     | Парсинг JSON-вывода bgpq4         |

---

## Структура проекта

```
~/Projects/vpn_de_router/
├── install.sh
├── uninstall.sh
├── config/
│   └── config.yaml.example
├── src/
│   ├── vpn-bypass
│   └── 50-vpn-bypass
└── systemd/
    ├── vpn-bypass-update.service
    └── vpn-bypass-update.timer
```

### Системные пути после установки

```
/etc/vpn-bypass/config.yaml                     ← конфиг пользователя
/var/cache/vpn-bypass/prefixes.txt              ← кеш префиксов (один CIDR/строка)
/var/cache/vpn-bypass/last-update               ← ISO-timestamp последнего обновления
/usr/local/bin/vpn-bypass                       ← главный скрипт
/etc/NetworkManager/dispatcher.d/50-vpn-bypass  ← NM dispatcher hook
/etc/systemd/system/vpn-bypass-update.service
/etc/systemd/system/vpn-bypass-update.timer
```

---

## Конфигурационный файл

Путь: `/etc/vpn-bypass/config.yaml`

```yaml
# Интервал обновления кеша префиксов (в часах)
update_interval_hours: 24

# Не добавлять маршруты длиннее этого значения (напр. /25 и выше отсеиваются)
max_prefix_length: 24

# Список автономных систем для обхода VPN
as_list:
  - AS13238   # Yandex
  - AS47541   # VK
  - AS44568   # Ozon
  - AS210524  # Avito

# Дополнительные CIDR вручную (опционально)
extra_cidrs: []
```

---

## Главный скрипт `vpn-bypass`

Bash-скрипт с подкомандами. Запускается от root.

### Команды

| Команда            | Описание                                                  |
|--------------------|-----------------------------------------------------------|
| `vpn-bypass update` | Обновить кеш префиксов через bgpq4                       |
| `vpn-bypass apply`  | Добавить bypass-маршруты (вызывается на vpn-up)          |
| `vpn-bypass remove` | Удалить bypass-маршруты (вызывается на vpn-down)         |
| `vpn-bypass status` | Показать состояние: кеш, маршруты, шлюз                  |

### Команда `update`

1. Читает `as_list` из конфига через `yq -r '.as_list[]' "$CONFIG"`
2. Читает `max_prefix_length` (дефолт 24)
3. Создаёт временный файл
4. Для каждого AS: `bgpq4 -4 -j <AS> | jq -r '.nn[] | "\(.prefix)/\(.length)"' >> $tmp`
5. Добавляет `extra_cidrs` через `yq -r '.extra_cidrs // [] | .[]' "$CONFIG"`
6. Фильтрует: `awk -F'/' -v max="$max_len" '$2+0 <= max+0'`
7. Дедупликация + сортировка: `sort -u`
8. **Атомарная запись**: `mv "$tmp" "$CACHE"` (чтобы `apply` никогда не читал частичный файл)
9. Записывает timestamp в `last-update`
10. При ошибке bgpq4 — временный файл удаляется, кеш не меняется, `logger -t vpn-bypass "update failed: bgpq4 error for $as"`

### Команда `apply`

1. Проверяет наличие кеша; если нет — `logger` + exit 1
2. Определяет физический шлюз динамически:
   ```bash
   gw=$(ip route show default | grep -v 'dev tun' | awk '{for(i=1;i<=NF;i++) if($i=="via") print $(i+1)}' | head -1)
   dev=$(ip route show default | grep -v 'dev tun' | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -1)
   ```
3. Если шлюз не найден — `logger` + exit 1
4. Для каждого CIDR в кеше: `ip route add "$cidr" via "$gw" dev "$dev" 2>/dev/null || true`
5. `logger -t vpn-bypass "applied N bypass routes via $gw ($dev)"`

### Команда `remove`

1. Если кеш отсутствует — тихий выход
2. Для каждого CIDR в кеше: `ip route del "$cidr" 2>/dev/null || true`
3. `logger -t vpn-bypass "removed bypass routes"`

### Команда `status`

Выводит в stdout:
- путь к конфигу
- количество префиксов в кеше
- время последнего обновления
- текущий физический шлюз
- первые 10 активных bypass-маршрутов из `ip route show`

---

## NM Dispatcher Hook `50-vpn-bypass`

Путь: `/etc/NetworkManager/dispatcher.d/50-vpn-bypass`  
Права: `755`, владелец `root:root`

```bash
#!/bin/bash
case "$2" in
  vpn-up)   exec /usr/local/bin/vpn-bypass apply  ;;
  vpn-down) exec /usr/local/bin/vpn-bypass remove ;;
esac
```

NetworkManager передаёт:
- `$1` — имя интерфейса (напр. `tun0`)
- `$2` — событие (`vpn-up`, `vpn-down`, `up`, `down`, ...)

---

## Systemd Timer

### `vpn-bypass-update.service`

```ini
[Unit]
Description=Update vpn-bypass prefix cache

[Service]
Type=oneshot
ExecStart=/usr/local/bin/vpn-bypass update
```

### `vpn-bypass-update.timer`

```ini
[Unit]
Description=Periodic update of vpn-bypass prefix cache

[Timer]
OnBootSec=5min
OnUnitActiveSec=24h

[Install]
WantedBy=timers.target
```

Интервал `OnUnitActiveSec` берётся из конфига при установке и подставляется в `.timer`.

---

## Скрипт установки `install.sh`

Шаги (требует root / sudo):

1. **Проверка зависимостей**: `command -v yq bgpq4 jq` — при отсутствии выводит инструкцию и выходит с кодом 1
2. **Создание директорий**: `/etc/vpn-bypass`, `/var/cache/vpn-bypass`
3. **Копирование `vpn-bypass`**: в `/usr/local/bin/`, права `755`
4. **Копирование `50-vpn-bypass`**: в `/etc/NetworkManager/dispatcher.d/`, права `755`
5. **Конфиг**: если `/etc/vpn-bypass/config.yaml` не существует — копирует `config/config.yaml.example`; если существует — пропускает (не перезаписывает)
6. **Подстановка интервала**: читает `update_interval_hours` из конфига, подставляет в `vpn-bypass-update.timer` перед копированием
7. **Копирование systemd-юнитов**: в `/etc/systemd/system/`
8. **`systemctl daemon-reload`**
9. **`systemctl enable --now vpn-bypass-update.timer`**
10. **Первоначальное обновление**: `vpn-bypass update`
11. **Итог**: статус через `vpn-bypass status`

---

## Скрипт удаления `uninstall.sh`

1. `systemctl disable --now vpn-bypass-update.timer vpn-bypass-update.service`
2. Удаление юнитов из `/etc/systemd/system/`
3. `systemctl daemon-reload`
4. Удаление `/etc/NetworkManager/dispatcher.d/50-vpn-bypass`
5. Удаление `/usr/local/bin/vpn-bypass`
6. Удаление активных маршрутов: `vpn-bypass remove` (если кеш ещё есть)
7. Удаление `/var/cache/vpn-bypass/`
8. Опционально (спрашивает): удаление `/etc/vpn-bypass/` (конфиг пользователя)

---

## Обработка ошибок

| Ситуация                          | Поведение                                                  |
|-----------------------------------|------------------------------------------------------------|
| bgpq4 недоступен при update       | Старый кеш сохраняется, warning в journald                 |
| Кеш отсутствует на vpn-up         | Ошибка в journald, маршруты не добавляются, exit 1         |
| CIDR уже есть в таблице маршрутов | `ip route add` игнорирует ошибку (`2>/dev/null || true`)   |
| Физический шлюз не определён      | Ошибка в journald, apply прерывается, exit 1               |
| Маршрут не найден при remove      | `ip route del` игнорирует ошибку (`2>/dev/null || true`)   |

---

## Сценарий работы (happy path)

```
systemd timer (каждые 24ч)
  └→ vpn-bypass update
       ├→ bgpq4 AS13238 → 847 префиксов
       ├→ bgpq4 AS47541 → 312 префиксов
       ├→ bgpq4 AS44568 → 78 префиксов
       ├→ bgpq4 AS210524 → 45 префиксов
       └→ /var/cache/vpn-bypass/prefixes.txt (после фильтрации и дедупликации)

пользователь подключает VPN "boriswork"
  └→ NM dispatcher: vpn-up → vpn-bypass apply
       ├→ шлюз: 192.168.110.2 dev enp2s0
       ├→ ip route add 5.45.192.0/18 via 192.168.110.2 dev enp2s0
       ├→ ip route add 77.88.0.0/18 via 192.168.110.2 dev enp2s0
       ├→ ... (все префиксы из кеша)
       └→ journald: "applied 1200 bypass routes via 192.168.110.2 (enp2s0)"

пользователь отключает VPN
  └→ NM dispatcher: vpn-down → vpn-bypass remove
       └→ journald: "removed bypass routes"
```
