# CapeMX

Фильтр содержимого для почтового сервера **Postfix**: берёт вложения писем (и ссылки из текста) и автоматически отправляет их на анализ в песочницу **CAPE (CAPEv2)**. Письмо при этом всегда доставляется адресату дальше, сбой анализа письмо не задерживает и не отклоняет. Cuckoo 2.x тоже поддерживается, это выбирается настройкой.

Основа: CuckooMX Xavier Mertens (2012, под Cuckoo 0.4, прямая запись в базу). Версия с отправкой через REST API и поддержкой CAPE: этот проект. Имена файлов остались прежними (`cuckoomx.pl`, `cuckoomx.conf`, служба `cuckoomx` в `master.cf`), чтобы старые настройки Postfix продолжали работать.

## Как это работает

1. Postfix передаёт письмо скрипту `cuckoomx.pl` (content filter).
2. Скрипт разбирает MIME, достаёт вложения (архивы ZIP при включённой опции распаковывает) и, если включено, ссылки из текста; пропускает типы и адреса из списков игнорирования.
3. Для каждого файла вызывается `POST …/tasks/create/file/`, для каждой ссылки `POST …/tasks/create/url/`.
4. Письмо возвращается в Postfix (`sendmail`) и уходит получателю.

## Что изменилось по сравнению с CuckooMX

| Тема | Было | Стало |
|---|---|---|
| Как отправляется | запись в SQLite Cuckoo (`INSERT INTO tasks`) | REST API |
| Адрес API | `http://host:8090` | `http://host:8000/apiv2` (для CAPE) |
| Адреса запросов | `/tasks/create/file` | `/tasks/create/file/` и `/tasks/create/url/` (со слэшем) |
| Заголовок | `Authorization: Bearer …` | `Authorization: Token …` |
| Маршрут сети | не задавался | параметр `<route>`, по умолчанию `inetsim` |
| Опции задачи | не было | параметр `<options>` |
| Пакет анализа | неизвестные типы становились `exe` | неизвестные типы идут **без** пакета: CAPE определяет сам |
| Имя машины | задавалось | необязательно (пусто = любая) |
| Ответ API | только HTTP-код | разбирается и JSON (`"error": true` при HTTP 200) |
| Проверка API | `test_cuckoo_api.pl` | `test_cape_api.pl` (только чтение, ничего не отправляет) |

Исправлено попутно в основном коде (было в исходной версии): опечатка `syslogOuput` в ветке удаления карантина (при сбое удаления скрипт падал бы с ошибкой вместо записи в журнал) и предупреждение Perl «uninitialized value» при разборе ссылок.

## Что нужно на стороне CAPE

`conf/api.conf`:

- `[filecreate] enabled = yes` и `[urlcreate] enabled = yes` (по умолчанию включены);
- если используете токен: `token_auth_enabled = yes` в `[api]`. Токен: `sudo -u cape uv run --no-sync python manage.py drf_create_token <пользователь>` (из каталога `web`) или  
  `curl -d "username=U&password=P" http://ХОСТ:8000/apiv2/api-token-auth/`;
- лимиты запросов (`rps`/`rpm`) в секциях `[filecreate]` и `[urlcreate]`: при почтовом потоке могут резать отправки.

`conf/routing.conf` для маршрута `inetsim`: `[inetsim] enabled = yes`, верные `server` и `interface`, запущены `cape-rooter` и сам INetSim.

> **Важно про маршрут по умолчанию.** `enabled = yes` в `[inetsim]` лишь разрешает маршрут. Если в запросе `route` не указан, CAPE берёт `[routing] route`, а в поставке там `none` (сети у гостя нет). CapeMX по умолчанию передаёт `route=inetsim`, поэтому от общего значения не зависит.

## Установка

Требования: Postfix, работающий CAPE, модули Perl: `LWP::UserAgent`, `HTTP::Request::Common`, `JSON::PP` (входит в Perl), `MIME::Parser` (MIME-tools), `File::LibMagic`, `Archive::Extract`, `URI::Find`, `XML::XPath`, `Digest::MD5`, `File::Temp`, `Sys::Syslog`.

Debian/Ubuntu:

```sh
sudo apt install libwww-perl libmime-tools-perl libfile-libmagic-perl \
     libarchive-extract-perl liburi-find-perl libxml-xpath-perl
```

