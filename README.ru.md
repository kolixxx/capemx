# CapeMX

[English version](README.md)

Фильтр содержимого для почтового сервера **Postfix**. Он берёт вложения писем (и по желанию ссылки из текста) и отправляет их на анализ в песочницу **CAPE (CAPEv2)**. Письмо всегда доставляется адресату дальше: сбой анализа его не задерживает и не отклоняет.

Основа: CuckooMX Xavier Mertens (2012, для Cuckoo 0.4, прямая запись в базу). Этот проект отправляет файлы через REST API CAPE. Имена файлов остались прежними (`cuckoomx.pl`, `cuckoomx.conf`, служба `cuckoomx` в `master.cf`), чтобы на сервере со старым CuckooMX хватило заменить файлы и поправить конфиг.

## Как это работает

1. Postfix передаёт письмо скрипту `cuckoomx.pl` (content filter).
2. Скрипт разбирает MIME и достаёт вложения. Архивы ZIP при включённой опции распаковывает, а если распаковать не удалось (архив с паролем, повреждён), отправляет сам архив. Ссылки из текста достаёт, только если это включено. Пропускает типы и адреса из списков игнорирования.
3. Для каждого файла вызывается `POST …/tasks/create/file/`, для каждой ссылки `POST …/tasks/create/url/`, с токеном API.
4. Письмо возвращается в Postfix через `sendmail` и уходит получателю. Рабочий каталог письма удаляется.

## Схема сети

Почтовый сервер отправляет файлы в CAPE на порт **8000** (`http://АДРЕС_CAPE:8000/apiv2`) с токеном отдельного пользователя CAPE. По пути должен быть открыт TCP 8000 от почтового сервера к машине CAPE. Трафик идёт по HTTP, без шифрования.

## Установка

### 1. Машина CAPE: пользователь и токен для CapeMX

