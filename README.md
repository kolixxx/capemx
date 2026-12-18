# CapeMX

A content filter for the **Postfix** mail server: it takes e-mail attachments (and links from the message text) and automatically submits them for analysis to a **CAPE (CAPEv2)** sandbox. The mail is always delivered onwards; an analysis failure never delays or bounces it. Cuckoo 2.x is still supported through a setting.

Based on CuckooMX by Xavier Mertens (2012, for Cuckoo 0.4, direct database writes). This version submits through the REST API and supports CAPE. File names are unchanged (`cuckoomx.pl`, `cuckoomx.conf`, the `cuckoomx` service in `master.cf`) so existing Postfix setups keep working.

Russian version: [README.ru.md](README.ru.md).

## How it works

1. Postfix hands the message to `cuckoomx.pl` (content filter).
2. The script parses the MIME structure, extracts attachments (unpacks ZIP archives if enabled) and, if enabled, links from the text; types and URLs from the ignore lists are skipped.
3. Each file is sent with `POST …/tasks/create/file/`, each link with `POST …/tasks/create/url/`.
4. The message is passed back to Postfix (`sendmail`) and delivered.

## Changes compared with CuckooMX

| Topic | Before | Now |
|---|---|---|
| Submission | write to Cuckoo's SQLite (`INSERT INTO tasks`) | REST API |
| API base | `http://host:8090` | `http://host:8000/apiv2` (CAPE) |
| Endpoints | `/tasks/create/file` | `/tasks/create/file/` and `/tasks/create/url/` (trailing slash) |
| Auth header | `Authorization: Bearer …` | `Authorization: Token …` |
| Network route | not set | `<route>` setting, default `inetsim` |
| Task options | none | `<options>` setting |
| Analysis package | unknown types became `exe` | unknown types are sent **without** a package; CAPE detects it |
| Machine name | set | optional (empty = any) |
| API reply | HTTP status only | JSON parsed too (`"error": true` on HTTP 200) |
| API check script | `test_cuckoo_api.pl` | `test_cape_api.pl` (read-only, submits nothing) |

Also fixed in the main code (present in the original): the `syslogOuput` typo in the quarantine cleanup branch (it would have died instead of logging if cleanup failed) and a Perl "uninitialized value" warning while parsing links.

## CAPE side requirements

`conf/api.conf`:

- `[filecreate] enabled = yes` and `[urlcreate] enabled = yes` (defaults);
- for a token: `token_auth_enabled = yes` in `[api]`. Create it with `sudo -u cape uv run --no-sync python manage.py drf_create_token <user>` (in `web`) or  
  `curl -d "username=U&password=P" http://HOST:8000/apiv2/api-token-auth/`;
- rate limits (`rps`/`rpm`) in `[filecreate]` and `[urlcreate]` may throttle a busy mail flow.

`conf/routing.conf` for the `inetsim` route: `[inetsim] enabled = yes`, correct `server` and `interface`, `cape-rooter` and INetSim running.

> **Default route caveat.** `enabled = yes` under `[inetsim]` only allows the route. With no `route` in the request CAPE uses `[routing] route`, shipped as `none` (no network in the guest). CapeMX sends `route=inetsim` by default, so it does not depend on that global value.

## Installation

Requirements: Postfix, a working CAPE, Perl modules `LWP::UserAgent`, `HTTP::Request::Common`, `JSON::PP` (core), `MIME::Parser` (MIME-tools), `File::LibMagic`, `Archive::Extract`, `URI::Find`, `XML::XPath`, `Digest::MD5`, `File::Temp`, `Sys::Syslog`.

Debian/Ubuntu:

```sh
sudo apt install libwww-perl libmime-tools-perl libfile-libmagic-perl \
     libarchive-extract-perl liburi-find-perl libxml-xpath-perl
```

1. Copy `cuckoomx.pl` to a working directory (e.g. `/data/cuckoo/`) and `chmod +x` it.
2. Copy `cuckoomx.conf` to `/data/cuckoo/conf/cuckoomx.conf` (the path is the `$configFile` variable at the top of the script) and edit it.
3. Check the API: `perl test_cape_api.pl http://HOST:8000/apiv2 TOKEN`.
4. Postfix `master.cf`:

   ```
   smtp      inet  n       -       -       -       -       smtpd
           -o content_filter=cuckoomx

   cuckoomx  unix  -       n       n       -       -       pipe
           user=cuckoo argv=/data/cuckoo/cuckoomx.pl -f ${sender} -- ${recipient}
   ```

   The `cuckoo` user needs write access to the quarantine directory (`<outputdir>`) and read access to the config.
5. `systemctl restart postfix`.

## Settings (`cuckoomx.conf`, `<cuckoo>` section)

| Element | Value |
|---|---|
| `<api-flavor>` | `cape` (default) or `cuckoo` |
| `<api-url>` | CAPE: `http://HOST:8000/apiv2`. Cuckoo 2.x: `http://HOST:8090` |
| `<api-token>` | optional; for CAPE only needed if `token_auth_enabled` is on |
| `<guest>` | VM label from the CAPE config; empty = any |
| `<route>` | `inetsim` (default), `internet`, `tor`, `none`, `drop` or a VPN name. Empty = default from `routing.conf` |
| `<options>` | comma-separated `options`, e.g. `timeout=120,enforce_timeout=1` |

Elements missing from an old config keep their defaults. The other sections (`<core>`, `<logging>`, `<ignore-mime>`, `<ignore-url>`) work as before.

> **Be careful with `internet`.** Mail attachments are mostly malicious. That route lets them reach the real network, hence the `inetsim` default.

## File type detection

Attachments keep their original names, so CAPE sees real extensions. The type is also detected from content (libmagic): Office documents, PDF, HTML and PE (`exe`/`dll`) get their package; diffs/patches are not submitted; everything else is sent without a package (as `exe` in legacy Cuckoo 2.x mode). CAPE has no `php` package, so PHP scripts go without one.

## Checking and logs

Logs go to syslog, program `cuckoomx`, facility `mail`:

```sh
journalctl -t cuckoomx -f        # or: grep cuckoomx /var/log/mail.log
```

Healthy lines: `Submitting file "…" (… package: exe, route: inetsim, flavor: cape) to …/tasks/create/file/` and `Sandbox API file "…" submission succeeded: {"error": false, …}`.

Manual run without Postfix:

```sh
perl cuckoomx.pl -f from@example.com to@example.com < test.eml
```

Note that the filter pipes the message to the `sendmail` from `<sendmailpath>`; for a dry run point it at a stub.

## Troubleshooting

| Log symptom | Cause |
|---|---|
| `404 Not Found` | wrong URL: CAPE needs `…:8000/apiv2` |
| `401`/`403` | token missing or `token_auth_enabled` is off |
| `Sandbox API rejected …` on HTTP 200 | CAPE refused the task (reason printed: API disabled, unknown VM or route, rate limit) |
| `redirected` | `<api-url>` uses `http` instead of `https` or another host; a POST is lost on redirect |
| analysis runs but the guest has no network | empty `<route>` while `routing.conf` says `none`; or `inetsim` not set up / `cape-rooter` not running |

## Test status

Tested locally: a message with an `exe` and a `pdf` attachment and a link in the text was processed, three requests reached a mock server imitating the CAPE API with the right URLs, `Token` header and `package`/`machine`/`route`/`options` fields, and the message was delivered onwards. The full cycle against a real CAPE and Postfix has **not** been run yet; verify it on first install. ZIP/RAR unpacking was not part of this test.
