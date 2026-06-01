# vpn-bypass

Split-routing для Arch Linux: при подключении рабочего VPN трафик к указанным российским AS (Яндекс, VK, Ozon, Avito и др.) идёт напрямую через локальный шлюз, минуя туннель. При отключении VPN bypass-маршруты автоматически удаляются.

## Как это работает

```text
systemd timer (каждые 24ч)
  └→ vpn-bypass update
       ├→ bgpq4 AS13238 → 847 префиксов  (Yandex)
       ├→ bgpq4 AS47541 → 312 префиксов  (VK)
       ├→ bgpq4 AS44568 → 78 префиксов   (Ozon)
       ├→ bgpq4 AS210524 → 45 префиксов  (Avito)
       └→ фильтр /24+, дедупликация → /var/cache/vpn-bypass/prefixes.txt

пользователь подключает VPN
  └→ NetworkManager dispatcher: vpn-up
       └→ vpn-bypass apply
            ├→ шлюз: первый default-маршрут не через tun* → 192.168.110.2 dev enp2s0
            ├→ ip route add 5.45.192.0/18 via 192.168.110.2 dev enp2s0
            ├→ ip route add 77.88.0.0/18 via 192.168.110.2 dev enp2s0
            ├→ ... (все префиксы из кеша)
            └→ journald: "applied 1200 bypass routes via 192.168.110.2 (enp2s0)"

пользователь отключает VPN
  └→ NetworkManager dispatcher: vpn-down
       └→ vpn-bypass remove
            └→ journald: "removed bypass routes"
```

Список AS хранится в `/etc/vpn-bypass/config.yaml` и легко пополняется.

## Зависимости

| Пакет | Установка | Назначение |
| --- | --- | --- |
| `yq` | `sudo pacman -S yq` | Чтение YAML-конфига в shell |
| `bgpq4` | `yay -S bgpq4` | Получение IP-префиксов по ASN |
| `jq` | `sudo pacman -S jq` | Парсинг JSON-вывода bgpq4 |
| `whois` | `sudo pacman -S whois` | Поиск ASN по домену (только lookup) |
| `bind` | `sudo pacman -S bind` | `dig` для разрешения домена (lookup) |

`ip`, `python3` — уже установлены в базовой системе.

## Установка

```bash
# Установить зависимости
sudo pacman -S yq jq
yay -S bgpq4

# Клонировать / распаковать проект
cd ~/Projects/vpn_de_router

# Запустить установщик
sudo bash install.sh
```

Установщик выполнит:

1. Проверку зависимостей (`yq`, `bgpq4`, `jq`)
2. Создание `/etc/vpn-bypass/` и `/var/cache/vpn-bypass/`
3. Установку скрипта в `/usr/local/bin/vpn-bypass` (права `755`)
4. Установку NM dispatcher hook `/etc/NetworkManager/dispatcher.d/50-vpn-bypass` (права `755`)
5. Копирование конфига (если ещё не существует; существующий не перезаписывается)
6. Подстановку интервала из конфига в `vpn-bypass-update.timer`
7. `systemctl daemon-reload` + `systemctl enable --now vpn-bypass-update.timer`
8. Первоначальное обновление кеша префиксов
9. Вывод статуса

После установки сразу выводится статус:

```text
Config:      /etc/vpn-bypass/config.yaml
Cache:       /var/cache/vpn-bypass/prefixes.txt
Prefixes:    76
Last update: 2026-05-20T14:23:11+03:00
Gateway:     192.168.110.2 dev enp2s0
```

> Если VPN уже подключён в момент установки, NM dispatcher hook не сработает ретроактивно.
> Запустите `sudo vpn-bypass apply` вручную один раз.

## Конфигурация

Файл: `/etc/vpn-bypass/config.yaml`

```yaml
# Интервал обновления кеша префиксов (в часах, рекомендуется не меньше 12)
update_interval_hours: 24

# Не добавлять маршруты с маской длиннее этого значения
# (/25, /26 и длиннее — отсеиваются; /24 и короче — добавляются)
max_prefix_length: 24

# Список автономных систем для обхода VPN
as_list:
  - AS13238   # Yandex
  - AS47541   # VK
  - AS44568   # Ozon
  - AS210524  # Avito

# Дополнительные CIDR вручную (опционально). Пример:
# extra_cidrs:
#   - 1.2.3.0/24
#   - 10.0.0.0/8
extra_cidrs: []
```

