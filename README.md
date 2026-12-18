# CapeMX

[Русская версия](README.ru.md)

A content filter for the **Postfix** mail server. It takes mail attachments (and, optionally, links from the message text) and submits them for analysis to a **CAPE (CAPEv2)** sandbox. The mail is always delivered on: a failed analysis never delays or rejects it.

Based on CuckooMX by Xavier Mertens (2012, for Cuckoo 0.4, writing straight into its database). This project submits files through the CAPE REST API. The file names are unchanged (`cuckoomx.pl`, `cuckoomx.conf`, the `cuckoomx` service in `master.cf`), so on a server with the old CuckooMX it is enough to replace the files and adjust the config.

## How it works

1. Postfix hands the mail to `cuckoomx.pl` (content filter).
2. The script parses the MIME structure and extracts the attachments. With the option on, it unpacks ZIP archives; if an archive cannot be unpacked (password, damage) it submits the archive itself. It extracts links from the text only if that is enabled. Types and addresses from the ignore lists are skipped.
3. Each file goes to `POST …/tasks/create/file/`, each link to `POST …/tasks/create/url/`, with an API token.
4. The mail goes back to Postfix through `sendmail` and on to the recipient. The mail's work directory is deleted.

## Network

The mail server sends files to CAPE on port **8000** (`http://CAPE_HOST:8000/apiv2`) with the token of a dedicated CAPE user. TCP 8000 from the mail server to the CAPE machine must be open along the way. The traffic is plain HTTP, not encrypted.

## Installation

### 1. CAPE machine: a user and token for CapeMX

