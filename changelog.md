# changelog


## 1.0.5 _(2026-12-15)_

*  filter: add ZstdFirstBlockSize
`README.md`
`docs/mod_zstd.xml`
`mod_zstd.c`
`mod_zstd.h`
`t/28-first-block.t`
*  filter: add ZstdContextCache
`README.md`
`docs/mod_zstd.xml`
`mod_zstd.c`
`mod_zstd.h`
`t/07-body.t`
`t/26-context-cache.t`
`t/27-mpm.t`
`t/lib/ZstdTest.pm`
*  docs: keep the README to configuration and usage
`README.md`
*  t: run the suite under every MPM
`t/00-basic.t`
`t/04-stream.t`
`t/08-memory.t`
`t/11-window.t`
`t/12-pledge.t`
`t/21-dcz.t`
`t/27-mpm.t`
`t/lib/ZstdTest.pm`
*  t: wait for the startup line once the port opens
`t/00-basic.t`
`t/lib/ZstdTest.pm`
*  t: read the versions from the build under test
`t/05-config.t`
`t/14-target-cblock-size.t`
`t/15-libzstd-version.t`
`t/21-dcz.t`
`t/lib/ZstdTest.pm`


## 1.0.4 _(2026-12-03)_

*  docs: document every directive and dcz
`README.md`
`docs/mod_zstd.xml`
`t/25-readme.t`
`t/lib/ZstdTest.pm`
*  mod_zstd: keep dcz dictionaries across restarts
`mod_zstd.c`
`mod_zstd.h`
`t/24-dcz-restart.t`
`t/lib/ZstdTest.pm`
*  filter: offer the dcz dictionary in a Link header
`mod_zstd.c`
`mod_zstd.h`
`t/22-dcz-offer.t`
*  filter: compress with dcz for clients that hold the dictionary
`mod_zstd.c`
`mod_zstd.h`
`t/21-dcz.t`
`t/lib/ZstdTest.pm`
*  mod_zstd: serve a .br copy of the dcz dictionary
`mod_zstd.c`
`mod_zstd.h`
`t/20-dcz-br.t`
*  mod_zstd: serve a dcz dictionary file
`mod_zstd.c`
`mod_zstd.h`
`t/18-dcz-dictionary.t`
`t/19-dcz-file.t`
`t/lib/ZstdTest.pm`
*  mod_zstd: merge server settings into virtual hosts
`mod_zstd.c`
`mod_zstd.h`
`t/23-vhost-merge.t`
*  mod_zstd: add ZstdStatic
`mod_zstd.c`
`mod_zstd.h`
`t/17-static.t`
*  filter: replace a CGI's identity coding and drop its Content-MD5
`mod_zstd.c`
`t/16-cgi-headers.t`
*  mod_zstd: refuse a libzstd of another minor version
`mod_zstd.c`
`t/15-libzstd-version.t`
*  filter: add ZstdTargetCBlockSize
`mod_zstd.c`
`mod_zstd.h`
`t/14-target-cblock-size.t`
*  filter: add ZstdMinLength
`mod_zstd.c`
`mod_zstd.h`
`t/13-min-length.t`
*  filter: pledge Content-Length as the source size
`mod_zstd.c`
`mod_zstd.h`
`t/12-pledge.t`
*  filter: give levels 20 to 22 level 19's window and tables
`mod_zstd.c`
`mod_zstd.h`
`t/11-window.t`
*  filter: let a higher q for br or gzip win over zstd
`mod_zstd.c`
`mod_zstd.h`
`t/10-q-preference.t`
*  filter: parse Accept-Encoding as RFC 9110 defines it
`mod_zstd.c`
`mod_zstd.h`
`t/09-accept-encoding.t`
*  filter: stream into one output buffer
`mod_zstd.c`
`mod_zstd.h`
`t/07-body.t`
`t/08-memory.t`
*  filter: no SIGFPE for empty bodies, no notes for failed responses
`mod_zstd.c`
`mod_zstd.h`
`t/06-counters.t`
*  mod_zstd: reject a ZstdCompressionLevel that is not an integer
`mod_zstd.c`
`t/05-config.t`
*  t: add a test suite
`t/00-basic.t`
`t/01-etag.t`
`t/02-skip.t`
`t/03-notes.t`
`t/04-stream.t`
`t/05-config.t`
`t/lib/ZstdTest.pm`
*  mod_zstd: build without -Wall -Wextra warnings
`mod_zstd.c`


## 1.0.3 _(2025-07-02)_

*  1.0.3
`bininfo.csv`
*  fix https://github.com/nono303/mod_zstd/issues/13#issuecomment-3027911292
`mod_zstd.c`
`mod_zstd.h`
*  Update mod_zstd.xml
`docs/mod_zstd.xml`
*  Add xml doc
`docs/mod_zstd.xml`
*  Correct line length to 80 characters
`mod_zstd.c`
*  remove unused ZSTD_CCtx_getParameter
`mod_zstd.c`
*  merge functions flush() & process_chunk() > process_bucket()
`mod_zstd.c`


## 1.0.2 _(2025-02-28)_

*  1.0.2
`bininfo.csv`
`changelog.md`
`mod_zstd.h`
*  add bininfo, changelog & benchmark
`README.md`
*  improve ap_log debug
`mod_zstd.c`
*  fix random crash on filter notes
`mod_zstd.c`


## 1.0.1 _(2025-02-27)_

*  1.0.1
`README.md`
`bininfo.csv`
`changelog.md`
`mod_zstd.h`
*  1.0.1
`README.md`
`changelog.md`
`mod_zstd.h`
*  add the apache2 License file https://github.com/nono303/mod_zstd/issues/2
`LICENSE`
*  fix log verbosity
`README.md`
`mod_zstd.c`
*  Add module signature
`mod_zstd.c`
*  Update README.md
*  add bininfo.csv
*  Update README.md