После изменения конфига запустите `sudo vpn-bypass update` для обновления кеша.

## Команды

### `vpn-bypass update`

Обновляет кеш IP-префиксов из BGP-базы.

```bash
sudo vpn-bypass update
```

**Алгоритм:**

1. Читает `as_list` и `max_prefix_length` из конфига
2. Для каждого AS: `bgpq4 -4 -j <AS>` → извлекает префиксы через `jq`
3. Добавляет `extra_cidrs` из конфига
4. Фильтрует: отбрасывает маски длиннее `max_prefix_length` (например, `/25` и длиннее при значении `24`)
5. Дедупликация + сортировка: `sort -u`
6. **Атомарная запись**: сначала во временный файл, затем `mv` — `apply` никогда не прочитает частичный кеш
7. Записывает ISO-timestamp в `last-update`

**При ошибке bgpq4:** временный файл удаляется, старый кеш остаётся нетронутым, ошибка пишется в journald (`logger -t vpn-bypass`).

Запускается автоматически systemd-таймером каждые `update_interval_hours` часов и через 5 минут после загрузки системы.

### `vpn-bypass apply`

Добавляет bypass-маршруты через физический шлюз.

```bash
sudo vpn-bypass apply
```

**Алгоритм:**

1. Проверяет наличие кеша; если нет — ошибка в journald, `exit 1`
2. Определяет физический шлюз динамически: первый `default`-маршрут, чей интерфейс не начинается с `tun`
3. Если шлюз не найден — ошибка в journald, `exit 1`
4. Для каждого CIDR в кеше: `ip route add <cidr> via <gw> dev <dev>`; если маршрут уже есть — ошибка игнорируется
5. Пишет в journald: `"applied N bypass routes via <gw> (<dev>)"`

Вызывается автоматически NM dispatcher при событии `vpn-up`. Запускайте вручную, если VPN уже был подключён до установки.

### `vpn-bypass remove`

Удаляет все bypass-маршруты.

```bash
sudo vpn-bypass remove
```

Для каждого CIDR в кеше выполняет `ip route del`; ошибки (маршрут уже удалён) игнорируются. Если кеш отсутствует — тихий `exit 0`. Вызывается автоматически при `vpn-down`.

### `vpn-bypass status`

Показывает текущее состояние системы.

```bash
vpn-bypass status
```

Выводит:

- путь к конфигу
- количество префиксов в кеше
- время последнего обновления
- текущий физический шлюз (`ip route show default | grep -v tun`)
- первые 10 активных bypass-маршрутов из таблицы маршрутизации

### `vpn-bypass lookup [--add] <domain>`

Определяет ASN для домена через `dig` + `whois` и опционально добавляет его в конфиг.

```bash
# Только узнать ASN
sudo vpn-bypass lookup vk.com
# Domain:  vk.com
# IP:      87.240.132.67
# ASN:     AS47541 (VKONTAKTE-SPB-AS)
#
# To route vk.com outside VPN, run:
#   sudo vpn-bypass lookup --add vk.com

# Добавить в конфиг и обновить кеш
sudo vpn-bypass lookup --add vk.com
# Added AS47541 to /etc/vpn-bypass/config.yaml
# Running vpn-bypass update...
```

**Алгоритм `--add`:**

1. Добавляет ASN в `as_list` (если ещё не присутствует)
2. Запускает `vpn-bypass update`
3. Если VPN активен (есть интерфейс `tun0`) — запускает `vpn-bypass apply`

Требует: `sudo pacman -S whois bind`.

## Добавление нового сайта

**Способ 1 — автоматически:**

```bash
sudo vpn-bypass lookup --add example.ru
```

**Способ 2 — вручную, если ASN уже известен:**

```yaml
# /etc/vpn-bypass/config.yaml
as_list:
  - AS12345   # Example
```

```bash
sudo vpn-bypass update
```

**Способ 3 — конкретные IP-диапазоны:**

```yaml
extra_cidrs:
  - 185.30.196.0/22
  - 5.255.255.0/24
```

**Как узнать ASN вручную:**