1. Скопируйте `cuckoomx.pl` в рабочий каталог (например, `/data/cuckoo/`) и сделайте исполняемым: `chmod +x cuckoomx.pl`.
2. Скопируйте `cuckoomx.conf` в `/data/cuckoo/conf/cuckoomx.conf` (путь задан в начале скрипта, переменная `$configFile`) и отредактируйте.
3. Проверьте доступ к API: `perl test_cape_api.pl http://ХОСТ:8000/apiv2 ТОКЕН`.
4. Настройте Postfix, `master.cf`:

   ```
   smtp      inet  n       -       -       -       -       smtpd
           -o content_filter=cuckoomx

   cuckoomx  unix  -       n       n       -       -       pipe
           user=cuckoo argv=/data/cuckoo/cuckoomx.pl -f ${sender} -- ${recipient}
   ```

   Пользователь `cuckoo` должен иметь право писать в каталог карантина (`<outputdir>`) и читать конфиг.
5. Перезапустите Postfix: `systemctl restart postfix`.

## Настройки (`cuckoomx.conf`, секция `<cuckoo>`)

| Параметр | Значение |
|---|---|
| `<api-flavor>` | `cape` (по умолчанию) или `cuckoo` |
| `<api-url>` | CAPE: `http://ХОСТ:8000/apiv2`. Cuckoo 2.x: `http://ХОСТ:8090` |
| `<api-token>` | необязательно; для CAPE нужен, только если включён `token_auth_enabled` |
| `<guest>` | метка ВМ из конфига CAPE; пусто = любая подходящая |
| `<route>` | `inetsim` (по умолчанию), `internet`, `tor`, `none`, `drop` или имя VPN. Пусто = маршрут по умолчанию из `routing.conf` |
| `<options>` | строка `options` через запятую, например `timeout=120,enforce_timeout=1` |

Если какого-то из элементов в старом конфиге нет, используется значение по умолчанию. Остальные секции (`<core>`, `<logging>`, `<ignore-mime>`, `<ignore-url>`) работают как раньше.

> **Осторожно с `internet`.** Вложения почты в основном вредоносные. Маршрут `internet` выпускает их в настоящую сеть, поэтому по умолчанию стоит `inetsim`.

## Определение типа файла

Вложения сохраняются под исходными именами, поэтому CAPE видит настоящие расширения. Дополнительно тип определяется по содержимому (libmagic): Office-документы, PDF, HTML, PE (`exe`/`dll`) получают свой пакет; `diff`/патчи не отправляются; остальное уходит без пакета (в режиме legacy Cuckoo 2.x как `exe`). Пакета `php` в CAPE нет, поэтому PHP-скрипты идут без пакета.

## Проверка и логи

Журнал пишется в syslog с программой `cuckoomx` и фасилити `mail`:

```sh
journalctl -t cuckoomx -f        # или grep cuckoomx /var/log/mail.log
```

Нормальные строки: `Submitting file "…" (… package: exe, route: inetsim, flavor: cape) to …/tasks/create/file/` и `Sandbox API file "…" submission succeeded: {"error": false, …}`.

Проверка вручную, без Postfix (читает письмо из файла и вызывает фильтр):

```sh
perl cuckoomx.pl -f from@example.com to@example.com < test.eml
```

Внимание: фильтр передаёт письмо в `sendmail` из `<sendmailpath>`, поэтому для сухого запуска подставьте в конфиге заглушку вместо настоящего `sendmail`.

## Частые проблемы

| Симптом в логе | Причина |
|---|---|
| `404 Not Found` | неверный адрес: для CAPE нужен `…:8000/apiv2` |
| `401`/`403` | токен не передан или не включён `token_auth_enabled` |
| `Sandbox API rejected …` при HTTP 200 | CAPE отклонил задачу (в тексте причина: API отключён, нет такой ВМ или маршрута, лимит запросов) |
| `redirected` | в `<api-url>` указан `http` вместо `https` или другой хост; POST при редиректе теряется |
| анализ идёт, но сети у гостя нет | `route` пуст, а в `routing.conf` стоит `none`; либо `inetsim` не настроен, не запущен `cape-rooter` |

## Статус проверки

Скрипт проверен локально: письмо с вложениями `exe` и `pdf` и ссылкой в тексте обработано, три запроса ушли на тестовый сервер, имитирующий API CAPE, с верными адресами, заголовком `Token` и полями `package`/`machine`/`route`/`options`; письмо доставлено дальше. С настоящими CAPE и Postfix полный цикл **ещё не прогонялся**, это нужно проверить при первой установке. Распаковка архивов ZIP/RAR в этой проверке не участвовала.