Password login and API tokens must already be on in CAPE (`[web_auth] enabled = yes` in `web.conf`, `token_auth_enabled = yes` and `ratelimit = no` in `api.conf`). If they are not, follow [step 1 of the Suricata2Cape README](https://github.com/kolixxx/Opnsense-Suricata2Cape-Plugin/blob/main/README.md#1-cape-host-password-and-tokens).

Create a separate service user for CapeMX, so its token can be replaced without touching OPNsense. On the CAPE machine:

```bash
cd /opt/CAPEv2/web

# service user without a password: it cannot log in to the web UI
sudo -u cape uv run --no-sync python manage.py shell -c "from django.contrib.auth.models import User; User.objects.create_user('capemx')"

# its token: the command prints it
sudo -u cape uv run --no-sync python manage.py drf_create_token capemx
```

To see the token later, run the same `drf_create_token capemx`: if the token exists, it prints it instead of creating a new one. The `-r` switch creates a new token, and the old one stops working at once.

### 2. Mail server: dependencies

Debian/Ubuntu:

```sh
sudo apt update
sudo apt install libwww-perl libmime-tools-perl libfile-libmagic-perl \
     libarchive-extract-perl unzip liburi-find-perl libxml-xpath-perl
```

`JSON::PP`, `Digest::MD5`, `File::Temp` and `Sys::Syslog` ship with Perl. `libwww-perl` (LWP) makes the API requests, `unzip` unpacks archives.

Check:

```sh
perl -MLWP::UserAgent -MMIME::Parser -MFile::LibMagic -MArchive::Extract -MURI::Find -MXML::XPath -MJSON::PP -e 'print "ok\n"'
```

### 3. Mail server: files

Download the release and install the files (as root):

```sh
cd /tmp
curl -L -o capemx.tar.gz https://github.com/kolixxx/capemx/archive/refs/tags/v0.1.2.tar.gz
tar xzf capemx.tar.gz
cd capemx-0.1.2

# the user Postfix runs the filter as (if it does not exist yet)
id cuckoo >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin cuckoo

install -d -m 755 /data/cuckoo /data/cuckoo/conf
install -d -m 700 -o cuckoo /data/cuckoo/quarantine
install -m 755 cuckoomx.pl /data/cuckoo/cuckoomx.pl
install -m 640 -g cuckoo cuckoomx.conf /data/cuckoo/conf/cuckoomx.conf
install -m 644 test_cape_api.pl /data/cuckoo/test_cape_api.pl
```

If the old CuckooMX is installed, save its config (`cp /data/cuckoo/conf/cuckoomx.conf /root/cuckoomx.conf.old`) before the last `install` commands, then carry your `<ignore-mime>` and `<ignore-url>` lists over.

The config holds the token, so only root and the `cuckoo` group can read it (`640`). Its path is set at the top of the script (`$configFile`).

### 4. Configuration

In `/data/cuckoo/conf/cuckoomx.conf`, section `<cuckoo>`:

```xml
<api-url>http://CAPE_HOST:8000/apiv2</api-url>
<api-token>TOKEN_FROM_STEP_1</api-token>
<guest></guest>
<route>inetsim</route>
<options></options>
```

XML comments (`<!-- … -->`) cannot contain two hyphens in a row, so do not paste commands with options such as `--no-sync` into them: the config would stop loading.

In the `<logging>` section put your own address in `<notify>` (the script does not use it yet).

Check the connection to CAPE and the token (no task is created):

```sh
perl /data/cuckoo/test_cape_api.pl http://CAPE_HOST:8000/apiv2 TOKEN
```

| Output | Meaning |
|---|---|
| `OK: CAPE is reachable, the token is accepted…` | everything works |
| `no connection to CAPE` | no connection: port 8000 is blocked on the way, or the address is wrong |
| `the token was not accepted` | the token was copied wrong |
| `wrong URL` | the address must end in `:8000/apiv2` |

### 5. Postfix

In `/etc/postfix/master.cf`, add the filter to the `smtp` service and define the `cuckoomx` service:

```
smtp      inet  n       -       -       -       -       smtpd
        -o content_filter=cuckoomx

cuckoomx  unix  -       n       n       -       -       pipe
        user=cuckoo argv=/data/cuckoo/cuckoomx.pl -f ${sender} -- ${recipient}
```

The `smtp` line is already in `master.cf`: only add `-o content_filter=cuckoomx` to it. Continuation lines start with spaces.

```sh
sudo postfix check
sudo systemctl restart postfix
```

### 6. End-to-end check

Send the server a mail with an attachment, for example an `.exe` inside a ZIP archive, and watch the log:

```sh
journalctl -t cuckoomx -f        # or: grep cuckoomx /var/log/mail.log
```

Expect `Submitting file "…" (… package: exe, route: inetsim) to http://CAPE_HOST:8000/apiv2/tasks/create/file/` and `Sandbox API file "…" submission succeeded: {"error": false, … "task_ids": […]}`. The task shows up in the CAPE web UI under **Recent**, and the mail reaches the recipient.

## Settings (`cuckoomx.conf`)

Section `<cuckoo>`:

| Setting | Value |
|---|---|
| `<api-url>` | `http://CAPE_HOST:8000/apiv2` |
| `<api-token>` | token of the `capemx` user (step 1) |
| `<guest>` | VM label from the CAPE config (e.g. `win10`); empty = any suitable machine |
| `<route>` | `inetsim` (default). Empty = the default route from CAPE `routing.conf`, which ships as `none` (no network in the guest) |
| `<options>` | extra task options, comma separated, e.g. `timeout=120,enforce_timeout=1`. `timeout`, `enforce_timeout` and `priority` are sent to CAPE as separate fields |

> **Do not use `internet`.** Mail attachments are often malicious, and this route lets them out to the real network. Keep `inetsim`: the analysis runs against a simulated internet.

Section `<core>`:

| Setting | Value |
|---|---|
| `<outputdir>` | work directory; each mail gets a subdirectory that is deleted after delivery |
| `<process-zip>` | `yes`: unpack ZIP and submit the files inside; `no`: submit the archive as a whole |
| `<process-rar>` | not used: RAR unpacking is not implemented, RAR goes to CAPE as is |
| `<process-url>` | `yes`: submit links from the mail text. Default `no`: ordinary mail has many links, and each would keep CAPE busy for minutes |

`<ignore-mime>`: attachment types that are not submitted (by default text, HTML, images, signatures). `<ignore-url>`: regular expressions for links that are not submitted.

## File type detection

Attachments are saved under their original names, so CAPE sees the real extensions. The type is also detected from the content (libmagic): PE files get the `exe` or `dll` package, Office documents `doc`, `xls`, `ppt`, PDF `pdf`. Patches (`diff`) are not submitted. Everything else goes without a package, and CAPE chooses how to run it.

Office documents and PDFs are worth analysing only if the CAPE guest VM has Office and a PDF viewer. If it does not, add these types to `<ignore-mime>`.

## Troubleshooting

| Log message | Cause |
|---|---|
| `Can't connect to …` | no connection to CAPE: address, port 8000, firewall |
| `401`/`403` | wrong token |
| `404 Not Found` | wrong address: it must be `…:8000/apiv2` |
| `redirected` | `<api-url>` has `http` instead of `https`, or another host; a POST is lost on a redirect |
| `Sandbox API rejected …` | CAPE refused the task, the reason is in the text: no such VM or route, submission disabled in `api.conf` |
| `Cannot load configuration … mail deferred` | the config is missing, the filter user cannot read it, or the XML is broken. Mail waits in the Postfix queue until the config is fixed. XML check: `perl -MXML::Parser -e 'XML::Parser->new->parsefile(shift); print "xml ok\n"' /data/cuckoo/conf/cuckoomx.conf` |
| `Fatal error, mail deferred` | an unexpected script error; the mail stays in the Postfix queue, the reason is in the log line |
| `mail deferred` | `sendmail` returned an error; Postfix retries the delivery later |

If CAPE is unreachable, the mail's files are not analysed (there is no retry), and the mail itself is delivered as usual.

## Uninstall

1. Remove `-o content_filter=cuckoomx` and the `cuckoomx` service from `master.cf`, run `systemctl restart postfix`.
2. Delete the files: `rm -rf /data/cuckoo` (if nothing else lives there).
3. On the CAPE machine, delete the user together with its token:

   ```bash
   cd /opt/CAPEv2/web
   sudo -u cape uv run --no-sync python manage.py shell -c "from django.contrib.auth.models import User; User.objects.filter(username='capemx').delete()"
   ```

## Test status

Tested on a bench with real MIME parsing (MIME-tools) and a server imitating the CAPE API. A mail with an `.exe` attachment and a ZIP archive was processed: three files were sent with the `Token` header and the `package`/`route` fields, and archive members could not overwrite the filter's own files. The mail was delivered unchanged and the work directory was deleted. When `sendmail` fails, the mail stays in the Postfix queue (exit code 75). The first installation of v0.1.0 on a real Postfix found a bug: a config comment contained `--`, the XML did not load, the script died and Postfix returned mail to the senders. In v0.1.1 the comment is fixed, and any config or script error now leaves the mail in the Postfix queue (exit code 75) instead of bouncing it. In v0.1.2 the filter never bounces mail anywhere and unpacks ZIP files typed `application/x-zip-compressed` (as Gmail and Windows label them). After that, on a real server (Ubuntu 24.04, Postfix 3.8) a mail from Gmail with a ZIP attachment passed through the filter and the file reached CAPE as a task.

**Upgrading from v0.1.0 or v0.1.1:** replace `cuckoomx.pl`. If you came from v0.1.0, also remove the comment line with `--no-sync` (or the ` --no-sync` option in it) from your `cuckoomx.conf`.

## License

BSD 3-Clause, as the original CuckooMX (text at the top of `cuckoomx.pl`).