```bash
# Через dig + whois
dig +short example.ru | head -1 | xargs whois | grep -i origin

# Через mtr с показом ASN
mtr -z example.ru

# Через API
curl https://ipinfo.io/$(dig +short example.ru | head -1)/org
```

## Systemd-таймер

```ini
# vpn-bypass-update.timer
OnBootSec=5min       # первый запуск через 5 минут после старта системы
OnUnitActiveSec=24h  # затем каждые 24 часа (настраивается в конфиге)
```

```bash
# Посмотреть статус и время следующего запуска
systemctl status vpn-bypass-update.timer

# Запустить обновление немедленно
systemctl start vpn-bypass-update.service
```

## Обработка ошибок

| Ситуация | Поведение |
| --- | --- |
| `bgpq4` недоступен при `update` | Старый кеш сохраняется, ошибка в journald, `exit 1` |
| Кеш отсутствует при `vpn-up` | Ошибка в journald, маршруты не добавляются, `exit 1` |
| CIDR уже есть в таблице маршрутов | `ip route add` — ошибка кода возврата подавляется |
| Физический шлюз не определён | Ошибка в journald, `apply` прерывается, `exit 1` |
| Маршрут не найден при `remove` | `ip route del` — ошибка кода возврата подавляется |
| Кеш отсутствует при `remove` | Тихий `exit 0` |

Все события пишутся в journald с тегом `vpn-bypass`:

```bash
journalctl -t vpn-bypass -n 20 --no-pager
```

## Структура проекта

```text
vpn_de_router/
├── install.sh                        # Установщик (требует root)
├── uninstall.sh                      # Деинсталлятор
├── config/
│   └── config.yaml.example           # Шаблон конфига
├── src/
│   ├── vpn-bypass                    # Главный скрипт (bash, set -euo pipefail)
│   └── 50-vpn-bypass                 # NM dispatcher hook
├── systemd/
│   ├── vpn-bypass-update.service     # Type=oneshot, After=network-online.target
│   └── vpn-bypass-update.timer       # __INTERVAL__ заменяется при установке
└── tests/
    └── test-vpn-bypass.sh            # Тест-харнес (30 тестов, без root)
```

### Системные пути после установки

```text
/etc/vpn-bypass/config.yaml                     ← конфиг пользователя
/var/cache/vpn-bypass/prefixes.txt              ← кеш (один CIDR на строку)
/var/cache/vpn-bypass/last-update               ← ISO-timestamp обновления
/usr/local/bin/vpn-bypass                       ← главный скрипт
/etc/NetworkManager/dispatcher.d/50-vpn-bypass  ← NM hook (755, root:root)
/etc/systemd/system/vpn-bypass-update.service
/etc/systemd/system/vpn-bypass-update.timer
```

## Диагностика

```bash
# Статус и время следующего обновления
systemctl status vpn-bypass-update.timer

# Все события vpn-bypass
journalctl -t vpn-bypass -n 20 --no-pager

# Количество активных bypass-маршрутов
ip route show | grep via 192.168.110.2 | wc -l

# Принудительное обновление кеша
sudo vpn-bypass update && vpn-bypass status

# Проверить что трафик к Яндексу идёт не через VPN
tracepath yandex.ru | head -5
# Первый хоп должен быть через локальный шлюз, не через 10.8.x.x
```

## Удаление

```bash
sudo bash uninstall.sh
```

Деинсталлятор выполняет в правильном порядке:

1. `systemctl disable --now vpn-bypass-update.timer`
2. Удаление systemd-юнитов + `daemon-reload`
3. Удаление NM dispatcher hook
4. `vpn-bypass remove` — сначала удаляем маршруты, пока бинарь ещё существует
5. `rm /usr/local/bin/vpn-bypass`
6. `rm -rf /var/cache/vpn-bypass/`
7. Интерактивный вопрос: удалить `/etc/vpn-bypass/` (конфиг)?

## Тесты

```bash
bash tests/test-vpn-bypass.sh
# Results: 30 passed, 0 failed
```

Тесты не требуют root — используют mock-команды (`bgpq4`, `ip`, `dig`, `whois`) в `$PATH` и переменные окружения `VPN_BYPASS_CONFIG` / `VPN_BYPASS_CACHE_DIR` для перенаправления всех системных путей во временную директорию.
