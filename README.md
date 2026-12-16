# mod_zstd

mod_zstd is a **Zstandard** compression module for Apache HTTPD Server.

- Based on [mod_brotli](https://raw.githubusercontent.com/apache/httpd/eac9bcb41a409a7eeae4f4d3890b063bf114aca0/modules/filters/mod_brotli.c)
- Inspired by [mod_zstd](https://github.com/foglede/mod_zstd) by @foglede

## Require

* [zstd](https://github.com/facebook/zstd)

mod_zstd uses parts of the libzstd API that may change between minor versions. Before httpd reads any other directive, mod_zstd compares the loaded libzstd with the zstd.h it was built with. Another major or minor version stops httpd with "AH30321: mod_zstd was built with libzstd 1.5.7 and cannot use the loaded libzstd 1.6.0, rebuild the module". Another patch release passes, so a distribution's security update does not stop httpd. A static build always passes.

## Releases

Windows MSVC binaries are provided in [releases](https://github.com/nono303/mod_zstd/releases), with **zstd dll** _(shared linking)_

> Available for **x64** - vs16 _(14.29)_& **vs17** _(14.44)_ - **AVX / AVX2**  or **SSE2** _(see [bininfo.csv](./bininfo.csv))_
  - _Check your [cpu supported instructions](https://raw.githubusercontent.com/nono303/PHP-memcache-dll/master/avx.png) with [CPU-Z](https://www.cpuid.com/softwares/cpu-z.html)_  

## [Changelog](./changelog.md)

## Configuration

`httpd.conf`:

```apache
# Load module
## startuplog, ex: [AH30307: mod_zstd cl:11, wk:16 (v1.0.0, zstd 1.5.7)]
## /server-info, ex: Server Version: Apache/2.4.63 (Win64) OpenSSL/3.4.1 mod_fcgid/2.3.10.4 mod_zstd/1.0.0 
LoadModule zstd_module modules/mod_zstd.so

<IfModule zstd_module>

  # Compression
  ## ZstdCompressionLevel: -131072 to 22 with libzstd 1.5 (default: 15)
  ## 20 to 22 keep level 19's 8 MiB window, which browsers accept
  ZstdCompressionLevel 10

  # Specifies how to change the ETag header when the response is compressed
  ## ZstdAlterETag: AddSuffix, NoChange, Remove (default: AddSuffix)
  ZstdAlterETag AddSuffix
  
  # Filter
  FilterDeclare COMPRESS_ZSTD CONTENT_SET
  ## by default, compress all Content_Type but it can be more specific.ex .
  ## FilterProvider COMPRESS_ZSTD ZSTD_COMPRESS "%{Content_Type} =~ m#^text/xml\b#"
  FilterProvider COMPRESS_ZSTD ZSTD_COMPRESS "%{Content_Type}=~ /.*/"
  ## Without FilterChain, mod_filter runs no filter
  FilterChain COMPRESS_ZSTD
  ## Set to 1 for debug
  FilterTrace COMPRESS_ZSTD 0
  
  # Exclude
  ## Now we exclude by extension what will not be compressed 
  ## If you have other encoding filter, you may add 'no-brotli no-deflate'
  SetEnvIfNoCase Request_URI \.(?:gif|jpe?g|png|tar|zip|rar|gzip|gz|avi|mpeg|mpg|mov|mp3|mp4|exe|asf|ts|wmv|wma|qt|aiff|aif|aifc|mpga|mp2|ogg|tiff|m4a|aac|pdf|swf)$ no-zstd dont-vary

  # Make sure proxies don't deliver the wrong content
  ## https://stackoverflow.com/questions/970798/what-does-this-configuration-in-apache-mean
  Header append Vary User-Agent env=!dont-vary

  # Filter note
  ZstdFilterNote Input  zstd_in
  ZstdFilterNote Output zstd_out
  ZstdFilterNote Ratio  zstd_ratio

  LogFormat '"%r" %{zstd_out}n/%{zstd_in}n (%{zstd_ratio}n)' zstd
  CustomLog logs/access_log zstd
</IfModule>
```

### Next to mod_deflate and mod_brotli

mod_zstd reads every Accept-Encoding line of a request and its q values, as RFC 9110, section 12.5.3 defines them. It compresses when the client gives zstd a q above 0 and gives none of br, gzip and x-gzip a higher q. A tie goes to zstd. `zstd;q=0` refuses zstd, and so does a malformed element such as `zstd;q=abc`. mod_zstd ignores `*`. `Accept-Encoding: *` gets an uncompressed response, and `zstd;q=0.5, *;q=1` gets zstd, although `*` gives br and gzip the higher q there.

When br or gzip has the higher q, mod_zstd leaves the response uncompressed for the next filter. mod_brotli or mod_deflate can then answer with br or gzip, but only if they come after mod_zstd in the filter chain. Without them the response goes out uncompressed. Neither of them compares q values with zstd's. Placed before mod_zstd, mod_deflate takes `gzip, zstd` and even `zstd;q=1, gzip;q=0.5`, and mod_brotli does the same with br. So name ZSTD_COMPRESS first:

```apache
LoadModule deflate_module modules/mod_deflate.so
LoadModule brotli_module modules/mod_brotli.so

AddOutputFilterByType ZSTD_COMPRESS;BROTLI_COMPRESS;DEFLATE text/html text/plain text/css text/javascript application/javascript application/json
```

With this line `br, zstd` and `gzip, zstd` get zstd, `br;q=1, zstd;q=0.5` gets br, and `gzip;q=1, zstd;q=0.5` gets gzip. One AddOutputFilterByType line per filter gives the same order when the ZSTD_COMPRESS line comes first, and so does a FilterChain that names the zstd filter first.

### What mod_zstd compresses

mod_zstd compresses a response when all of these hold:

- It answers the client's own request, not a subrequest such as an SSI include.
- Its status is not 204, and it has no Content-Range.
- The `no-zstd` environment variable is not set.
- It has no Content-Encoding yet, or only identity, as a CGI script may send. mod_zstd replaces an identity coding.
- It is at least [ZstdMinLength](#zstdminlength) long, when it has a Content-Length.
- The client accepts zstd as described above.

A compressed response loses Content-Length, Content-MD5 and Accept-Ranges, and [ZstdAlterETag](#zstdalteretag) decides its ETag. A Range request gets the whole compressed body with status 200, because a range of compressed bytes would change with the level and the libzstd version under the same ETag. A HEAD response gets the Content-Encoding, Vary and ETag of the GET, and no Content-Length. When libzstd cannot set up a response's compression, mod_zstd logs why and sends the response uncompressed. A response that passes every check but the last carries `Vary: Accept-Encoding`, whether this client gets zstd or not, so a shared cache never hands a zstd body to a client without zstd. A response below ZstdMinLength gets no Vary from mod_zstd, because it never varies.

mod_zstd hands the response's Content-Length to libzstd. libzstd then sizes its window and tables for the body and writes the size into the frame header. A body that turns out shorter or longer than its Content-Length fails the response, and the error log shows "AH30317: Response body is shorter than its Content-Length of 100000". If part of the response has gone out, the client sees it end early. Over HTTP/1.1 httpd closes the connection without the final chunk, and over HTTP/2 it resets the stream. If nothing has gone out yet, for example because a CGI script wrote its whole body at once and the body is too long, the client gets a complete 502 error page instead. mod_cache stores neither.

So a handler or an application that sends a wrong Content-Length, such as a script that sets the header itself, now gets failed responses. Releases up to 1.0.3 dropped the header and sent such a body whole, as mod_deflate does. The same goes for a filter that runs before mod_zstd and changes the body but keeps Content-Length. httpd's own filters remove it.

zstd responses use one libzstd worker thread per CPU. The startup line gives the number as `wk:`.

Levels 20 to 22 search harder than level 19 but keep its window of 8 MiB and its table sizes, because Chrome and Firefox refuse windows larger than 8 MiB.

### mod_filter, 304 responses and FilterProtocol

AddOutputFilterByType and FilterProvider both go through mod_filter, and mod_filter passes only responses with status 200 to its filters. A 304 therefore never reaches mod_zstd. It goes out with the file's plain ETag where the 200 had the `-zstd` one, and without Vary. mod_deflate's 304s look the same. The `filter-errordocs` environment variable, set for example with `SetEnv filter-errordocs 1`, makes mod_filter pass every status. The 304 then gets the `-zstd` ETag and `Vary: Accept-Encoding` like the 200. Error responses go through the chain as well: ErrorDocument pages and responses that a CGI script sends with an error status get compressed too. `SetOutputFilter ZSTD_COMPRESS` does not use mod_filter, and mod_zstd sees 304s without it.

httpd never answers If-None-Match with a `-zstd` ETag with a 304. This is [httpd bug 45023](https://bz.apache.org/bugzilla/show_bug.cgi?id=45023), and mod_deflate's `-gzip` ETags have the same problem.

mod_zstd needs no FilterProtocol line. It removes Content-Length and Content-MD5 and changes the ETag itself. `FilterProtocol COMPRESS_ZSTD ZSTD_COMPRESS change=yes` makes mod_filter remove ETag, Content-Length and Content-MD5 from every response the provider matches, before mod_zstd sees it, whether the client accepts zstd or not. Those responses then have no ETag, and ZstdMinLength never applies, because it reads Content-Length. `byteranges=no` in that line adds `Accept-Ranges: none` only to a response mod_zstd leaves uncompressed. A compressed response carries no Accept-Ranges header. Range requests for uncompressed responses and for ZstdStatic's .zst files still get 206.

### Virtual hosts

A virtual host takes ZstdCompressionLevel, ZstdAlterETag, each ZstdFilterNote note, ZstdDczDictionary and ZstdDczDictionaryURI from the main server unless it sets them itself. A value the host sets wins, even one equal to the default. Releases up to 1.0.3 gave a virtual host with any mod_zstd directive in it, even ZstdMinLength in one of its `<Directory>` sections, the defaults for all of these.

## Directives

### ZstdCompressionLevel

- Syntax: `ZstdCompressionLevel level`
- Default: `ZstdCompressionLevel 15`
- Context: server config, virtual host

Sets the level for zstd and dcz responses. The range comes from libzstd and is -131072 to 22 with libzstd 1.5. `apachectl -t` refuses a level outside it and anything that is not an integer, such as `3x`. Negative levels are faster than level 1 and compress less, and 0 means libzstd's default, level 3. Levels 20 to 22 get level 19's window and table sizes.

### ZstdAlterETag

- Syntax: `ZstdAlterETag AddSuffix|NoChange|Remove`
- Default: `ZstdAlterETag AddSuffix`
- Context: server config, virtual host

Sets what happens to the ETag of a compressed response. AddSuffix appends `-zstd`, or `-dcz` for a dcz response, inside the quotes, so `"4e20-62a99ba0c6000"` becomes `"4e20-62a99ba0c6000-zstd"`. NoChange keeps the ETag, which then names two different bodies. Remove drops it.

### ZstdFilterNote

- Syntax: `ZstdFilterNote [Input|Output|Ratio] name`
- Default: none
- Context: server config, virtual host

Stores a value in a request note, which the access log can show with `%{name}n`. Input is the size of the body before compression and Output the size sent, dcz header included. Ratio is Output as a whole-number percentage of Input, or `-` for an empty body. With one argument the directive sets the Ratio note. A response that mod_zstd did not compress, a HEAD response among them, or whose compression failed, sets no note, and the log shows `-`.

### ZstdMinLength

- Syntax: `ZstdMinLength bytes`
- Default: `ZstdMinLength 0`
- Context: server config, virtual host, directory

Leaves a response uncompressed when its Content-Length is below this many bytes. A response without Content-Length is compressed whatever its size. httpd 2.4.59 and later drop the Content-Length of CGI and FastCGI responses unless the `ap_trust_cgilike_cl` environment variable is set, so those count as having none. 0 compresses every size.

### ZstdTargetCBlockSize

- Syntax: `ZstdTargetCBlockSize bytes`
- Default: `ZstdTargetCBlockSize 0`
- Context: server config, virtual host, directory

Makes libzstd cut its output into blocks of about this size. A client decodes a block only once all of it has arrived, and a zstd block can hold up to 128 KiB. Smaller blocks let a browser start on the top of a page sooner.

0 leaves the block size to libzstd and loads with any libzstd. Any other value needs a mod_zstd built against libzstd 1.5.6 or newer, and it must lie within the range that the loaded libzstd reports, 1340 to 131072 with libzstd 1.5.7. Otherwise the configuration does not load.

### ZstdFirstBlockSize

- Syntax: `ZstdFirstBlockSize bytes`
- Default: `ZstdFirstBlockSize 0`
- Context: server config, virtual host, directory

Ends the first zstd block after this many bytes of the body and sends that block to the client before mod_zstd compresses the rest. A client decodes a block only once all of it has arrived, and a zstd block can hold up to 128 KiB. With 4096, a browser can read the head of a large page, and start loading its CSS and scripts, while the server still compresses the rest.

The block ends only when more of the body follows, so a body of this size or smaller gets the same output as with 0. The directive applies to zstd and dcz responses, with or without Content-Length, and not to the files ZstdStatic sends. Unlike ZstdTargetCBlockSize, it sets the size of the first block only and works with any libzstd.

0 turns it off. Other values go from 1 to 131072, and `apachectl -t` refuses anything else. It helps most on large pages at high levels, where compressing the body takes longest. The extra block adds 5 to 86 bytes to an HTML page of 30 to 50 KB. A response that gets the extra block goes out without a Content-Length.

### ZstdContextCache

- Syntax: `ZstdContextCache contexts`
- Default: `ZstdContextCache 0`
- Context: server config

Keeps up to this many compression contexts in each child process after their responses, and gives them to later responses that have no Content-Length. The number takes digits only. 0 keeps no context. `apachectl -t` refuses the directive inside `<VirtualHost>`.

Without a Content-Length, libzstd sizes a context's tables for the level rather than the body, and a new context has to fault them in for every response. CPU time per request for a 40 KB page:

| level | new context | kept context |
| --- | --- | --- |
| 3 | 2.8 to 3.1 ms | 0.67 to 0.74 ms |
| 15 | 45 to 48 ms | 4.3 to 5.2 ms |
| 19 | 67 to 70 ms | 20 to 23 ms |

A response with a Content-Length always gets a new context and frees it, as it does without the directive. Its context is sized for the body already, so reusing it saves nothing measurable.

A kept context holds its tables and its worker threads, one thread per CPU as `wk:` in the startup line. The threads sit idle until a later response uses the context. With 32 worker threads, each kept context costs the child this much:

| level | resident memory | idle threads | address space |
| --- | --- | --- | --- |
| 3 | none | 32 | 546 MiB |
| 15 | 64 MiB | 32 | 897 MiB |
| 19 | 80 MiB | 32 | 1490 MiB |

The threads' stacks take 256 MiB of that address space, 8 MiB each.

Each child process keeps its own contexts, so a server can hold this many idle contexts per child process, on top of the contexts in use. A child frees its idle contexts when it exits, as at a graceful restart.

`LogLevel zstd:trace1` logs a line each time the cache reuses, keeps or frees a context. The line gives the context's size as `ZSTD_sizeof_CCtx` reports it and the number of contexts idle after it. That size counts what libzstd allocated, not resident memory. A response with a Content-Length never touches the cache and gets no line.

### ZstdStatic

- Syntax: `ZstdStatic Off|On|Always`
- Default: `ZstdStatic Off`
- Context: server config, virtual host, directory, .htaccess
- Override: FileInfo

Sends a precompressed FILE.zst for a request that maps to FILE. On sends it to clients that accept zstd under the rules in [Next to mod_deflate and mod_brotli](#next-to-mod_deflate-and-mod_brotli). Always sends it to every client. See [Precompressed files](#precompressed-files).

### ZstdDczDictionary

- Syntax: `ZstdDczDictionary file`
- Default: none
- Context: server config, virtual host

Sets the dictionary file for dcz. Its name must hold the file's SHA-256. A relative path starts at ServerRoot. A virtual host without this directive takes the main server's file. Without any, there is no dcz. See [Dictionary compression (dcz)](#dictionary-compression-dcz).

### ZstdDczDictionaryURI

- Syntax: `ZstdDczDictionaryURI path`
- Default: `ZstdDczDictionaryURI /zstd-dcz-dictionary`
- Context: server config, virtual host

Sets the path at which a server serves its dictionary. The path must start with `/`, cannot be `/` alone, and may hold only letters, digits, `/` and the characters `-._~!$&'()*+,;=:@`. It must also be normalized, with no `//`, `/./` or `/../`, and no `/.` or `/..` at the end. A virtual host without this directive takes the main server's path.

### ZstdDcz

- Syntax: `ZstdDcz On|Off`
- Default: `ZstdDcz On`
- Context: server config, virtual host, directory

Turns dcz on or off where a server has a ZstdDczDictionary. Off in the server config or a virtual host, outside any section, stops that server from serving the dictionary, and mod_zstd builds no CDict for it. With Off in every server that names a file, mod_zstd checks the file but never reads it. Off in a `<Directory>`, `<Location>` or `<Files>` section stops dcz and the offer there, while the server still serves the dictionary. On in a section of a server that does not serve the dictionary does nothing.

### ZstdDczOffer

- Syntax: `ZstdDczOffer On|Off`
- Default: `ZstdDczOffer On`
- Context: server config, virtual host, directory

Turns off the Link header that offers the dictionary. Off keeps serving the dictionary and compressing with it for clients that already hold it. It matters only where dcz applies.

## Precompressed files

`ZstdStatic On` sends FILE.zst for a request that maps to FILE, when the client accepts zstd. Make the .zst with the zstd CLI:

```sh
zstd -19 -k style.css
```

```apache
<Location "/assets/">
  ZstdStatic On
</Location>
```

The response has FILE's Content-Type and `Content-Encoding: zstd`. Content-Length, Last-Modified and the ETag come from the .zst, and ranges and conditional requests apply to its bytes. In On mode the response for FILE carries `Vary: Accept-Encoding` whenever the .zst exists and passes its checks, whether this client gets it or not, and so does an error response such as the 404 for a missing FILE. `ZstdStatic Always` sends the .zst to every client and adds no Vary.

ZstdStatic acts only on GET and HEAD requests that httpd's default handler would serve, after mod_rewrite, mod_dir and MultiViews have picked the file. A directory index gets its index file's .zst, and a CGI script or any other handler still runs. FILE need not exist. Without it a zstd client gets the .zst and other clients get 404. Subrequests, such as SSI includes, never get a .zst, and neither does a FILE that already has a Content-Encoding, for example from AddEncoding. FILE's per-directory settings apply to the response, and Header, ForceType, Require or authentication in a `<Files "*.zst">` section do not.

FILE's access checks, which httpd has run for the request, cover the .zst. So this section stops direct downloads of the .zst files, while ZstdStatic still sends them for FILE:

```apache
<Files "*.zst">
  Require all denied
</Files>
```

The .zst must be a readable regular file. A symlink counts where FILE's Options would let httpd follow it in a request for the .zst. FollowSymLinks follows any symlink, and SymLinksIfOwnerMatch, even next to FollowSymLinks, only one whose target has the symlink's owner. Otherwise FILE goes out, and mod_zstd says why only at LogLevel debug. mod_zstd takes FollowSymLinks and SymLinksIfOwnerMatch from FILE's merged per-directory config, so an Options line in `<Files>`, `<Location>`, `<DirectoryMatch>`, `<Directory ~>` or `<If>` counts for a .zst symlink, while core ignores those sections for symlinks.

The zstd CLI gives the .zst the modification time of FILE. With `FileETag MTime` alone, FILE and FILE.zst then have the same ETag, and a cache that revalidates its zstd copy for a client without zstd gets a 304 and hands that client zstd. The default, `FileETag MTime Size`, keeps the two apart.

INCLUDES, SUBSTITUTE and mod_sed do not check Content-Encoding. Where one of them applies to FILE, by type or by extension, it runs on the compressed bytes of the .zst. mod_sed adds a newline to the end of every .zst, and no client can decode the result. INCLUDES and SUBSTITUTE change the bytes wherever their pattern appears, which breaks the .zst. zstd stores short or incompressible text as it is, so the SSI tag or the pattern of a short page sits in its .zst unchanged. INCLUDES also removes ETag and Last-Modified. Leave ZstdStatic off where these filters run. The ZSTD_COMPRESS filter runs after them and compresses their output, so it has no such problem.

The ZSTD_COMPRESS filter and mod_deflate leave the .zst alone. A .zst also wins over dcz, because a dcz client accepts zstd too.

## Dictionary compression (dcz)

dcz, the Compression Dictionary Transport of RFC 9842, lets a browser fetch a dictionary from a site once and then receive later responses compressed against it. The dictionary is a file you make from your own site. A response that shares much of its text with the file, such as a page built from the same template, comes out smaller than with plain zstd. Browsers send dcz only over HTTPS and only once they hold a dictionary from the site, so the first page a browser loads from a site never benefits.

ZstdDcz is on by default, but nothing happens until a server has a dictionary file. With this configuration every server serves the file that `conf/dcz/current.dict` under ServerRoot points to, offers it, and uses it for every response mod_zstd compresses:

```apache
<IfModule zstd_module>
  AddOutputFilterByType ZSTD_COMPRESS text/html text/plain text/css text/javascript application/javascript application/json
  ZstdDczDictionary conf/dcz/current.dict
</IfModule>
```

### Shared caches and CDNs

A shared cache in front of httpd must key on Available-Dictionary, or dcz must be off behind it. A CDN or caching proxy that keys only on Accept-Encoding can store a dcz response and give it to a client that does not hold the dictionary. That client cannot decode it. Check your CDN, or set `ZstdDcz Off` on the servers behind it.

A cache that does key on it keeps one copy of each response that dcz applies to per Available-Dictionary value: one without a dictionary, one for the current dictionary, and for a while one for the old dictionary after a change. That takes more storage and lowers the hit rate.

### How it works

1. Every server with a dictionary file answers requests for ZstdDczDictionaryURI, `/zstd-dcz-dictionary` by default, with it. See [The dictionary URI](#the-dictionary-uri).
2. Where dcz applies, every response with status 200 that passes through ZSTD_COMPRESS carries an offer such as `Link: </zstd-dcz-dictionary?h=5b1f0c2e9a7d4e83>; rel="compression-dictionary"`. The offer does not depend on compression, so identity responses, responses below ZstdMinLength, HEAD responses and ZstdStatic's .zst files carry it too. It reads no request header and needs nothing in Vary. The `h` parameter is the start of the dictionary's SHA-256, so a new dictionary gets a new URL that no HTTP cache holds. A Link header from the application stays as it is.
3. The browser fetches the dictionary and keeps it for as long as its Cache-Control header allows, one year. `Use-As-Dictionary: match="/*"` makes it apply to every path on the site. There is one dictionary per server, and no dictionaries per path.
4. From then on the browser adds dcz to Accept-Encoding and sends the dictionary's SHA-256 in Available-Dictionary.
5. mod_zstd answers with `Content-Encoding: dcz` when all of these hold:
   * The response passes the checks in [What mod_zstd compresses](#what-mod_zstd-compresses), apart from the client's q for zstd.
   * Accept-Encoding gives dcz a q above 0, and not below zstd's q. The q values of br and gzip do not count.
   * There is exactly one Available-Dictionary field, and it holds the dictionary's SHA-256 as `:`, 44 base64 characters and `:`.
   * The request passes the cross-origin check of RFC 9842, section 9.3.3. It does when it is same-origin, a navigation, or a CORS request whose Origin the response allows with Access-Control-Allow-Origin, `*` or that origin. A request that lacks Sec-Fetch-Site or Sec-Fetch-Mode passes.
   * None of Sec-Fetch-Site, Sec-Fetch-Mode and Origin appears twice. httpd joins repeated header lines with commas, so a value with a comma counts as two.

   Otherwise the response gets zstd, or no compression, as usual.

A dcz body is a 40-byte header, which holds the dictionary's SHA-256, followed by a zstd frame made with the dictionary at the server's level. The frame carries a zstd checksum. Content-Length, the length check, ZstdTargetCBlockSize and the notes work as for zstd, the Output note counts the header, and ZstdAlterETag appends `-dcz`. dcz frames use no worker threads. With workers only the first job of a frame would use the dictionary and the server's level.

Where dcz applies, Vary names Accept-Encoding and Available-Dictionary on zstd, dcz and identity responses alike. A server without a dictionary, a section with `ZstdDcz Off` and a .zst from ZstdStatic get `Vary: Accept-Encoding` alone. Vary does not name Sec-Fetch-Site, Sec-Fetch-Mode or Origin. `Vary: Origin` on every page would split shared caches per referring site.

mod_zstd reads Access-Control-Allow-Origin as the handler, a CGI script or a proxied server set it. mod_headers adds its headers after mod_zstd has decided, so with `Header set` or `Header always set` a cross-site CORS request gets zstd, not dcz. Add `early`. It takes effect only in the server config and in virtual hosts, outside any section:

```apache
Header set Access-Control-Allow-Origin "*" early
```

### The dictionary file

Good material is the text your responses repeat: the page template, menus, shared CSS and JavaScript, or the previous release of a large script that changes a little with each release. Anyone can fetch the dictionary at its URI. Build it only from public content, never from pages that carry user data.

A dictionary from `zstd --train` works. mod_zstd loads every dictionary as raw content, so the header and entropy tables at the start of a trained file are plain bytes to it, and the training samples behind them find the matches. Use the file as it is and name it by its SHA-256 like any other.

mod_zstd has no SHA-256 code, so it takes the file's hash from its name. The name must contain exactly one run of 64 hex digits, the file's SHA-256, in upper, lower or mixed case. Only the last part of the path counts, and a run longer than 64 digits does not count. When the configured name has no such run, mod_zstd follows symlinks, takes the run from the target's name and reads the target. So you can point ZstdDczDictionary at a symlink and swap dictionaries by changing the symlink and restarting httpd gracefully. On Windows mod_zstd does not follow symlinks. There the configured name must hold the hash, and a swap means editing ZstdDczDictionary.

`apachectl -t` fails for a name with no run or more than one. It cannot tell whether the run is the right hash. If it is wrong, browsers send the real hash, which never matches the name, so they only ever get plain zstd.

To put a new `site.dict` in place on a running server:

```sh
d=/usr/local/apache2/conf/dcz
h=$(sha256sum "$d/site.dict" | cut -d' ' -f1)
mv "$d/site.dict" "$d/site-$h.dict"
brotli -q 11 -w 24 -k "$d/site-$h.dict"
ln -sfn "site-$h.dict" "$d/current.dict"
apachectl -t && apachectl -k graceful
```

The brotli line is optional. It writes `site-<hash>.dict.br`, which mod_zstd serves to clients that accept br. mod_zstd looks for it next to the file whose name holds the hash, the symlink's target, and not next to the symlink. With no .br file there is no br copy and no message. A .br file that is empty, larger than 100 MiB or not a regular file fails `apachectl -t`. mod_zstd does not decode it or check what it holds. It does not make a br copy itself either, because brotli at that quality is too slow for a restart.

This loop reports every dictionary whose name does not contain its own SHA-256, and every .br file that does not decode to its dictionary:

```sh
d=/usr/local/apache2/conf/dcz
for f in "$d"/*.dict; do
    r=$(readlink -f "$f")
    h=$(sha256sum "$r" | cut -d' ' -f1)
    case "$(basename "$r" | tr ABCDEF abcdef)" in
        *"$h"*) ;;
        *) echo "$f: the name lacks its SHA-256 $h" ;;
    esac
    if [ -e "$r.br" ] && [ "$(brotli -dc "$r.br" | sha256sum | cut -d' ' -f1)" != "$h" ]; then
        echo "$r.br: does not decode to $r"
    fi
done
```

The file must be a regular file of at most 100 MiB, and not empty. mod_zstd checks the file and its .br when httpd reads the ZstdDczDictionary line, without reading them. So `apachectl -t` reports a bad file as a syntax error at that line, even where `ZstdDcz Off` applies. mod_zstd reads a file only when a server that names it serves dcz. It reads each file once per configuration load and shares it among all servers that name it. It also compresses the file once at level 12 for the zstd copy, which it keeps in memory next to the raw bytes. A file that changes after its check and then fails to read stops the start, restart or `apachectl -t` with AH30343, which gives the config file and line of the ZstdDczDictionary.

At each start and restart httpd logs a line like this one at notice level for each file, with its size, its SHA-256 and the memory of its CDicts:

```
AH30329: ZstdDczDictionary '/usr/local/apache2/conf/dcz/site-<hash>.dict': 1048576 bytes, SHA-256 <hash>, 1 CDicts of 33569344 bytes in total, br copy '/usr/local/apache2/conf/dcz/site-<hash>.dict.br' of 117312 bytes
```

The part from "br copy" on appears only when there is a .br file. After a restart that kept the file, the line ends in "; kept from the previous load: the file and N of M CDicts". `apachectl -t` does not log it.

### The dictionary URI

A server with a dictionary file answers GET and HEAD for ZstdDczDictionaryURI. It needs no file at that path. Each virtual host serves the dictionary at its own name, because the dictionary must come from the same origin as the responses it compresses. Without a file the URI is an ordinary path.

mod_zstd answers this request in its quick handler, before httpd maps the URI to a file and before the access checks. mod_remoteip and other post_read_request hooks have run by then, so the access log shows the client's address. ProxyPass, RewriteRule, Require, authentication, mod_expires, output filters and Header lines without `early` do not apply to the dictionary. A Header line with `early` in the server config or a virtual host does. The Access-Control-Allow-Origin line above adds that header to the dictionary, which does no harm, and `Header always set Cache-Control ... early` gives the dictionary a second Cache-Control header. An early line without `always` that sets Cache-Control is overwritten by the dictionary's own. The dictionary must be public anyway, since Chrome fetches it without credentials. To keep a server from serving anything extra, give it no file or set `ZstdDcz Off` in its server config or virtual host.

Only a client's own request gets the dictionary. An internal redirect to the URI, such as an ErrorDocument, or a subrequest such as an SSI include, goes the normal way. The path must match exactly as the client sent it, because httpd has not decoded or normalized it yet, so `/zstd-dcz-%64ictionary` is an ordinary request. The offer always carries the exact path. The query string does not matter. TRACE follows TraceEnable, and every method other than GET, HEAD and TRACE gets 405.

The response comes in one of three forms, picked from Accept-Encoding:

* the br copy, when there is one and br has a q above 0 and not below zstd's;
* otherwise the zstd copy, when zstd has a q above 0;
* otherwise the raw bytes.

A tie between br and zstd goes to br, the smaller copy. Browsers store the decoded bytes, so the hash is the same whichever form they get.

Every form has Content-Type `application/octet-stream`, `Use-As-Dictionary: match="/*"`, `Cache-Control: public, max-age=31536000` and `Vary: Accept-Encoding`. Neither mod_expires, nor a Header line without `early`, nor an early line without `always` can change Cache-Control there. Each form has its own strong ETag. The raw bytes get the first 16 hex digits of the SHA-256, such as `"5b1f0c2e9a7d4e83"`, and each copy adds `-` and the first 8 hex digits of the MD5 of its bytes. Range requests and If-None-Match work on each form.

### Memory and startup time

mod_zstd builds one prepared dictionary, a CDict, for each file and compression level in use. It builds them in the parent process, and on Unix the children share them. On Windows, mpm_winnt reads the configuration in the parent and again in the child process that serves requests, so each CDict is built and held twice. Their size depends on the level more than on the file. With libzstd 1.5.7:

| dictionary | level 3 | level 15 | level 19 |
| --- | --- | --- | --- |
| 112,640 bytes from `zstd --train` | 1.6 MB | 2.1 MB | 2.1 MB |
| 1 MiB of HTML | 2.1 MB | 33.6 MB | 33.6 MB |
| 8 MiB of text | 2.1 MB | 67.1 MB | 83.9 MB |

Levels 20 to 22 get level 19's sizes. The notice line gives the total for each file.

Each response gets its own compression context on top, which mod_zstd frees when the frame ends, unless [ZstdContextCache](#zstdcontextcache) keeps it. For a body of known length mod_zstd makes libzstd search a CDict larger than 1.125 MiB where it is, and the context is sized for the body. With an 8 MiB dictionary at level 19, a 200 KB body then takes 6 MB instead of 86 MB. libzstd may copy a smaller CDict into the context, which costs up to 1.125 MiB per response. For a body of unknown length the context is as large as plain zstd's at the same level, 94 MB at level 19.

A file larger than the level's window also raises the window of its dcz responses, so that the window reaches as much of the file as RFC 9842 allows. That limit is 1.25 times the file size rounded down to a power of two, at least 8 MiB and at most 128 MiB. Each such response needs more memory than plain zstd at the same level.

`apachectl -t` only reads the file and its .br. A start also makes the zstd copy and builds the CDicts, and requests wait until it is done.

| file | level 3 | level 15 | level 19 |
| --- | --- | --- | --- |
| none | 0.03 s | 0.03 s | 0.03 s |
| 8 MiB | 0.7 s | 4.4 s | 4.6 s |
| 100 MiB | 7.7 s | 42 s | 27 s |

A graceful or SIGHUP restart keeps the file, its copies and its CDicts while the file, its .br and the level stay the same. That holds on Unix only. On Windows the child process that serves requests starts anew at each restart and builds everything again. A changed file, .br or level costs what a start costs. Once the new configuration has loaded, mod_zstd frees every file and CDict it no longer uses and logs each at info level.

### What it saves

A dictionary pays off when what it saves adds up to more than its download, which a browser makes once per site. Divide the size of the download by the average saving per response. The download is the .br file for clients that accept br. For the size of the zstd copy, fetch the dictionary URI with `Accept-Encoding: zstd`. To estimate the saving for one page at the default level 15:

```sh
plain=$(zstd -15 --no-check -c page.html | wc -c)
dcz=$(zstd -15 -c -D site.dict page.html | wc -c)
echo $((plain - dcz - 40))
```

The CDict takes its search settings from the dictionary's size, and every dcz frame uses them, whatever the size of the response. So a dictionary much smaller than the responses can make large responses larger than plain zstd. Run the estimate on your large responses before you use a small dictionary.

## Restarts and upgrades

- After upgrading libzstd, stop and start httpd. httpd loads the new libzstd at a graceful or SIGHUP restart too, and mod_zstd then reads its dictionaries again. It cannot free the CDicts that the old libzstd made, so they stay allocated until httpd stops, and the error log says so with AH30335.
- After upgrading mod_zstd, stop and start httpd as well. A new release reads the dictionaries again and leaves the old one's data allocated until httpd stops.
- Removing every ZstdDczDictionary line frees the dictionaries at the next restart. Removing the LoadModule line leaves them allocated until httpd stops, because no mod_zstd code runs to free them.

## Benchmark

|                          | size     | time _(sec)_ | level |
| ------------------------ | -------- | ------------ | ----- |
| **plain**                |          |              |       |
|                          | 7.48 MiB | 0.326161     |       |
| **zstd** _(workers: 16)_ |          |              |       |
|                          | 1.28 MiB | 1.843991     | 22    |
|                          | 1.47 MiB | 1.077741     | 19    |
|                          | 1.56 MiB | 0.818978     | 16    |
|                          | 1.85 MiB | 0.576764     | 15    |
|                          | 1.85 MiB | 0.651635     | 11    |
|                          | 2.13 MiB | 0.351167     | 5     |
|                          | 2.11 MiB | 0.307403     | 0     |
| **br** _(window: 24)_    |          |              |       |
|                          | 1.08 MiB | 7.500807     | 11    |
|                          | 1.70 MiB | 1.111671     | 9     |
|                          | 1.74 MiB | 0.635557     | 7     |
|                          | 1.81 MiB | 0.433002     | 5     |
|                          | 2.58 MiB | 0.291109     | 0     |