На машине CAPE уже должны быть включены вход по паролю и токены API (`[web_auth] enabled = yes` в `web.conf`, `token_auth_enabled = yes` и `ratelimit = no` в `api.conf`). Если они ещё не включены, сделайте это по [шагу 1 README Suricata2Cape](https://github.com/kolixxx/Opnsense-Suricata2Cape-Plugin/blob/main/README.ru.md#1-машина-cape-пароль-и-токены).

Для CapeMX заведите отдельного служебного пользователя, чтобы его токен можно было заменить, не трогая OPNsense. На машине CAPE:

```bash
cd /opt/CAPEv2/web

# служебный пользователь без пароля: войти им в браузере нельзя
sudo -u cape uv run --no-sync python manage.py shell -c "from django.contrib.auth.models import User; User.objects.create_user('capemx')"

# токен для него: команда выводит его на экран
sudo -u cape uv run --no-sync python manage.py drf_create_token capemx
```

Посмотреть токен позже можно той же командой `drf_create_token capemx`: если токен уже есть, она выводит его, а не создаёт новый. Ключ `-r` создаёт новый токен, и старый сразу перестаёт работать.

### 2. Почтовый сервер: зависимости

Debian/Ubuntu:

```sh
sudo apt update
sudo apt install libwww-perl libmime-tools-perl libfile-libmagic-perl \
     libarchive-extract-perl unzip liburi-find-perl libxml-xpath-perl
```

`JSON::PP`, `Digest::MD5`, `File::Temp` и `Sys::Syslog` входят в состав Perl. `libwww-perl` (LWP) отвечает за запросы к API, `unzip` нужен для распаковки архивов.

Проверка:

```sh
perl -MLWP::UserAgent -MMIME::Parser -MFile::LibMagic -MArchive::Extract -MURI::Find -MXML::XPath -MJSON::PP -e 'print "ok\n"'
```

### 3. Почтовый сервер: файлы

Скачайте выпуск и разложите файлы (от root):

```sh
cd /tmp
curl -L -o capemx.tar.gz https://github.com/kolixxx/capemx/archive/refs/tags/v0.1.2.tar.gz
tar xzf capemx.tar.gz
cd capemx-0.1.2

# пользователь, от которого Postfix запускает фильтр (если его ещё нет)
id cuckoo >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin cuckoo

install -d -m 755 /data/cuckoo /data/cuckoo/conf
install -d -m 700 -o cuckoo /data/cuckoo/quarantine
install -m 755 cuckoomx.pl /data/cuckoo/cuckoomx.pl
install -m 640 -g cuckoo cuckoomx.conf /data/cuckoo/conf/cuckoomx.conf
install -m 644 test_cape_api.pl /data/cuckoo/test_cape_api.pl
```

Если на сервере уже стоит старый CuckooMX, сохраните его конфиг (`cp /data/cuckoo/conf/cuckoomx.conf /root/cuckoomx.conf.old`) перед последней командой `install`, а затем перенесите из него свои списки `<ignore-mime>` и `<ignore-url>`.

Конфиг содержит токен, поэтому он доступен на чтение только root и группе `cuckoo` (`640`). Путь к нему задан в начале скрипта (`$configFile`).

### 4. Настройка

В `/data/cuckoo/conf/cuckoomx.conf`, секция `<cuckoo>`:

```xml
<api-url>http://АДРЕС_CAPE:8000/apiv2</api-url>
<api-token>ТОКЕН_ИЗ_ШАГА_1</api-token>
<guest></guest>
<route>inetsim</route>
<options></options>
```

Внутри комментариев XML (`<!-- … -->`) не может быть двух дефисов подряд, поэтому не вставляйте туда команды с ключами вида `--no-sync`: конфиг перестанет читаться.

В секции `<logging>` замените адрес в `<notify>` на свой (сейчас скрипт его не использует).

Проверьте связь с CAPE и токен (задача не создаётся):

```sh
perl /data/cuckoo/test_cape_api.pl http://АДРЕС_CAPE:8000/apiv2 ТОКЕН
```

| Ответ | Значение |
|---|---|
| `OK: CAPE is reachable, the token is accepted…` | всё работает |
| `no connection to CAPE` | соединения нет: порт 8000 закрыт по пути или неверный адрес |
| `the token was not accepted` | токен скопирован неверно |
| `wrong URL` | адрес должен заканчиваться на `:8000/apiv2` |

### 5. Postfix

В `/etc/postfix/master.cf` добавьте фильтр к службе `smtp` и опишите службу `cuckoomx`:

```
smtp      inet  n       -       -       -       -       smtpd
        -o content_filter=cuckoomx

cuckoomx  unix  -       n       n       -       -       pipe
        user=cuckoo argv=/data/cuckoo/cuckoomx.pl -f ${sender} -- ${recipient}
```

Строка `smtp` в `master.cf` уже есть: добавьте к ней только `-o content_filter=cuckoomx`. Строки продолжения начинаются с пробелов.

```sh
sudo postfix check
sudo systemctl restart postfix
```

### 6. Проверка всей цепочки

Отправьте на сервер письмо с вложением, например с `.exe` в архиве ZIP, и смотрите журнал:

```sh
journalctl -t cuckoomx -f        # или: grep cuckoomx /var/log/mail.log
```

Ожидаются строки `Submitting file "…" (… package: exe, route: inetsim) to http://АДРЕС_CAPE:8000/apiv2/tasks/create/file/` и `Sandbox API file "…" submission succeeded: {"error": false, … "task_ids": […]}`. Задача появится в веб-интерфейсе CAPE в разделе **Recent**, а письмо дойдёт до адресата.

## Настройки (`cuckoomx.conf`)

Секция `<cuckoo>`:

| Параметр | Значение |
|---|---|
| `<api-url>` | `http://АДРЕС_CAPE:8000/apiv2` |
| `<api-token>` | токен пользователя `capemx` (шаг 1) |
| `<guest>` | метка ВМ из конфига CAPE (например `win10`); пусто = любая подходящая |
| `<route>` | `inetsim` (по умолчанию). Пусто = маршрут по умолчанию из `routing.conf` CAPE, в поставке там `none` (сети у гостя нет) |
| `<options>` | дополнительные опции задачи через запятую, например `timeout=120,enforce_timeout=1`. `timeout`, `enforce_timeout` и `priority` уходят в CAPE отдельными полями |

> **Не ставьте `internet`.** Вложения почты часто вредоносные, а этот маршрут выпускает их в настоящую сеть. Оставьте `inetsim`: анализ идёт с имитацией интернета.

Секция `<core>`:

| Параметр | Значение |
|---|---|
| `<outputdir>` | рабочий каталог; для каждого письма создаётся подкаталог, после доставки он удаляется |
| `<process-zip>` | `yes`: распаковывать ZIP и отправлять файлы из него; `no`: отправлять архив целиком |
| `<process-rar>` | не используется: распаковка RAR не реализована, RAR уходит в CAPE как есть |
| `<process-url>` | `yes`: отправлять ссылки из текста писем. По умолчанию `no`: в обычной почте ссылок много, и каждая заняла бы CAPE на несколько минут |

`<ignore-mime>`: типы вложений, которые не отправляются (по умолчанию текст, HTML, картинки, подписи). `<ignore-url>`: регулярные выражения для ссылок, которые не отправляются.

## Определение типа файла

Вложения сохраняются под исходными именами, поэтому CAPE видит настоящие расширения. Дополнительно тип определяется по содержимому (libmagic): PE получают пакет `exe` или `dll`, документы Office пакеты `doc`, `xls`, `ppt`, PDF пакет `pdf`. Патчи (`diff`) не отправляются. Остальное уходит без пакета, и CAPE выбирает способ запуска сам.

Документы Office и PDF имеет смысл анализировать, только если в гостевой ВМ CAPE установлены Office и программа просмотра PDF. Если их нет, добавьте эти типы в `<ignore-mime>`.

## Частые проблемы

| Симптом в журнале | Причина |
|---|---|
| `Can't connect to …` | нет связи с CAPE: адрес, порт 8000, файрвол |
| `401`/`403` | неверный токен |
| `404 Not Found` | неверный адрес: нужен `…:8000/apiv2` |
| `redirected` | в `<api-url>` `http` вместо `https` или другой хост; POST при перенаправлении теряется |
| `Sandbox API rejected …` | CAPE отклонил задачу, причина в тексте: нет такой ВМ или маршрута, отправка выключена в `api.conf` |
| `Cannot load configuration … mail deferred` | нет конфига, у пользователя фильтра нет прав на чтение или ошибка в XML. Письма ждут в очереди Postfix, пока конфиг не исправят. Проверка XML: `perl -MXML::Parser -e 'XML::Parser->new->parsefile(shift); print "xml ok\n"' /data/cuckoo/conf/cuckoomx.conf` |
| `Fatal error, mail deferred` | непредвиденная ошибка скрипта; письмо осталось в очереди Postfix, причина в тексте строки |
| `mail deferred` | `sendmail` вернул ошибку; Postfix повторит доставку позже |

Если CAPE недоступен, файлы письма в анализ не попадут (повторной отправки нет), а само письмо доставляется как обычно.

## Удаление

1. Уберите `-o content_filter=cuckoomx` и службу `cuckoomx` из `master.cf`, выполните `systemctl restart postfix`.
2. Удалите файлы: `rm -rf /data/cuckoo` (если там нет ничего другого).
3. На машине CAPE удалите пользователя вместе с токеном:

   ```bash
   cd /opt/CAPEv2/web
   sudo -u cape uv run --no-sync python manage.py shell -c "from django.contrib.auth.models import User; User.objects.filter(username='capemx').delete()"
   ```

## Статус проверки

Проверено на тестовом стенде с настоящим разбором MIME (MIME-tools) и сервером, имитирующим API CAPE. Письмо с вложением `.exe` и архивом ZIP обработано: три файла ушли с заголовком `Token` и полями `package`/`route`, файлы из архива не смогли перезаписать служебные файлы фильтра. Письмо доставлено без изменений, рабочий каталог удалён. При ошибке `sendmail` письмо остаётся в очереди Postfix (код 75). Первая установка v0.1.0 на настоящий Postfix выявила ошибку: в комментарии конфига стояло `--`, XML не читался, скрипт падал, и Postfix возвращал письма отправителям. В v0.1.1 комментарий исправлен, а любая ошибка конфига или скрипта теперь оставляет письмо в очереди Postfix (код 75), а не отклоняет его. В v0.1.2 фильтр больше нигде не отклоняет письма и распаковывает ZIP с типом `application/x-zip-compressed` (так их помечают Gmail и Windows). После этого на настоящем сервере (Ubuntu 24.04, Postfix 3.8) письмо из Gmail с ZIP-вложением прошло через фильтр, и файл ушёл в CAPE как задача.

**Обновление с v0.1.0 или v0.1.1:** замените `cuckoomx.pl`. Если обновляетесь с v0.1.0, удалите также из своего `cuckoomx.conf` строку комментария с `--no-sync` (или ключ ` --no-sync` в ней).

## Лицензия

BSD 3-Clause, как у исходного CuckooMX (текст в начале `cuckoomx.pl`).
