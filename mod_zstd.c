/* Licensed to the Apache Software Foundation (ASF) under one or more
 * contributor license agreements.  See the NOTICE file distributed with
 * this work for additional information regarding copyright ownership.
 * The ASF licenses this file to You under the Apache License, Version 2.0
 * (the "License"); you may not use this file except in compliance with
 * the License.  You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "httpd.h"
#include "http_core.h"
#include "http_log.h"
#include "http_protocol.h"
#include "http_request.h"
#include "apr_base64.h"
#include "apr_lib.h"
#include "apr_strings.h"
#include "apr_thread_mutex.h"
#include "util_md5.h"

#define ZSTD_STATIC_LINKING_ONLY
#include <zstd.h>
#include "mod_zstd.h"

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>
#endif

module AP_MODULE_DECLARE_DATA zstd_module;

static zstd_ctx_cache_t *ctx_cache;

static void *create_server_config(apr_pool_t *p, server_rec *s) {

    zstd_server_config_t *conf = apr_pcalloc(p, sizeof(*conf));

    (void)s;

    conf->compression_level = ZSTD_DEFAULT_COMPRESSION_LEVEL;
    conf->etag_mode = ETAG_MODE_ADDSUFFIX;

    #ifdef _WIN32
    #ifndef _SC_NPROCESSORS_ONLN
        SYSTEM_INFO info;
        GetSystemInfo(&info);
    #define sysconf(a) info.dwNumberOfProcessors
    #define _SC_NPROCESSORS_ONLN
    #endif
    #endif
    #ifdef _SC_NPROCESSORS_ONLN
        conf->workers = sysconf(_SC_NPROCESSORS_ONLN);
    #else
        /*
         * https://facebook.github.io/zstd/zstd_manual.html#Chapter5
         * Default value is `0`, 
         * aka "single-threaded mode" : no worker is spawned
         */
        conf->workers = 0;
    #endif

    return conf;
}

static void *merge_server_config(apr_pool_t *p, void *basev, void *addv) {

    zstd_server_config_t *base = basev;
    zstd_server_config_t *conf = apr_pmemdup(p, addv, sizeof(*conf));

    if (!conf->compression_level_set) {
        conf->compression_level = base->compression_level;
        conf->compression_level_set = base->compression_level_set;
    }
    if (!conf->etag_mode_set) {
        conf->etag_mode = base->etag_mode;
        conf->etag_mode_set = base->etag_mode_set;
    }
    if (!conf->note_ratio_name) {
        conf->note_ratio_name = base->note_ratio_name;
    }
    if (!conf->note_input_name) {
        conf->note_input_name = base->note_input_name;
    }
    if (!conf->note_output_name) {
        conf->note_output_name = base->note_output_name;
    }
    if (!conf->dcz_dict) {
        conf->dcz_dict = base->dcz_dict;
        conf->dcz_directive = base->dcz_directive;
    }
    if (!conf->dcz_uri) {
        conf->dcz_uri = base->dcz_uri;
    }
    return conf;
}

static void *create_dir_config(apr_pool_t *p, char *dir) {

    zstd_dir_config_t *dconf = apr_pcalloc(p, sizeof(*dconf));

    (void)dir;

    dconf->min_length = -1;
    dconf->target_cblock_size = -1;
    dconf->first_block_size = -1;
    dconf->static_mode = -1;
    dconf->dcz = -1;
    dconf->dcz_offer = -1;
    return dconf;
}

static void *merge_dir_config(apr_pool_t *p, void *basev, void *addv) {

    zstd_dir_config_t *base = basev;
    zstd_dir_config_t *add = addv;
    zstd_dir_config_t *dconf = apr_pcalloc(p, sizeof(*dconf));

    dconf->min_length = add->min_length >= 0 ? add->min_length
                                             : base->min_length;
    dconf->target_cblock_size = add->target_cblock_size >= 0
                                ? add->target_cblock_size
                                : base->target_cblock_size;
    dconf->first_block_size = add->first_block_size >= 0
                              ? add->first_block_size
                              : base->first_block_size;
    dconf->static_mode = add->static_mode >= 0 ? add->static_mode
                                               : base->static_mode;
    dconf->dcz = add->dcz >= 0 ? add->dcz : base->dcz;
    dconf->dcz_offer = add->dcz_offer >= 0 ? add->dcz_offer
                                           : base->dcz_offer;
    return dconf;
}

static const char *set_min_length(cmd_parms *cmd, void *dconfv,
                                  const char *arg) {

    zstd_dir_config_t *dconf = dconfv;
    apr_off_t val;
    char *end;

    if (apr_strtoff(&val, arg, &end, 10) != APR_SUCCESS || end == arg
        || *end != '\0' || val < 0) {
        return apr_psprintf(cmd->pool, "ZstdMinLength must be a number of "
                            "bytes, 0 or more, not '%s'", arg);
    }

    dconf->min_length = val;
    return NULL;
}

/* ZSTD_c_targetCBlockSize is stable from libzstd 1.5.6. Its value changed
 * within 1.5.x, so the bounds come from the loaded library.
 */
static const char *set_target_cblock_size(cmd_parms *cmd, void *dconfv,
                                          const char *arg) {

    zstd_dir_config_t *dconf = dconfv;
    apr_off_t val;
    char *end;
    int valid = apr_strtoff(&val, arg, &end, 10) == APR_SUCCESS
                && end != arg && *end == '\0' && val >= 0;
#if ZSTD_VERSION_NUMBER >= 10506
    ZSTD_bounds bounds = ZSTD_cParam_getBounds(ZSTD_c_targetCBlockSize);

    if (ZSTD_isError(bounds.error) && (!valid || val != 0)) {
        return apr_psprintf(cmd->pool, "The loaded libzstd %s does not "
                            "support ZstdTargetCBlockSize",
                            ZSTD_versionString());
    }

    if (!valid || (val != 0 && (val < bounds.lowerBound
                                || val > bounds.upperBound))) {
        return apr_psprintf(cmd->pool, "ZstdTargetCBlockSize must be 0 or "
                            "between %d and %d", bounds.lowerBound,
                            bounds.upperBound);
    }
#else
    (void)cmd;

    if (!valid) {
        return "ZstdTargetCBlockSize must be a number of bytes";
    }
    if (val != 0) {
        return "ZstdTargetCBlockSize needs libzstd 1.5.6 or newer, "
               "mod_zstd was built with libzstd " ZSTD_VERSION_STRING;
    }
#endif

    dconf->target_cblock_size = (int) val;
    return NULL;
}

static const char *set_first_block_size(cmd_parms *cmd, void *dconfv,
                                        const char *arg) {

    zstd_dir_config_t *dconf = dconfv;
    apr_off_t val;
    char *end;

    (void)cmd;

    if (apr_strtoff(&val, arg, &end, 10) != APR_SUCCESS || end == arg
        || *end != '\0' || val < 0 || val > ZSTD_BLOCKSIZE_MAX) {
        return "ZstdFirstBlockSize must be 0 or between 1 and 131072";
    }

    dconf->first_block_size = (int) val;
    return NULL;
}

static const char *set_static(cmd_parms *cmd, void *dconfv,
                              const char *arg) {

    zstd_dir_config_t *dconf = dconfv;

    (void)cmd;

    if (ap_cstr_casecmp(arg, "Off") == 0) {
        dconf->static_mode = STATIC_MODE_OFF;
    } else if (ap_cstr_casecmp(arg, "On") == 0) {
        dconf->static_mode = STATIC_MODE_ON;
    } else if (ap_cstr_casecmp(arg, "Always") == 0) {
        dconf->static_mode = STATIC_MODE_ALWAYS;
    } else {
        return "ZstdStatic accepts only 'Off', 'On' and 'Always'";
    }

    return NULL;
}

static const unsigned char dcz_magic[] = {
    0x5e, 0x2a, 0x4d, 0x18, 0x20, 0x00, 0x00, 0x00
};

static zstd_dcz_load_t *dcz_load(apr_pool_t *pconf) {

    void *data;
    zstd_dcz_load_t *load;

    apr_pool_userdata_get(&data, "mod_zstd_dcz", pconf);
    if (data) {
        return data;
    }

    load = apr_palloc(pconf, sizeof(*load));
    load->dicts = apr_array_make(pconf, 2, sizeof(zstd_dcz_dict_t *));
    apr_pool_userdata_setn(load, "mod_zstd_dcz", NULL, pconf);
    return load;
}

static zstd_dcz_keep_t *dcz_keep(server_rec *s, apr_pool_t *ptemp,
                                 int create) {

    unsigned version = ZSTD_versionNumber();
    zstd_dcz_keep_t *keep;
    zstd_dcz_dict_t *dict, *next;
    zstd_dcz_cdict_t *cd;
    apr_allocator_t *allocator;
    apr_pool_t *pool;
    const char *key;
    int n = 0;

    /* Another build of the module must not read these structures. */
    key = apr_psprintf(ptemp, "mod_zstd_dcz %s %d %d %d %d", MOD_ZSTD_VERSION,
                       ZSTD_DCZ_KEEP_LAYOUT,
                       (int) sizeof(zstd_dcz_keep_t),
                       (int) sizeof(zstd_dcz_dict_t),
                       (int) sizeof(zstd_dcz_cdict_t));
    keep = ap_retained_data_get(key);
    if (!keep) {
        if (!create || apr_allocator_create(&allocator) != APR_SUCCESS) {
            return NULL;
        }
        apr_allocator_max_free_set(allocator, 1);
        if (apr_pool_create_ex(&pool, s->process->pool, NULL, allocator)
            != APR_SUCCESS) {
            apr_allocator_destroy(allocator);
            return NULL;
        }
        apr_allocator_owner_set(allocator, pool);
        keep = ap_retained_data_create(key, sizeof(*keep));
        keep->pool = pool;
        keep->version = version;
    }

    /* libzstd reloads with the module; its structures may differ. */
    if (keep->version != version) {
        for (dict = keep->dicts; dict; dict = next) {
            next = dict->next;
            for (cd = dict->cdicts; cd; cd = cd->next) {
                n += cd->cdict != NULL;
            }
            apr_pool_destroy(dict->pool);
        }
        if (keep->dicts) {
            ap_log_error(APLOG_MARK, APLOG_NOTICE, 0, s, APLOGNO(30335)
                         "libzstd %s replaced %u.%u.%u: mod_zstd reads its "
                         "dcz dictionaries again, and the %d CDicts made "
                         "with the old libzstd stay allocated until httpd "
                         "stops", ZSTD_versionString(),
                         keep->version / 10000, keep->version / 100 % 100,
                         keep->version % 100, n);
        }
        keep->dicts = NULL;
        keep->version = version;
    }
    return keep;
}

static void dcz_ident(apr_file_t *fd, zstd_dcz_ident_t *id) {

    apr_int32_t wanted = APR_FINFO_TYPE | APR_FINFO_IDENT | APR_FINFO_SIZE
                         | APR_FINFO_MTIME | APR_FINFO_CTIME;
    apr_finfo_t finfo;
    apr_status_t rv;

    memset(id, 0, sizeof(*id));
    if (!fd) {
        id->type = APR_NOFILE;
        return;
    }

    rv = apr_file_info_get(&finfo, wanted, fd);
    if ((rv == APR_SUCCESS || rv == APR_INCOMPLETE)
        && (finfo.valid & wanted) == wanted && finfo.filetype == APR_REG) {
        id->type = APR_REG;
        id->device = finfo.device;
        id->inode = finfo.inode;
        id->size = finfo.size;
        id->mtime = finfo.mtime;
        id->ctime = finfo.ctime;
    } else {
        id->type = APR_UNKFILE;
    }
}

static int dcz_same(const zstd_dcz_ident_t *a, const zstd_dcz_ident_t *b) {

    return a->type == b->type
           && (a->type == APR_NOFILE
               || (a->type == APR_REG && a->device == b->device
                   && a->inode == b->inode && a->size == b->size
                   && a->mtime == b->mtime && a->ctime == b->ctime));
}

static int is_hex(char c) {

    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')
           || (c >= 'A' && c <= 'F');
}

static int hex_value(char c) {

    return c <= '9' ? c - '0' : (c | 0x20) - 'a' + 10;
}

static int dcz_name_hash(const char *path, unsigned char *hash) {

    const char *p, *start, *run = NULL;
    int i, n = 0;

    start = strrchr(path, '/');
    p = start ? start + 1 : path;

    while (*p) {
        if (!is_hex(*p)) {
            p++;
            continue;
        }
        start = p;
        while (is_hex(*p)) {
            p++;
        }
        if (p - start == 2 * ZSTD_DCZ_HASH_LEN) {
            run = start;
            n++;
        }
    }

    if (n == 1) {
        for (i = 0; i < ZSTD_DCZ_HASH_LEN; i++) {
            hash[i] = (unsigned char) (hex_value(run[2 * i]) << 4
                                       | hex_value(run[2 * i + 1]));
        }
    }
    return n;
}

static const char *dcz_open(apr_pool_t *p, const char *path, int optional,
                            apr_file_t **fd, apr_size_t *size) {

    apr_finfo_t finfo;
    apr_status_t rv;
    const char *err;

    *fd = NULL;
    *size = 0;

    /* Opening a FIFO without O_NONBLOCK waits for a writer. */
    rv = apr_file_open(fd, path,
                       APR_FOPEN_READ | APR_FOPEN_BINARY | APR_FOPEN_NONBLOCK,
                       APR_FPROT_OS_DEFAULT, p);
    if (rv == APR_ENOTIMPL) {
        rv = apr_file_open(fd, path, APR_FOPEN_READ | APR_FOPEN_BINARY,
                           APR_FPROT_OS_DEFAULT, p);
    }
    if (rv != APR_SUCCESS) {
        if (optional && APR_STATUS_IS_ENOENT(rv)) {
            return NULL;
        }
        return apr_psprintf(p, "ZstdDczDictionary: cannot open '%s': %pm",
                            path, &rv);
    }

    rv = apr_file_info_get(&finfo, APR_FINFO_TYPE | APR_FINFO_SIZE, *fd);
    if (rv != APR_SUCCESS
        && (rv != APR_INCOMPLETE
            || (finfo.valid & (APR_FINFO_TYPE | APR_FINFO_SIZE))
               != (APR_FINFO_TYPE | APR_FINFO_SIZE))) {
        err = apr_psprintf(p, "ZstdDczDictionary: cannot stat '%s': %pm",
                           path, &rv);
    } else if (finfo.filetype != APR_REG) {
        err = apr_psprintf(p, "ZstdDczDictionary '%s' is not a regular "
                           "file", path);
    } else if (finfo.size == 0) {
        err = apr_psprintf(p, "ZstdDczDictionary '%s' is empty", path);
    } else if (finfo.size > ZSTD_DCZ_MAX_SIZE) {
        err = apr_psprintf(p, "ZstdDczDictionary '%s' is larger than %d "
                           "bytes", path, ZSTD_DCZ_MAX_SIZE);
    } else {
        *size = (apr_size_t) finfo.size;
        return NULL;
    }

    apr_file_close(*fd);
    *fd = NULL;
    return err;
}

static const char *dcz_check(apr_pool_t *p, const char *path, int optional,
                             zstd_dcz_ident_t *id) {

    apr_file_t *fd;
    apr_size_t size;
    const char *err = dcz_open(p, path, optional, &fd, &size);

    dcz_ident(fd, id);
    if (fd) {
        apr_file_close(fd);
    }
    return err;
}

static const char *dcz_read(apr_pool_t *p, apr_pool_t *ptemp,
                            const char *path, int optional,
                            const char **data, apr_size_t *size,
                            zstd_dcz_ident_t *id) {

    apr_file_t *fd;
    apr_status_t rv;
    apr_size_t got, n;
    char *buf;
    const char *err;

    *data = NULL;

    err = dcz_open(ptemp, path, optional, &fd, size);
    dcz_ident(fd, id);
    if (err || !fd) {
        return err;
    }

    buf = apr_palloc(p, *size);
    for (got = 0; got < *size; got += n) {
        n = *size - got;
        rv = apr_file_read(fd, buf + got, &n);
        if (APR_STATUS_IS_EOF(rv)) {
            err = apr_psprintf(ptemp, "ZstdDczDictionary '%s' ended after %"
                               APR_SIZE_T_FMT " of %" APR_SIZE_T_FMT
                               " bytes", path, got, *size);
            break;
        }
        if (rv != APR_SUCCESS) {
            err = apr_psprintf(ptemp, "ZstdDczDictionary: cannot read '%s': "
                               "%pm", path, &rv);
            break;
        }
    }
    apr_file_close(fd);

    if (err) {
        *size = 0;
        return err;
    }
    *data = buf;
    return NULL;
}

static const char *set_dcz_dictionary(cmd_parms *cmd, void *dummy,
                                      const char *arg) {

    zstd_server_config_t *conf =
        ap_get_module_config(cmd->server->module_config, &zstd_module);
    zstd_dcz_load_t *load;
    zstd_dcz_keep_t *keep;
    zstd_dcz_dict_t *dict;
    zstd_dcz_ident_t ident, br_ident;
    unsigned char hash[ZSTD_DCZ_HASH_LEN];
    const char *path, *br, *err;
    apr_pool_t *p;
    int i, n;

    (void)dummy;

    if (conf->dcz_dict) {
        return "ZstdDczDictionary can be set only once for a server";
    }

    path = ap_server_root_relative(cmd->pool, arg);
    if (!path) {
        return apr_psprintf(cmd->pool, "ZstdDczDictionary: invalid path '%s'",
                            arg);
    }

    n = dcz_name_hash(path, hash);
    if (n > 1) {
        return apr_psprintf(cmd->pool, "ZstdDczDictionary '%s' has more than "
                            "one run of 64 hex digits in its name, it must "
                            "have exactly one, the SHA-256 of the file",
                            path);
    }
    if (n == 0) {
#ifdef _WIN32
        return apr_psprintf(cmd->pool, "ZstdDczDictionary '%s' must have "
                            "exactly one run of 64 hex digits in its name, "
                            "the SHA-256 of the file", path);
#else
        /* Name and bytes must come from one file, the symlink's target. */
        char *real = realpath(path, NULL);
        const char *resolved;

        if (!real) {
            apr_status_t rv = APR_FROM_OS_ERROR(errno);

            return apr_psprintf(cmd->pool, "ZstdDczDictionary: cannot "
                                "resolve '%s': %pm", path, &rv);
        }
        resolved = apr_pstrdup(cmd->pool, real);
        free(real);

        if (dcz_name_hash(resolved, hash) != 1) {
            return apr_psprintf(cmd->pool, "ZstdDczDictionary '%s' resolves "
                                "to '%s', whose name must have exactly one "
                                "run of 64 hex digits, the SHA-256 of the "
                                "file", path, resolved);
        }
        path = resolved;
#endif
    }

    load = dcz_load(cmd->pool);
    for (i = 0; i < load->dicts->nelts; i++) {
        dict = APR_ARRAY_IDX(load->dicts, i, zstd_dcz_dict_t *);
        if (strcmp(dict->file, path) == 0) {
            conf->dcz_dict = dict;
            conf->dcz_directive = cmd->directive;
            return NULL;
        }
    }

    br = apr_pstrcat(cmd->temp_pool, path, ".br", NULL);
    err = dcz_check(cmd->temp_pool, path, 0, &ident);
    if (!err) {
        err = dcz_check(cmd->temp_pool, br, 1, &br_ident);
    }
    if (err) {
        return err;
    }

    keep = dcz_keep(cmd->server, cmd->temp_pool, 1);
    if (!keep) {
        return "ZstdDczDictionary: out of memory";
    }

    for (dict = keep->dicts; dict; dict = dict->next) {
        if (strcmp(dict->file, path) == 0 && dcz_same(&dict->ident, &ident)
            && dcz_same(&dict->br_ident, &br_ident)) {
            break;
        }
    }

    if (!dict) {
        apr_pool_create(&p, keep->pool);
        dict = apr_pcalloc(p, sizeof(*dict));
        dict->pool = p;
        dict->ident = ident;
        dict->br_ident = br_ident;
        dict->file = apr_pstrdup(p, path);
        memcpy(dict->hash, hash, ZSTD_DCZ_HASH_LEN);
        memcpy(dict->header, dcz_magic, sizeof(dcz_magic));
        memcpy(dict->header + sizeof(dcz_magic), hash, ZSTD_DCZ_HASH_LEN);
        ap_bin2hex(hash, ZSTD_DCZ_HASH_LEN, dict->hex);
        dict->etag = apr_psprintf(p, "\"%.16s\"", dict->hex);
        dict->next = keep->dicts;
        keep->dicts = dict;
    }

    APR_ARRAY_PUSH(load->dicts, zstd_dcz_dict_t *) = dict;
    conf->dcz_dict = dict;
    conf->dcz_directive = cmd->directive;
    return NULL;
}

/* The URI is compared with the request path as the client sent it. */
static const char *set_dcz_uri(cmd_parms *cmd, void *dummy, const char *arg) {

    zstd_server_config_t *conf =
        ap_get_module_config(cmd->server->module_config, &zstd_module);
    const char *p, *q;

    (void)dummy;

    if (arg[0] != '/') {
        return "ZstdDczDictionaryURI must start with '/'";
    }
    if (arg[1] == '\0') {
        return "ZstdDczDictionaryURI must not be '/'";
    }

    for (p = arg; *p; p++) {
        if (!apr_isalnum(*p) && !strchr("/-._~!$&'()*+,;=:@", *p)) {
            return "ZstdDczDictionaryURI has a character that a URI path "
                   "cannot carry unencoded";
        }
    }

    for (p = arg; *p; p = q) {
        for (q = p + 1; *q && *q != '/'; q++) {
        }
        if ((q - p == 1 && *q)
            || (q - p == 2 && p[1] == '.')
            || (q - p == 3 && p[1] == '.' && p[2] == '.')) {
            return "ZstdDczDictionaryURI must be a normalized path without "
                   "'//', '/./', '/../' or a trailing '/.' or '/..'";
        }
    }

    conf->dcz_uri = arg;
    return NULL;
}

static int dcz_serves(server_rec *s) {

    zstd_server_config_t *conf =
        ap_get_module_config(s->module_config, &zstd_module);
    zstd_dir_config_t *dconf =
        ap_get_module_config(s->lookup_defaults, &zstd_module);

    return conf->dcz_dict != NULL && dconf->dcz != 0;
}

static const char *set_filter_note(cmd_parms *cmd, void *dummy,
                                   const char *arg1, const char *arg2) {

    zstd_server_config_t *conf =
        ap_get_module_config(cmd->server->module_config, &zstd_module);

    (void)dummy;

    if (!arg2) {
        conf->note_ratio_name = arg1;
        return NULL;
    }

    if (ap_cstr_casecmp(arg1, "Ratio") == 0) {
        conf->note_ratio_name = arg2;
    } else if (ap_cstr_casecmp(arg1, "Input") == 0) {
        conf->note_input_name = arg2;
    } else if (ap_cstr_casecmp(arg1, "Output") == 0) {
        conf->note_output_name = arg2;
    } else {
        return apr_psprintf(cmd->pool, "Unknown ZstdFilterNote type '%s'",
                            arg1);
    }

    return NULL;
}

static const char *set_compression_level(cmd_parms *cmd, void *dummy,
                                         const char *arg) {

    zstd_server_config_t *conf =
        ap_get_module_config(cmd->server->module_config, &zstd_module);
    apr_off_t val;
    char *end;

    (void)dummy;

    if (apr_strtoff(&val, arg, &end, 10) != APR_SUCCESS || end == arg
        || *end != '\0' || val < ZSTD_minCLevel() || val > ZSTD_maxCLevel()) {
        return apr_psprintf(
            cmd->pool, 
            "ZstdCompressionLevel must be an integer between %d and %d, "
            "not '%s'",
            ZSTD_minCLevel(), 
            ZSTD_maxCLevel(),
            arg
        );
    }

    conf->compression_level = (int) val;
    conf->compression_level_set = 1;
    return NULL;
}

static const char *set_context_cache(cmd_parms *cmd, void *dummy,
                                     const char *arg) {

    zstd_server_config_t *conf =
        ap_get_module_config(cmd->server->module_config, &zstd_module);
    const char *err = ap_check_cmd_context(cmd, GLOBAL_ONLY);
    const char *p = arg;
    apr_size_t val = 0;

    (void)dummy;

    if (err) {
        return err;
    }

    do {
        if (!apr_isdigit(*p)
            || val > (APR_SIZE_MAX - (apr_size_t) (*p - '0')) / 10) {
            return apr_psprintf(cmd->pool, "ZstdContextCache must be a "
                                "number of contexts, 0 or more, not '%s'",
                                arg);
        }
        val = val * 10 + (apr_size_t) (*p - '0');
    } while (*++p != '\0');

    conf->context_cache = val;
    return NULL;
}

static const char *set_etag_mode(cmd_parms *cmd, void *dummy,
                                 const char *arg) {

    zstd_server_config_t *conf =
        ap_get_module_config(cmd->server->module_config, &zstd_module);

    (void)dummy;

    if (ap_cstr_casecmp(arg, "AddSuffix") == 0) {
        conf->etag_mode = ETAG_MODE_ADDSUFFIX;
    } else if (ap_cstr_casecmp(arg, "NoChange") == 0) {
        conf->etag_mode = ETAG_MODE_NOCHANGE;
    } else if (ap_cstr_casecmp(arg, "Remove") == 0) {
        conf->etag_mode = ETAG_MODE_REMOVE;
    } else {
        return "ZstdAlterETag accepts only 'AddSuffix', 'NoChange' and 'Remove'";
    }

    conf->etag_mode_set = 1;
    return NULL;
}

static ZSTD_CCtx *borrow_cctx(zstd_ctx_cache_t *cache, request_rec *r) {

    zstd_idle_ctx_t *idle;
    ZSTD_CCtx *cctx;
    apr_size_t size, count = 0;

#if APR_HAS_THREADS
    apr_thread_mutex_lock(cache->mutex);
#endif
    idle = cache->idle;
    if (idle) {
        cache->idle = idle->next;
        count = --cache->count;
    }
#if APR_HAS_THREADS
    apr_thread_mutex_unlock(cache->mutex);
#endif

    if (!idle) {
        return ZSTD_createCCtx();
    }

    cctx = idle->cctx;
    size = idle->size;
    free(idle);
    ap_log_rerror(APLOG_MARK, APLOG_TRACE1, 0, r, "ZstdContextCache: "
                  "reused a context of %" APR_SIZE_T_FMT " bytes, %"
                  APR_SIZE_T_FMT " idle", size, count);
    return cctx;
}

static void return_cctx(ZSTD_CCtx *cctx, request_rec *r) {

    zstd_ctx_cache_t *cache = ctx_cache;
    zstd_idle_ctx_t *idle = NULL;
    apr_size_t size, count = 0;
    size_t rv;

    rv = ZSTD_CCtx_reset(cctx, ZSTD_reset_session_and_parameters);
    size = ZSTD_sizeof_CCtx(cctx);
    if (cache && !ZSTD_isError(rv)) {
        idle = malloc(sizeof(*idle));
    }

    if (cache) {
#if APR_HAS_THREADS
        apr_thread_mutex_lock(cache->mutex);
#endif
        count = cache->count;
        if (idle && count < cache->limit) {
            idle->next = cache->idle;
            idle->cctx = cctx;
            idle->size = size;
            cache->idle = idle;
            cache->count = ++count;
            cctx = NULL;
        }
#if APR_HAS_THREADS
        apr_thread_mutex_unlock(cache->mutex);
#endif
    }

    if (cctx) {
        free(idle);
        ZSTD_freeCCtx(cctx);
    }
    ap_log_rerror(APLOG_MARK, APLOG_TRACE1, 0, r, "ZstdContextCache: %s a "
                  "context of %" APR_SIZE_T_FMT " bytes, %" APR_SIZE_T_FMT
                  " idle", cctx ? "freed" : "kept", size, count);
}

static apr_status_t cleanup_ctx(void *data) {
    zstd_ctx_t *ctx = data;
    if (!ctx->cctx) {
        return APR_SUCCESS;
    }
    if (ctx->cached) {
        return_cctx(ctx->cctx, ctx->r);
    } else {
        ZSTD_freeCCtx(ctx->cctx);
    }
    ctx->cctx = NULL;
    return APR_SUCCESS;
}

static zstd_ctx_t *create_ctx(zstd_server_config_t* conf,
                              zstd_dir_config_t *dconf,
                              apr_bucket_alloc_t *alloc,
                              apr_pool_t *pool,
                              request_rec* r,
                              apr_off_t length,
                              zstd_dcz_cdict_t *dcz) {

    zstd_ctx_cache_t *cache = ctx_cache;
    size_t rvsp;

    zstd_ctx_t *ctx = apr_pcalloc(pool, sizeof(*ctx));
    ctx->r = r;
    ctx->cached = length < 0 && cache != NULL;
    ctx->cctx = ctx->cached ? borrow_cctx(cache, r) : ZSTD_createCCtx();
    if (ctx->cctx == NULL) {
        ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, r, APLOGNO(30309)
                      "[CREATE_CTX] ZSTD_createCCtx() failed");
        return NULL;
    }

    rvsp = ZSTD_CCtx_setParameter(ctx->cctx, ZSTD_c_compressionLevel,
                                  conf->compression_level);
    if (ZSTD_isError(rvsp)) {
        ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, r, APLOGNO(30301)
                      "[CREATE_CTX] ZSTD_c_compressionLevel(%d): %s",
                      conf->compression_level,
                      ZSTD_getErrorName(rvsp));
    }

    /* Levels above 19 keep their search but get level 19's window and
     * tables: browsers refuse windows above 8 MiB, and the larger tables
     * cost up to 874 MB per response at level 22.
     */
    if (conf->compression_level > 19) {
        rvsp = ZSTD_CCtx_setParameter(ctx->cctx, ZSTD_c_windowLog,
                                      ZSTD_CAP_WINDOW_LOG);
        if (!ZSTD_isError(rvsp)) {
            rvsp = ZSTD_CCtx_setParameter(ctx->cctx, ZSTD_c_hashLog,
                                          ZSTD_CAP_HASH_LOG);
        }
        if (!ZSTD_isError(rvsp)) {
            rvsp = ZSTD_CCtx_setParameter(ctx->cctx, ZSTD_c_chainLog,
                                          ZSTD_CAP_CHAIN_LOG);
        }
        if (ZSTD_isError(rvsp)) {
            ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, r, APLOGNO(30313)
                          "[CREATE_CTX] capping level %d: %s",
                          conf->compression_level,
                          ZSTD_getErrorName(rvsp));
            cleanup_ctx(ctx);
            return NULL;
        }
    }

    /* Without its own window a CDict's frame gets level 3's. */
    if (dcz) {
        rvsp = ZSTD_CCtx_setParameter(ctx->cctx, ZSTD_c_windowLog,
                                      dcz->window_log);
        if (!ZSTD_isError(rvsp)) {
            rvsp = ZSTD_CCtx_setParameter(ctx->cctx, ZSTD_c_checksumFlag, 1);
        }
        if (ZSTD_isError(rvsp)) {
            ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, r, APLOGNO(30331)
                          "[CREATE_CTX] dcz: %s", ZSTD_getErrorName(rvsp));
            cleanup_ctx(ctx);
            return NULL;
        }
    }

    /* Worker jobs after the first get neither the CDict nor its level. */
    ctx->workers = dcz ? 0 : conf->workers;

    rvsp = ZSTD_CCtx_setParameter(ctx->cctx, ZSTD_c_nbWorkers, ctx->workers);
    if (ZSTD_isError(rvsp)) {
        ap_log_rerror(APLOG_MARK, APLOG_WARNING, 0, r, APLOGNO(30303)
                      "[CREATE_CTX] ZSTD_c_nbWorkers(%d): %s",
                      ctx->workers,
                      ZSTD_getErrorName(rvsp));
    }

#if ZSTD_VERSION_NUMBER >= 10506
    if (dconf->target_cblock_size > 0) {
        rvsp = ZSTD_CCtx_setParameter(ctx->cctx, ZSTD_c_targetCBlockSize,
                                      dconf->target_cblock_size);
        if (ZSTD_isError(rvsp)) {
            ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, r, APLOGNO(30319)
                          "[CREATE_CTX] ZSTD_c_targetCBlockSize(%d): %s",
                          dconf->target_cblock_size,
                          ZSTD_getErrorName(rvsp));
            cleanup_ctx(ctx);
            return NULL;
        }
    }
#else
    (void)dconf;
#endif

    /* With the body's length libzstd sizes the window and tables to fit,
     * and the frame header carries the length.
     */
    ctx->length = length;
    if (length >= 0) {
        rvsp = ZSTD_CCtx_setPledgedSrcSize(ctx->cctx,
                                           (unsigned long long) length);
        if (ZSTD_isError(rvsp)) {
            ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, r, APLOGNO(30315)
                          "[CREATE_CTX] ZSTD_CCtx_setPledgedSrcSize(%"
                          APR_OFF_T_FMT "): %s", length,
                          ZSTD_getErrorName(rvsp));
            cleanup_ctx(ctx);
            return NULL;
        }
    }

    if (dcz) {
        rvsp = 0;
        if (dcz->attach) {
            rvsp = ZSTD_CCtx_setParameter(ctx->cctx, ZSTD_c_forceAttachDict,
                                          ZSTD_dictForceAttach);
        }
        if (!ZSTD_isError(rvsp)) {
            rvsp = ZSTD_CCtx_refCDict(ctx->cctx, dcz->cdict);
        }
        if (ZSTD_isError(rvsp)) {
            ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, r, APLOGNO(30333)
                          "[CREATE_CTX] dcz CDict: %s",
                          ZSTD_getErrorName(rvsp));
            cleanup_ctx(ctx);
            return NULL;
        }
    }

    apr_pool_cleanup_register(pool, ctx, cleanup_ctx, apr_pool_cleanup_null);

    ctx->bb = apr_brigade_create(pool, alloc);
    ctx->buffer_size = ZSTD_CStreamOutSize();
    ctx->buffer = apr_palloc(pool, ctx->buffer_size);
    ctx->total_in = 0;
    ctx->total_out = 0;
    if (dconf->first_block_size > 0) {
        ctx->first_block = dconf->first_block_size;
    }

    if (dcz) {
        APR_BRIGADE_INSERT_TAIL(ctx->bb, apr_bucket_immortal_create(
            (const char *) dcz->dict->header, ZSTD_DCZ_HEADER_LEN, alloc));
        ctx->total_out = ZSTD_DCZ_HEADER_LEN;
    }

    return ctx;
}

/* Move the compressed bytes waiting in the output buffer to ctx->bb. */
static void emit_output(zstd_ctx_t *ctx) {

    if (ctx->out_pos > 0) {
        apr_bucket *b = apr_bucket_heap_create(ctx->buffer, ctx->out_pos,
                                               NULL, ctx->bb->bucket_alloc);
        APR_BRIGADE_INSERT_TAIL(ctx->bb, b);
        ctx->total_out += ctx->out_pos;
        ctx->out_pos = 0;
    }
}

/* Give up on the response. When compression itself failed, the client must
 * not take what it got for the whole body: as mod_proxy does for a backend
 * that broke, an error bucket and EOS end the response, so httpd closes the
 * connection without the final chunk, and no_cache keeps mod_cache from
 * storing it.
 */
static void fail_ctx(zstd_ctx_t *ctx, ap_filter_t *f) {

    request_rec *r = f->r;

    ctx->failed = 1;
    apr_brigade_cleanup(ctx->bb);
    apr_pool_cleanup_run(r->pool, ctx, cleanup_ctx);

    if (ctx->broken) {
        r->no_cache = 1;
        APR_BRIGADE_INSERT_TAIL(ctx->bb,
            ap_bucket_error_create(HTTP_BAD_GATEWAY, NULL, r->pool,
                                   f->c->bucket_alloc));
        APR_BRIGADE_INSERT_TAIL(ctx->bb,
            apr_bucket_eos_create(f->c->bucket_alloc));
        ap_pass_brigade(f->next, ctx->bb);
        apr_brigade_cleanup(ctx->bb);
    }
}

/* Compress data with the given directive into the output buffer. Each time
 * the buffer fills, its content goes to the next filter. ZSTD_e_flush and
 * ZSTD_e_end return once libzstd has nothing left to write.
 */
static apr_status_t process_bucket(zstd_ctx_t *ctx,
                                  ZSTD_EndDirective mode,
                                  const void *data,
                                  apr_size_t len,
                                  ap_filter_t *f) {

    size_t remaining;
    apr_status_t rv;
    ZSTD_inBuffer input = { data, len, 0 };

    /* A body that does not match its Content-Length is broken. libzstd
     * notices only some of these when it runs worker threads.
     */
    if (ctx->length >= 0
        && (ctx->length - ctx->total_in < (apr_off_t) len
            || (mode == ZSTD_e_end
                && ctx->length - ctx->total_in != (apr_off_t) len))) {
        ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, f->r, APLOGNO(30317)
                      "Response body is %s than its Content-Length of %"
                      APR_OFF_T_FMT,
                      mode == ZSTD_e_end
                      && ctx->length - ctx->total_in > (apr_off_t) len
                      ? "shorter" : "longer", ctx->length);
        ctx->broken = 1;
        return APR_EGENERAL;
    }

    for (;;) {
        ZSTD_outBuffer output = { ctx->buffer, ctx->buffer_size,
                                  ctx->out_pos };
        size_t in_pos = input.pos;
#ifndef _WIN32
        sigset_t block, old;

        /* libzstd starts its worker threads in ZSTD_compressStream2, and
         * they inherit this thread's signal mask. With it blocked they never
         * take a signal sent to the process, such as the SIGTERM whose
         * prefork handler destroys the child's pool on the thread that gets
         * it.
         */
        if (ctx->workers > 0) {
            sigfillset(&block);
            sigdelset(&block, SIGSEGV);
            sigdelset(&block, SIGBUS);
            sigdelset(&block, SIGFPE);
            sigdelset(&block, SIGILL);
            sigdelset(&block, SIGABRT);
            sigdelset(&block, SIGSYS);
            sigdelset(&block, SIGTRAP);
            pthread_sigmask(SIG_BLOCK, &block, &old);
        }
#endif

        /*
         * https://facebook.github.io/zstd/zstd_manual.html#Chapter8
         */
        remaining = ZSTD_compressStream2(ctx->cctx, &output, &input, mode);
#ifndef _WIN32
        if (ctx->workers > 0) {
            pthread_sigmask(SIG_SETMASK, &old, NULL);
        }
#endif
        if (ZSTD_isError(remaining)) {
            ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, f->r, APLOGNO(30305)
                "Error while processing bucket: %s",
                ZSTD_getErrorName(remaining));
            ctx->broken = 1;
            return APR_EGENERAL;
        }

        if (input.pos == in_pos && output.pos == ctx->out_pos) {
            if (mode == ZSTD_e_continue ? input.pos == input.size
                                        : remaining == 0) {
                break;
            }
            /* libzstd promises progress while there is room for output. */
            ap_log_rerror(APLOG_MARK, APLOG_ERR, 0, f->r, APLOGNO(30311)
                "ZSTD_compressStream2() made no progress");
            ctx->broken = 1;
            return APR_EGENERAL;
        }

        ctx->out_pos = output.pos;

        if (ctx->out_pos == ctx->buffer_size) {
            emit_output(ctx);
            rv = ap_pass_brigade(f->next, ctx->bb);
            apr_brigade_cleanup(ctx->bb);
            if (rv != APR_SUCCESS) {
                return rv;
            }
        }

        if (mode == ZSTD_e_continue ? input.pos == input.size
                                    : remaining == 0) {
            break;
        }
    }

    ctx->total_in += len;

    return APR_SUCCESS;
}

static const char *get_content_encoding(request_rec *r) {

    const char *encoding;

    encoding = apr_table_get(r->headers_out, "Content-Encoding");
    if (encoding) {
        const char *err_enc;
        err_enc = apr_table_get(r->err_headers_out, "Content-Encoding");
        if (err_enc) {
            encoding = apr_pstrcat(r->pool, encoding, ",", err_enc, NULL);
        }
    } else {
        encoding = apr_table_get(r->err_headers_out, "Content-Encoding");
    }

    if (r->content_encoding) {
        encoding = encoding ? apr_pstrcat(r->pool, encoding, ",",
                                          r->content_encoding, NULL)
                            : r->content_encoding;
    }

    return encoding;
}

/* Accept-Encoding as RFC 9110 section 12.5.3 defines it. q values are in
 * thousandths, 0 to 1000. A missing q is 1000, a malformed one makes the
 * element 0, and the first element for a coding wins.
 */
static int is_tchar(char c) {

    if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z')
        || (c >= 'A' && c <= 'Z')) {
        return 1;
    }
    return c != '\0' && strchr("!#$%&'*+-.^_`|~", c) != NULL;
}

static const char *skip_ows(const char *p, const char *last) {

    while (p < last && (*p == ' ' || *p == '\t')) {
        p++;
    }
    return p;
}

static const char *skip_quoted(const char *p, const char *last) {

    for (p++; p < last; p++) {
        if (*p == '\\') {
            if (++p == last) {
                break;
            }
            continue;
        }
        if (*p == '"') {
            return p + 1;
        }
    }
    return last;
}

static const char *skip_element(const char *p, const char *last) {

    while (p < last && *p != ',') {
        if (*p == '"') {
            p = skip_quoted(p, last);
            continue;
        }
        p++;
    }
    return p;
}

static int parse_q(const char *p, const char *last) {

    int q, scale;

    if (p == last || (*p != '0' && *p != '1')) {
        return -1;
    }
    q = (*p++ - '0') * 1000;
    if (p == last) {
        return q;
    }
    if (*p++ != '.') {
        return -1;
    }
    for (scale = 100; p < last; p++, scale /= 10) {
        if (scale == 0 || *p < '0' || *p > '9') {
            return -1;
        }
        q += (*p - '0') * scale;
    }
    return q > 1000 ? -1 : q;
}

static void parse_accept_encoding_value(const char *p, const char *last,
                                        zstd_accept_t *ae) {

    while (p < last) {
        const char *name;
        apr_size_t len;
        int q, nq, bad, *coding;

        if (*p == ' ' || *p == '\t' || *p == ',') {
            p++;
            continue;
        }

        name = p;
        while (p < last && is_tchar(*p)) {
            p++;
        }
        len = p - name;
        p = skip_ows(p, last);

        /* After the coding only parameters, a comma or the end may follow. */
        if (len == 0 || (p < last && *p != ';' && *p != ',')) {
            p = skip_element(p, last);
            continue;
        }

        q = 1000;
        nq = 0;
        bad = 0;

        while (p < last && *p == ';') {
            const char *pname, *value;
            apr_size_t plen;
            int quoted = 0;

            p = skip_ows(p + 1, last);
            if (p == last || *p == ';' || *p == ',') {
                continue;
            }

            pname = p;
            while (p < last && is_tchar(*p)) {
                p++;
            }
            plen = p - pname;
            if (plen == 0 || p == last || *p != '=') {
                bad = 1;
                break;
            }

            value = ++p;
            if (p < last && *p == '"') {
                p = skip_quoted(p, last);
                quoted = 1;
            } else {
                while (p < last && is_tchar(*p)) {
                    p++;
                }
            }

            if (plen == 1 && (*pname == 'q' || *pname == 'Q')) {
                nq++;
                q = quoted ? -1 : parse_q(value, p);
            }

            p = skip_ows(p, last);
            if (q < 0 || (p < last && *p != ';' && *p != ',')) {
                bad = 1;
                break;
            }
        }

        if (bad) {
            p = skip_element(p, last);
        }
        if (bad || nq > 1) {
            q = 0;
        }

        coding = NULL;
        if (len == 4 && ap_cstr_casecmpn(name, "zstd", 4) == 0) {
            coding = &ae->zstd;
        } else if (len == 2 && ap_cstr_casecmpn(name, "br", 2) == 0) {
            coding = &ae->br;
        } else if (len == 3 && ap_cstr_casecmpn(name, "dcz", 3) == 0) {
            coding = &ae->dcz;
        } else if ((len == 4 && ap_cstr_casecmpn(name, "gzip", 4) == 0)
                   || (len == 6 && ap_cstr_casecmpn(name, "x-gzip", 6) == 0)) {
            coding = &ae->gzip;
        }
        if (coding != NULL && *coding == ZSTD_Q_UNSET) {
            *coding = q;
        }
    }
}

/* apr_table_do callback: parse one Accept-Encoding field. */
static int parse_accept_encoding(void *rec, const char *key,
                                 const char *value) {

    (void)key;

    parse_accept_encoding_value(value, value + strlen(value), rec);
    return 1;
}

static void parse_accept(request_rec *r, zstd_accept_t *ae) {

    ae->zstd = ZSTD_Q_UNSET;
    ae->dcz = ZSTD_Q_UNSET;
    ae->br = ZSTD_Q_UNSET;
    ae->gzip = ZSTD_Q_UNSET;
    apr_table_do(parse_accept_encoding, ae, r->headers_in,
                 "Accept-Encoding", NULL);
}

/* Does the client accept zstd with a q above 0, and no higher q for br or
 * gzip? A tie goes to zstd.
 */
static int accepts_zstd(request_rec *r, zstd_accept_t *ae) {

    parse_accept(r, ae);
    ap_log_rerror(APLOG_MARK, APLOG_TRACE1, 0, r,
                  "Accept-Encoding: zstd q=%d dcz q=%d br q=%d gzip q=%d",
                  ae->zstd, ae->dcz, ae->br, ae->gzip);
    return ae->zstd > 0 && ae->br <= ae->zstd && ae->gzip <= ae->zstd;
}

static int count_field(void *rec, const char *key, const char *value) {

    zstd_field_t *field = rec;

    (void)key;

    /* httpd joins repeated request header lines with commas. */
    field->n += strchr(value, ',') ? 2 : 1;
    field->value = value;
    return 1;
}

static const char *trim_value(apr_pool_t *p, const char *value) {

    const char *end;

    while (*value == ' ' || *value == '\t') {
        value++;
    }
    for (end = value + strlen(value);
         end > value && (end[-1] == ' ' || end[-1] == '\t'); end--) {
    }
    return apr_pstrmemdup(p, value, end - value);
}

static int dcz_hash_ok(request_rec *r, zstd_dcz_dict_t *dict) {

    zstd_field_t field = { 0, NULL };
    unsigned char hash[64];
    const char *value;

    apr_table_do(count_field, &field, r->headers_in, "Available-Dictionary",
                 NULL);
    if (field.n != 1) {
        return 0;
    }

    value = trim_value(r->pool, field.value);
    if (strlen(value) != 46 || value[0] != ':' || value[44] != '='
        || value[45] != ':') {
        return 0;
    }

    /* The decoder stops at the first character outside the alphabet. */
    return apr_base64_decode_binary(hash, apr_pstrmemdup(r->pool, value + 1,
                                                         44))
           == ZSTD_DCZ_HASH_LEN
           && memcmp(hash, dict->hash, ZSTD_DCZ_HASH_LEN) == 0;
}

/* RFC 9842 section 9.3.3, with each request field there at most once */
static int dcz_cors_ok(request_rec *r) {

    zstd_field_t site = { 0, NULL }, mode = { 0, NULL };
    zstd_field_t origin = { 0, NULL }, allow = { 0, NULL };
    const char *value;

    apr_table_do(count_field, &site, r->headers_in, "Sec-Fetch-Site", NULL);
    apr_table_do(count_field, &mode, r->headers_in, "Sec-Fetch-Mode", NULL);
    apr_table_do(count_field, &origin, r->headers_in, "Origin", NULL);
    if (site.n > 1 || mode.n > 1 || origin.n > 1) {
        return 0;
    }

    if (site.n == 0
        || strcmp(trim_value(r->pool, site.value), "same-origin") == 0
        || mode.n == 0) {
        return 1;
    }

    value = trim_value(r->pool, mode.value);
    if (strcmp(value, "navigate") == 0 || strcmp(value, "same-origin") == 0) {
        return 1;
    }
    if (strcmp(value, "cors") != 0 || origin.n == 0) {
        return 0;
    }

    apr_table_do(count_field, &allow, r->headers_out,
                 "Access-Control-Allow-Origin", NULL);
    apr_table_do(count_field, &allow, r->err_headers_out,
                 "Access-Control-Allow-Origin", NULL);
    if (allow.n != 1) {
        return 0;
    }

    value = trim_value(r->pool, allow.value);
    return strcmp(value, "*") == 0
           || strcmp(value, trim_value(r->pool, origin.value)) == 0;
}

static zstd_dcz_cdict_t *dcz_cdict_for(request_rec *r,
                                       zstd_dir_config_t *dconf) {

    zstd_server_config_t *conf =
        ap_get_module_config(r->server->module_config, &zstd_module);

    if (dconf->dcz == 0 || !conf->dcz_cdict) {
        return NULL;
    }
    return conf->dcz_cdict;
}

static apr_status_t compress_filter(ap_filter_t *f, apr_bucket_brigade *bb) {

    request_rec *r = f->r;
    zstd_ctx_t *ctx = f->ctx;
    apr_status_t rv;
    apr_bucket *e;
    zstd_server_config_t *conf;

    if (APR_BRIGADE_EMPTY(bb)) {
        return APR_SUCCESS;
    }

    conf = ap_get_module_config(r->server->module_config, &zstd_module);

    if (!ctx) {
        const char *encoding;
        const char *token;
        const char *clen;
        const char *coding;
        apr_off_t length = -1;
        zstd_dir_config_t *dconf;
        zstd_dcz_cdict_t *dcz;
        zstd_accept_t ae;
        int zstd_ok;

        dconf = ap_get_module_config(r->per_dir_config, &zstd_module);

        /* The offer goes on every 200 the filter sees, compressed or not. */
        if (!r->main && r->status == HTTP_OK && conf->dcz_link
            && dconf->dcz != 0 && dconf->dcz_offer != 0) {
            apr_table_addn(r->headers_out, "Link", conf->dcz_link);
        }

        /* Only work on main request, not subrequests, that are not
         * a 204 response with no content, and are not tagged with the
         * no-zstd env variable, and are not a partial response to
         * a Range request.
         *
         * Note that responding to 304 is handled separately to set
         * the required headers (such as ETag) per RFC7232, 4.1.
         */
        if (r->main || r->status == HTTP_NO_CONTENT
            || apr_table_get(r->subprocess_env, "no-zstd")
            || apr_table_get(r->headers_out, "Content-Range")) {
            ap_remove_output_filter(f);
            return ap_pass_brigade(f->next, bb);
        }

        /* Let's see what our current Content-Encoding is. */
        encoding = get_content_encoding(r);
        if (encoding) {
            const char *tmp = encoding;
            token = ap_get_token(r->pool, &tmp, 0);
            while (token && *token) {
                if (strcmp(token, "identity") != 0 &&
                    strcmp(token, "7bit") != 0 &&
                    strcmp(token, "8bit") != 0 &&
                    strcmp(token, "binary") != 0) {
                    /* The data is already encoded, do nothing. */
                    ap_remove_output_filter(f);
                    return ap_pass_brigade(f->next, bb);
                }
                if (*tmp) {
                    ++tmp;
                }
                token = (*tmp) ? ap_get_token(r->pool, &tmp, 0) : NULL;
            }
        }

        /* The body's length, when the handler gave one. */
        clen = apr_table_get(r->headers_out, "Content-Length");
        if (clen) {
            char *end;

            if (apr_strtoff(&length, clen, &end, 10) != APR_SUCCESS
                || end == clen || *end != '\0' || length < 0) {
                length = -1;
            }
        }

        /* A body shorter than ZstdMinLength is never compressed, so the
         * response does not vary with Accept-Encoding.
         */
        if (length >= 0 && length < dconf->min_length) {
            ap_remove_output_filter(f);
            return ap_pass_brigade(f->next, bb);
        }

        /* Even if we don't accept this request based on it not having
         * the Accept-Encoding, we need to note that we were looking
         * for this header and downstream proxies should be aware of
         * that.
         */
        apr_table_mergen(r->headers_out, "Vary", "Accept-Encoding");
        dcz = dcz_cdict_for(r, dconf);
        if (dcz) {
            apr_table_mergen(r->headers_out, "Vary", "Available-Dictionary");
        }

        zstd_ok = accepts_zstd(r, &ae);
        if (dcz && (ae.dcz <= 0 || ae.dcz < ae.zstd
                    || !dcz_hash_ok(r, dcz->dict) || !dcz_cors_ok(r))) {
            dcz = NULL;
        }
        if (!dcz && !zstd_ok) {
            ap_remove_output_filter(f);
            return ap_pass_brigade(f->next, bb);
        }
        coding = dcz ? "dcz" : "zstd";

        /* Without a context the response goes out as it is. */
        if (r->status != HTTP_NOT_MODIFIED && !r->header_only) {
            ctx = create_ctx(conf, dconf, f->c->bucket_alloc, r->pool, f->r,
                             length, dcz);
            if (ctx == NULL) {
                ap_remove_output_filter(f);
                return ap_pass_brigade(f->next, bb);
            }
        }

        /* If the entire Content-Encoding is "identity", we can replace it.
         * A CGI's Content-Encoding and Content-MD5 are in err_headers_out.
         */
        if (!encoding || ap_cstr_casecmp(encoding, "identity") == 0) {
            apr_table_unset(r->err_headers_out, "Content-Encoding");
            apr_table_setn(r->headers_out, "Content-Encoding", coding);
        } else {
            apr_table_mergen(r->headers_out, "Content-Encoding", coding);
        }
        if (r->content_encoding) {
            r->content_encoding = apr_table_get(r->headers_out,
                                                "Content-Encoding");
        }
        apr_table_unset(r->headers_out, "Content-Length");
        apr_table_unset(r->headers_out, "Content-MD5");
        apr_table_unset(r->err_headers_out, "Content-MD5");

        /* Ranges of the compressed body are not served. */
        apr_table_unset(r->headers_in, "Range");
        apr_table_unset(r->headers_in, "Request-Range");
        apr_table_unset(r->headers_out, "Accept-Ranges");

        /* https://bz.apache.org/bugzilla/show_bug.cgi?id=39727
         * https://bz.apache.org/bugzilla/show_bug.cgi?id=45023
         *
         * ETag must be unique among the possible representations, so a
         * change to content-encoding requires a corresponding change to the
         * ETag.  We make this behavior configurable, and mimic mod_deflate's
         * DeflateAlterETag with BrotliAlterETag to keep the transition from
         * mod_deflate seamless.
         */
        if (conf->etag_mode == ETAG_MODE_REMOVE) {
            apr_table_unset(r->headers_out, "ETag");
        } else if (conf->etag_mode == ETAG_MODE_ADDSUFFIX) {
            const char *etag = apr_table_get(r->headers_out, "ETag");
            if (etag) {
                apr_size_t len = strlen(etag);

                if (len > 2 && etag[len - 1] == '"') {
                    etag = apr_pstrmemdup(r->pool, etag, len - 1);
                    etag = apr_pstrcat(r->pool, etag, "-", coding, "\"",
                                       NULL);
                    apr_table_setn(r->headers_out, "ETag", etag);
                }
            }
        }

        /* For 304 responses, we only need to send out the headers. */
        if (r->status == HTTP_NOT_MODIFIED) {
            ap_remove_output_filter(f);
            return ap_pass_brigade(f->next, bb);
        }

        /* A HEAD response gets the headers of a GET and no body. */
        if (r->header_only) {
            ctx = apr_pcalloc(r->pool, sizeof(*ctx));
            ctx->bb = apr_brigade_create(r->pool, f->c->bucket_alloc);
            ctx->failed = 1;
        }
        f->ctx = ctx;
    }

    if (ctx->failed) {
        /* After a failure, and for HEAD, pass only what is not data, and
         * nothing after the EOS that ended a broken response.
         */
        while ((e = APR_BRIGADE_FIRST(bb)) != APR_BRIGADE_SENTINEL(bb)) {
            APR_BUCKET_REMOVE(e);
            if (APR_BUCKET_IS_METADATA(e) && !ctx->broken) {
                APR_BRIGADE_INSERT_TAIL(ctx->bb, e);
            } else {
                apr_bucket_destroy(e);
            }
        }
        rv = ap_pass_brigade(f->next, ctx->bb);
        apr_brigade_cleanup(ctx->bb);
        return rv;
    }

    while ((e = APR_BRIGADE_FIRST(bb)) != APR_BRIGADE_SENTINEL(bb)) {

        if (APR_BUCKET_IS_EOS(e)) {
            const char *ratio = "-";

            if (!ctx->ended) {
                rv = process_bucket(ctx, ZSTD_e_end, NULL, 0, f);
                if (rv != APR_SUCCESS) {
                    fail_ctx(ctx, f);
                    return rv;
                }
                ctx->ended = 1;
            }
            emit_output(ctx);
            apr_pool_cleanup_run(r->pool, ctx, cleanup_ctx);

            if (ctx->total_in > 0) {
                ratio = apr_off_t_toa(r->pool,
                                      ctx->total_out * 100 / ctx->total_in);
            }
            /* Leave notes for logging. */
            if (conf->note_input_name) {
                apr_table_setn(r->notes, conf->note_input_name,
                               apr_off_t_toa(r->pool, ctx->total_in));
            }
            if (conf->note_output_name) {
                apr_table_setn(r->notes, conf->note_output_name,
                               apr_off_t_toa(r->pool, ctx->total_out));
            }
            if (conf->note_ratio_name) {
                apr_table_setn(r->notes, conf->note_ratio_name, ratio);
            }

            APR_BUCKET_REMOVE(e);
            APR_BRIGADE_INSERT_TAIL(ctx->bb, e);

            rv = ap_pass_brigade(f->next, ctx->bb);
            apr_brigade_cleanup(ctx->bb);
            ap_log_rerror(APLOG_MARK, APLOG_DEBUG, 0, r,
                          "%s [c:%d w:%d] %s:%" APR_OFF_T_FMT
                          " %s:%" APR_OFF_T_FMT " %s:%s",
                          r->the_request,
                          conf->compression_level, ctx->workers,
                          conf->note_input_name, ctx->total_in,
                          conf->note_output_name, ctx->total_out,
                          conf->note_ratio_name, ratio);
            return rv;

        } else if (APR_BUCKET_IS_FLUSH(e)) {
            if (!ctx->ended) {
                rv = process_bucket(ctx, ZSTD_e_flush, NULL, 0, f);
                if (rv != APR_SUCCESS) {
                    fail_ctx(ctx, f);
                    return rv;
                }
                emit_output(ctx);
            }

            APR_BUCKET_REMOVE(e);
            APR_BRIGADE_INSERT_TAIL(ctx->bb, e);

            rv = ap_pass_brigade(f->next, ctx->bb);
            apr_brigade_cleanup(ctx->bb);
            if (rv != APR_SUCCESS) {
                fail_ctx(ctx, f);
                return rv;
            }

        } else if (APR_BUCKET_IS_METADATA(e)) {
            APR_BUCKET_REMOVE(e);
            APR_BRIGADE_INSERT_TAIL(ctx->bb, e);

        } else if (ctx->ended) {
            /* Nothing may follow the end of the frame. */
            apr_bucket_delete(e);

        } else {
            const char *data;
            apr_size_t len;
            ZSTD_EndDirective mode;

            /* A bucket with no data ready (a CGI or a pipe that is still
             * working) first sends what is compressed so far, so the
             * client is not kept waiting for it.
             */
            rv = apr_bucket_read(e, &data, &len, APR_NONBLOCK_READ);
            if (APR_STATUS_IS_EAGAIN(rv)) {
                rv = process_bucket(ctx, ZSTD_e_flush, NULL, 0, f);
                if (rv != APR_SUCCESS) {
                    fail_ctx(ctx, f);
                    return rv;
                }
                emit_output(ctx);
                APR_BRIGADE_INSERT_TAIL(ctx->bb,
                    apr_bucket_flush_create(f->c->bucket_alloc));
                rv = ap_pass_brigade(f->next, ctx->bb);
                apr_brigade_cleanup(ctx->bb);
                if (rv != APR_SUCCESS) {
                    fail_ctx(ctx, f);
                    return rv;
                }
                rv = apr_bucket_read(e, &data, &len, APR_BLOCK_READ);
            }
            if (rv != APR_SUCCESS) {
                fail_ctx(ctx, f);
                return rv;
            }

            /* The last data of the response ends the frame. */
            mode = ZSTD_e_continue;
            if (APR_BUCKET_NEXT(e) != APR_BRIGADE_SENTINEL(bb)
                && APR_BUCKET_IS_EOS(APR_BUCKET_NEXT(e))) {
                mode = ZSTD_e_end;
            }

            if (ctx->first_block > 0
                && ctx->total_in + (apr_off_t) len > ctx->first_block
                && !(ctx->length >= 0
                     && (ctx->length - ctx->total_in < (apr_off_t) len
                         || (mode == ZSTD_e_end
                             && ctx->length - ctx->total_in
                                != (apr_off_t) len)))) {
                apr_size_t head = (apr_size_t) (ctx->first_block
                                                - ctx->total_in);

                ctx->first_block = 0;
                if (mode == ZSTD_e_end && ctx->length < 0
                    && ctx->total_in == 0) {
                    (void)ZSTD_CCtx_setPledgedSrcSize(ctx->cctx, len);
                }
                rv = process_bucket(ctx, ZSTD_e_continue, data, head, f);
                if (rv == APR_SUCCESS) {
                    rv = process_bucket(ctx, ZSTD_e_flush, NULL, 0, f);
                }
                if (rv != APR_SUCCESS) {
                    fail_ctx(ctx, f);
                    return rv;
                }
                emit_output(ctx);
                APR_BRIGADE_INSERT_TAIL(ctx->bb,
                    apr_bucket_flush_create(f->c->bucket_alloc));
                rv = ap_pass_brigade(f->next, ctx->bb);
                apr_brigade_cleanup(ctx->bb);
                if (rv != APR_SUCCESS) {
                    fail_ctx(ctx, f);
                    return rv;
                }
                data += head;
                len -= head;
            }
            if (len > 0 || mode == ZSTD_e_end) {
                rv = process_bucket(ctx, mode, data, len, f);
                if (rv != APR_SUCCESS) {
                    fail_ctx(ctx, f);
                    return rv;
                }
                if (mode == ZSTD_e_end) {
                    ctx->ended = 1;
                }
            }

            apr_bucket_delete(e);
        }
    }
    return APR_SUCCESS;
}

/* ZstdStatic: point r at FILE.zst and let the default handler send it. */
static int zstd_static_handler(request_rec *r) {

    zstd_dir_config_t *dconf;
    zstd_accept_t ae;
    apr_finfo_t finfo, link;
    apr_file_t *fd;
    apr_status_t rv;
    const char *why = NULL;
    char *path;
    int opts;

    if (r->main || r->method_number != M_GET || r->content_encoding
        || !r->filename || (r->path_info && *r->path_info)
        || (r->finfo.filetype != APR_REG
            && r->finfo.filetype != APR_NOFILE)) {
        return DECLINED;
    }

    dconf = ap_get_module_config(r->per_dir_config, &zstd_module);
    if (dconf->static_mode != STATIC_MODE_ON
        && dconf->static_mode != STATIC_MODE_ALWAYS) {
        return DECLINED;
    }

    path = apr_pstrcat(r->pool, r->filename, ".zst", NULL);
    rv = apr_stat(&finfo, path, APR_FINFO_MIN | APR_FINFO_LINK, r->pool);
    if ((rv != APR_SUCCESS && rv != APR_INCOMPLETE)
        || !(finfo.valid & APR_FINFO_TYPE)) {
        return DECLINED;
    }

    /* FILE's access checks cover the .zst, and FILE's Options its symlink. */
    if (finfo.filetype == APR_LNK) {
        opts = ap_allow_options(r);
        if (!(opts & (OPT_SYM_LINKS | OPT_SYM_OWNER))) {
            why = "Options allow no symlink";
        }
        else if (!(opts & OPT_SYM_OWNER)) {
            if (apr_stat(&finfo, path, APR_FINFO_MIN, r->pool)
                != APR_SUCCESS) {
                why = "the symlink's target is not accessible";
            }
        }
        else if (apr_stat(&link, path, APR_FINFO_LINK | APR_FINFO_OWNER,
                          r->pool) != APR_SUCCESS
                 || apr_stat(&finfo, path, APR_FINFO_MIN | APR_FINFO_OWNER,
                             r->pool) != APR_SUCCESS
                 || apr_uid_compare(finfo.user, link.user) != APR_SUCCESS) {
            why = "SymLinksIfOwnerMatch and the target has another owner";
        }
    }
    if (!why && finfo.filetype != APR_REG) {
        why = "not a regular file";
    }
    if (!why) {
        if (apr_file_open(&fd, path, APR_READ | APR_BINARY, 0, r->pool)
            != APR_SUCCESS) {
            why = "cannot be opened";
        }
        else {
            apr_file_close(fd);
        }
    }
    if (why) {
        ap_log_rerror(APLOG_MARK, APLOG_DEBUG, 0, r, APLOGNO(30341)
                      "ZstdStatic: not sending %s: %s", path, why);
        return DECLINED;
    }

    if (dconf->static_mode == STATIC_MODE_ON) {
        /* Error responses for FILE, such as its 404, keep err_headers_out. */
        apr_table_mergen(r->err_headers_out, "Vary", "Accept-Encoding");
        if (!accepts_zstd(r, &ae)) {
            return DECLINED;
        }
    }

    ap_log_rerror(APLOG_MARK, APLOG_TRACE1, 0, r, "ZstdStatic: sending %s",
                  path);
    r->filename = path;
    r->finfo = finfo;
    r->content_encoding = "zstd";
    apr_table_setn(r->headers_out, "X-Encoding", "zstd-static");
    return DECLINED;
}

/* Before URI translation, so access checks and other handlers never run. */
static int zstd_dcz_handler(request_rec *r, int lookup) {

    zstd_server_config_t *conf;
    zstd_dcz_dict_t *dict;
    zstd_accept_t ae;
    apr_bucket_brigade *bb;
    const char *data, *etag, *uri;
    apr_size_t size;
    int rv;

    (void)lookup;

    conf = ap_get_module_config(r->server->module_config, &zstd_module);
    uri = conf->dcz_uri ? conf->dcz_uri : ZSTD_DCZ_DEFAULT_URI;
    if (r->main || r->prev || !conf->dcz_cdict || !r->uri
        || strcmp(r->uri, uri) != 0 || r->method_number == M_TRACE) {
        return DECLINED;
    }
    dict = conf->dcz_dict;

    if (r->method_number != M_GET) {
        ap_allow_methods(r, REPLACE_ALLOW, "GET", NULL);
        return HTTP_METHOD_NOT_ALLOWED;
    }

    rv = ap_discard_request_body(r);
    if (rv != OK) {
        return rv;
    }

    parse_accept(r, &ae);
    if (dict->br && ae.br > 0 && ae.br >= ae.zstd) {
        data = dict->br;
        size = dict->br_size;
        etag = dict->br_etag;
        r->content_encoding = "br";
    } else if (ae.zstd > 0) {
        data = dict->zst;
        size = dict->zst_size;
        etag = dict->zst_etag;
        r->content_encoding = "zstd";
    } else {
        data = dict->data;
        size = dict->size;
        etag = dict->etag;
    }

    ap_set_content_type(r, "application/octet-stream");
    ap_set_content_length(r, size);
    apr_table_setn(r->headers_out, "ETag", etag);
    apr_table_mergen(r->headers_out, "Vary", "Accept-Encoding");
    apr_table_setn(r->headers_out, "Use-As-Dictionary", "match=\"/*\"");
    apr_table_setn(r->headers_out, "Cache-Control",
                   "public, max-age=31536000");

    rv = ap_meets_conditions(r);
    if (rv != OK) {
        return rv;
    }

    bb = apr_brigade_create(r->pool, r->connection->bucket_alloc);
    APR_BRIGADE_INSERT_TAIL(bb, apr_bucket_immortal_create(data, size,
                                                           bb->bucket_alloc));
    APR_BRIGADE_INSERT_TAIL(bb, apr_bucket_eos_create(bb->bucket_alloc));
    return ap_pass_brigade_fchk(r, bb, NULL);
}

/* zstd.h declares parts of the API only for the version it ships with, so
 * the libzstd loaded must be the major.minor the module was built against.
 * This runs before any directive is read. A static build always passes.
 */
static int zstd_pre_config(apr_pool_t *pconf, apr_pool_t *plog,
                           apr_pool_t *ptemp) {

    unsigned loaded = ZSTD_versionNumber();

    (void)pconf;
    (void)ptemp;

    if (loaded / 100 != ZSTD_VERSION_NUMBER / 100) {
        ap_log_perror(APLOG_MARK, APLOG_STARTUP | APLOG_EMERG, 0, plog,
                      APLOGNO(30321) "mod_zstd was built with libzstd "
                      ZSTD_VERSION_STRING " and cannot use the loaded "
                      "libzstd %u.%u.%u, rebuild the module",
                      loaded / 10000, loaded / 100 % 100, loaded % 100);
        return DONE;
    }

    return OK;
}

static int dcz_compress(apr_pool_t *p, server_rec *s, zstd_dcz_dict_t *dict) {

    size_t bound = ZSTD_compressBound(dict->size);
    size_t rv;
    char *buf;
    ZSTD_CCtx *cctx;

    buf = malloc(bound);
    cctx = ZSTD_createCCtx();
    if (!buf || !cctx) {
        ap_log_error(APLOG_MARK, APLOG_ERR, 0, s, APLOGNO(30323)
                     "ZstdDczDictionary '%s': out of memory", dict->file);
        free(buf);
        ZSTD_freeCCtx(cctx);
        return HTTP_INTERNAL_SERVER_ERROR;
    }

    rv = ZSTD_CCtx_setParameter(cctx, ZSTD_c_compressionLevel,
                                ZSTD_DCZ_ZST_LEVEL);
    if (!ZSTD_isError(rv)) {
        rv = ZSTD_CCtx_setParameter(cctx, ZSTD_c_checksumFlag, 1);
    }
    if (!ZSTD_isError(rv)) {
        rv = ZSTD_compress2(cctx, buf, bound, dict->data, dict->size);
    }
    ZSTD_freeCCtx(cctx);

    if (ZSTD_isError(rv)) {
        ap_log_error(APLOG_MARK, APLOG_ERR, 0, s, APLOGNO(30325)
                     "ZstdDczDictionary '%s' could not be compressed: %s",
                     dict->file, ZSTD_getErrorName(rv));
        free(buf);
        return HTTP_INTERNAL_SERVER_ERROR;
    }

    dict->zst = apr_pmemdup(p, buf, rv);
    dict->zst_size = rv;
    free(buf);
    dict->zst_etag = apr_psprintf(p, "\"%.16s-%.8s\"", dict->hex,
                                  ap_md5_binary(p, (const unsigned char *)
                                                dict->zst,
                                                (int) dict->zst_size));
    return OK;
}

static zstd_dcz_cdict_t *dcz_cdict(server_rec *s, zstd_dcz_dict_t *dict,
                                   int level, int gen) {

    zstd_dcz_cdict_t *cd, *slot = NULL;
    ZSTD_compressionParameters params;
    apr_size_t reach;
    int def, need, cap;

    for (cd = dict->cdicts; cd; cd = cd->next) {
        if (cd->cdict && cd->level == level) {
            cd->used = gen;
            return cd;
        }
        if (!cd->cdict) {
            slot = cd;
        }
    }

    params = ZSTD_getCParams(level, 0, dict->size);

    /* The fast levels' own tables reach only the dictionary's tail. */
    if (params.hashLog < ZSTD_DCZ_TABLE_LOG_MIN) {
        params.hashLog = ZSTD_DCZ_TABLE_LOG_MIN;
    }
    if (params.strategy != ZSTD_fast
        && params.chainLog < ZSTD_DCZ_TABLE_LOG_MIN) {
        params.chainLog = ZSTD_DCZ_TABLE_LOG_MIN;
    }
    if (level > 19) {
        params.hashLog = params.hashLog < ZSTD_CAP_HASH_LOG
                         ? params.hashLog : ZSTD_CAP_HASH_LOG;
        params.chainLog = params.chainLog < ZSTD_CAP_CHAIN_LOG
                          ? params.chainLog : ZSTD_CAP_CHAIN_LOG;
    }

    def = ZSTD_getCParams(level, 0, 0).windowLog;
    for (need = 0; ((apr_size_t) 1 << need) < dict->size; need++) {
    }
    /* RFC 9842 section 5: up to 1.25 times the dictionary, at least 8 MiB */
    reach = dict->size + dict->size / 4;
    for (cap = 0; reach >> (cap + 1); cap++) {
    }
    cap = cap < ZSTD_CAP_WINDOW_LOG ? ZSTD_CAP_WINDOW_LOG : cap;
    cap = cap < ZSTD_DCZ_WINDOW_LOG_MAX ? cap : ZSTD_DCZ_WINDOW_LOG_MAX;

    cd = slot;
    if (!cd) {
        cd = apr_pcalloc(dict->pool, sizeof(*cd));
        cd->next = dict->cdicts;
        dict->cdicts = cd;
    }
    cd->dict = dict;
    cd->level = level;
    cd->window_log = need > def ? need : def;
    cd->window_log = cd->window_log < cap ? cd->window_log : cap;
    cd->cdict = ZSTD_createCDict_advanced(dict->data, dict->size,
                                          ZSTD_dlm_byRef, ZSTD_dct_rawContent,
                                          params, ZSTD_defaultCMem);
    if (!cd->cdict) {
        ap_log_error(APLOG_MARK, APLOG_ERR, 0, s, APLOGNO(30327)
                     "ZSTD_createCDict_advanced() failed for "
                     "ZstdDczDictionary '%s' at level %d", dict->file, level);
        return NULL;
    }
    /* With a known length libzstd may copy the CDict into each CCtx. */
    cd->attach = ZSTD_sizeof_CDict(cd->cdict) > ZSTD_DCZ_CDICT_COPY_MAX;
    cd->built = gen;
    cd->used = gen;
    return cd;
}

static void dcz_sweep(server_rec *s, zstd_dcz_keep_t *keep, int gen) {

    zstd_dcz_dict_t **link = &keep->dicts, *dict;
    zstd_dcz_cdict_t *cd;
    apr_size_t total;
    int n;

    while ((dict = *link) != NULL) {
        if (dict->used == gen) {
            for (cd = dict->cdicts; cd; cd = cd->next) {
                if (cd->cdict && cd->used != gen) {
                    ap_log_error(APLOG_MARK, APLOG_INFO, 0, s, APLOGNO(30337)
                                 "Freed the level %d CDict of %"
                                 APR_SIZE_T_FMT " bytes of ZstdDczDictionary "
                                 "'%s'", cd->level,
                                 ZSTD_sizeof_CDict(cd->cdict), dict->file);
                    ZSTD_freeCDict(cd->cdict);
                    cd->cdict = NULL;
                }
            }
            link = &dict->next;
            continue;
        }

        total = 0;
        n = 0;
        for (cd = dict->cdicts; cd; cd = cd->next) {
            if (cd->cdict) {
                total += ZSTD_sizeof_CDict(cd->cdict);
                n++;
                ZSTD_freeCDict(cd->cdict);
            }
        }
        ap_log_error(APLOG_MARK, APLOG_INFO, 0, s, APLOGNO(30339)
                     "Freed ZstdDczDictionary '%s' as this load does not "
                     "use it, with %d CDicts of %" APR_SIZE_T_FMT
                     " bytes in total", dict->file, n, total);
        *link = dict->next;
        apr_pool_destroy(dict->pool);
    }
}

/* Only a file that a server serving dcz names is read. */
static int zstd_check_config(apr_pool_t *pconf, apr_pool_t *plog,
                             apr_pool_t *ptemp, server_rec *main_server) {

    int gen = ap_state_query(AP_SQ_CONFIG_GEN);
    zstd_server_config_t *conf;
    zstd_dcz_dict_t *dict;
    server_rec *s;
    const char *err;

    (void)pconf;
    (void)plog;

    for (s = main_server; s; s = s->next) {
        conf = ap_get_module_config(s->module_config, &zstd_module);
        dict = conf->dcz_dict;
        if (!dcz_serves(s)) {
            continue;
        }
        dict->used = gen;
        if (dict->data) {
            continue;
        }
        err = dcz_read(dict->pool, ptemp, dict->file, 0, &dict->data,
                       &dict->size, &dict->ident);
        if (!err) {
            err = dcz_read(dict->pool, ptemp,
                           apr_pstrcat(ptemp, dict->file, ".br", NULL), 1,
                           &dict->br, &dict->br_size, &dict->br_ident);
        }
        if (err) {
            ap_log_error(APLOG_MARK, APLOG_STARTUP | APLOG_EMERG, 0, NULL,
                         APLOGNO(30343) "Error on line %d of %s: %s",
                         conf->dcz_directive->line_num,
                         conf->dcz_directive->filename, err);
            return HTTP_INTERNAL_SERVER_ERROR;
        }
        if (dict->br) {
            dict->br_etag = apr_psprintf(dict->pool, "\"%.16s-%.8s\"",
                                         dict->hex,
                                         ap_md5_binary(dict->pool,
                                                       (const unsigned char *)
                                                       dict->br,
                                                       (int) dict->br_size));
        }
    }
    return OK;
}

static int dcz_setup(apr_pool_t *p, apr_pool_t *ptemp,
                     server_rec *main_server) {

    zstd_dcz_load_t *load = dcz_load(p);
    zstd_dcz_keep_t *keep = dcz_keep(main_server, ptemp, 0);
    int gen = ap_state_query(AP_SQ_CONFIG_GEN);
    zstd_server_config_t *conf;
    zstd_dcz_dict_t *dict;
    zstd_dcz_cdict_t *cd;
    server_rec *s;
    apr_size_t total;
    const char *br, *kept;
    int i, n, k;

    for (i = 0; i < load->dicts->nelts; i++) {
        dict = APR_ARRAY_IDX(load->dicts, i, zstd_dcz_dict_t *);
        if (dict->used == gen && !dict->zst) {
            if (dcz_compress(dict->pool, main_server, dict) != OK) {
                return HTTP_INTERNAL_SERVER_ERROR;
            }
            dict->built = gen;
        }
    }

    for (s = main_server; s; s = s->next) {
        conf = ap_get_module_config(s->module_config, &zstd_module);
        if (!dcz_serves(s)) {
            /* The sweep below frees a file that no server serves. */
            conf->dcz_dict = NULL;
        }
        else if (!conf->dcz_cdict) {
            conf->dcz_cdict = dcz_cdict(s, conf->dcz_dict,
                                        conf->compression_level, gen);
            if (!conf->dcz_cdict) {
                return HTTP_INTERNAL_SERVER_ERROR;
            }
            conf->dcz_link = apr_psprintf(p, "<%s?h=%.16s>; "
                                          "rel=\"compression-dictionary\"",
                                          conf->dcz_uri ? conf->dcz_uri
                                          : ZSTD_DCZ_DEFAULT_URI,
                                          conf->dcz_dict->hex);
        }
    }

    for (i = 0; i < load->dicts->nelts; i++) {
        dict = APR_ARRAY_IDX(load->dicts, i, zstd_dcz_dict_t *);
        if (dict->used != gen) {
            continue;
        }
        total = 0;
        n = 0;
        k = 0;
        for (cd = dict->cdicts; cd; cd = cd->next) {
            if (cd->cdict && cd->used == gen) {
                total += ZSTD_sizeof_CDict(cd->cdict);
                n++;
                k += cd->built != gen;
            }
        }
        br = dict->br ? apr_psprintf(p, ", br copy '%s.br' of %" APR_SIZE_T_FMT
                                     " bytes", dict->file, dict->br_size)
                      : "";
        kept = dict->built != gen
               ? apr_psprintf(p, "; kept from the previous load: the file "
                              "and %d of %d CDicts", k, n)
               : "";
        ap_log_error(APLOG_MARK, APLOG_NOTICE, 0, main_server, APLOGNO(30329)
                     "ZstdDczDictionary '%s': %" APR_SIZE_T_FMT " bytes, "
                     "SHA-256 %s, %d CDicts of %" APR_SIZE_T_FMT " bytes in "
                     "total%s%s", dict->file, dict->size, dict->hex, n, total,
                     br, kept);
    }

    if (keep) {
        dcz_sweep(main_server, keep, gen);
    }
    return OK;
}

static apr_status_t zstd_post_config(
        apr_pool_t *p, 
        apr_pool_t *plog,
        apr_pool_t *ptemp, 
        server_rec *s
    ) {

    zstd_server_config_t *conf;
    conf = ap_get_module_config(s->module_config, &zstd_module);

    (void)plog;

    /* httpd reads its configuration twice at startup; the first is a check. */
    if (ap_state_query(AP_SQ_MAIN_STATE) != AP_SQ_MS_CREATE_PRE_CONFIG
        && dcz_setup(p, ptemp, s) != OK) {
        return HTTP_INTERNAL_SERVER_ERROR;
    }

    ap_log_error(APLOG_MARK, APLOG_INFO, 0, s, APLOGNO(30307)
                 "mod_zstd cl:%d, wk:%d (v%s, zstd %s)",
                 conf->compression_level,
                 conf->workers,
                 MOD_ZSTD_VERSION,
                 ZSTD_versionString());
    ap_add_version_component(p, "mod_zstd/" MOD_ZSTD_VERSION);
    return OK;
}

static apr_status_t cleanup_ctx_cache(void *data) {

    zstd_ctx_cache_t *cache = data;
    zstd_idle_ctx_t *idle, *next;

#if APR_HAS_THREADS
    /* A prefork child runs this from its SIGTERM handler, which can
     * interrupt this thread inside the lock. The process exits next.
     */
    if (apr_thread_mutex_trylock(cache->mutex) != APR_SUCCESS) {
        return APR_SUCCESS;
    }
#endif
    idle = cache->idle;
    cache->idle = NULL;
    ctx_cache = NULL;
#if APR_HAS_THREADS
    apr_thread_mutex_unlock(cache->mutex);
#endif

    for (; idle; idle = next) {
        next = idle->next;
        ZSTD_freeCCtx(idle->cctx);
        free(idle);
    }
    return APR_SUCCESS;
}

static void zstd_child_init(apr_pool_t *pchild, server_rec *s) {

    zstd_server_config_t *conf =
        ap_get_module_config(s->module_config, &zstd_module);
    zstd_ctx_cache_t *cache;
#if APR_HAS_THREADS
    apr_status_t rv;
#endif

    if (conf->context_cache == 0) {
        return;
    }

    cache = apr_pcalloc(pchild, sizeof(*cache));
    cache->limit = conf->context_cache;
#if APR_HAS_THREADS
    rv = apr_thread_mutex_create(&cache->mutex, APR_THREAD_MUTEX_DEFAULT,
                                 pchild);
    if (rv != APR_SUCCESS) {
        ap_log_error(APLOG_MARK, APLOG_ERR, rv, s, APLOGNO(30345)
                     "ZstdContextCache: cannot create the cache mutex, "
                     "so this child keeps no context");
        return;
    }
#endif
    apr_pool_cleanup_register(pchild, cache, cleanup_ctx_cache,
                              apr_pool_cleanup_null);
    ctx_cache = cache;
}

static void register_hooks(apr_pool_t *p) {

    static const char *const before_cache[] = { "mod_cache.c", NULL };

    (void)p;

    ap_register_output_filter("ZSTD_COMPRESS", compress_filter, NULL,
                              AP_FTYPE_CONTENT_SET);
    ap_hook_pre_config(zstd_pre_config, NULL, NULL, APR_HOOK_MIDDLE);
    ap_hook_check_config(zstd_check_config, NULL, NULL, APR_HOOK_MIDDLE);
    ap_hook_post_config(zstd_post_config, NULL, NULL, APR_HOOK_LAST);
    ap_hook_child_init(zstd_child_init, NULL, NULL, APR_HOOK_MIDDLE);
    /* After every other handler, before the default handler. */
    ap_hook_handler(zstd_static_handler, NULL, NULL,
                    APR_HOOK_REALLY_LAST - 1);
    ap_hook_quick_handler(zstd_dcz_handler, NULL, before_cache,
                          APR_HOOK_FIRST);
}

static const command_rec cmds[] = {

    AP_INIT_TAKE12("ZstdFilterNote", set_filter_note,
                   NULL, RSRC_CONF,
                   "Set a note to report on compression ratio"),
    AP_INIT_TAKE1("ZstdCompressionLevel", set_compression_level,
                  NULL, RSRC_CONF,
                  "Compression level between min and max (higher level means "
                  "better compression but slower)"),
    AP_INIT_TAKE1("ZstdContextCache", set_context_cache,
                  NULL, RSRC_CONF,
                  "Idle compression contexts a child process keeps for "
                  "responses without Content-Length (default 0, none)"),
    AP_INIT_TAKE1("ZstdMinLength", set_min_length,
                  NULL, RSRC_CONF | ACCESS_CONF,
                  "Responses whose Content-Length is below this number of "
                  "bytes are not compressed (default 0)"),
    AP_INIT_TAKE1("ZstdTargetCBlockSize", set_target_cblock_size,
                  NULL, RSRC_CONF | ACCESS_CONF,
                  "Target size in bytes of each compressed block, so a client "
                  "can decode sooner; 0 (default) leaves it to libzstd"),
    AP_INIT_TAKE1("ZstdFirstBlockSize", set_first_block_size,
                  NULL, RSRC_CONF | ACCESS_CONF,
                  "Bytes of input that end the first block, so a client can "
                  "decode the start of the body sooner; 0 (default) is off"),
    AP_INIT_TAKE1("ZstdStatic", set_static,
                  NULL, OR_FILEINFO,
                  "Send FILE.zst for FILE: 'Off' (default), 'On' for clients "
                  "that accept zstd, 'Always' for every client"),
    AP_INIT_TAKE1("ZstdDczDictionary", set_dcz_dictionary,
                  NULL, RSRC_CONF,
                  "A dcz dictionary file whose name holds its SHA-256; "
                  "without one there is no dcz"),
    AP_INIT_TAKE1("ZstdDczDictionaryURI", set_dcz_uri,
                  NULL, RSRC_CONF,
                  "The path the dcz dictionary is served at (default "
                  ZSTD_DCZ_DEFAULT_URI ")"),
    AP_INIT_FLAG("ZstdDcz", ap_set_flag_slot,
                 (void *)APR_OFFSETOF(zstd_dir_config_t, dcz),
                 RSRC_CONF | ACCESS_CONF,
                 "Serve the dcz dictionary (at server level) and use it "
                 "(default On); needs ZstdDczDictionary"),
    AP_INIT_FLAG("ZstdDczOffer", ap_set_flag_slot,
                 (void *)APR_OFFSETOF(zstd_dir_config_t, dcz_offer),
                 RSRC_CONF | ACCESS_CONF,
                 "Offer the dcz dictionary in a Link header where dcz "
                 "applies (default On)"),
    AP_INIT_TAKE1("ZstdAlterETag", set_etag_mode,
                  NULL, RSRC_CONF,
                  "Set how mod_zstd should modify ETag response headers: "
                  "'AddSuffix' (default), 'NoChange', 'Remove'"),
    {NULL}
};

AP_DECLARE_MODULE(zstd) = {
    STANDARD20_MODULE_STUFF,
    create_dir_config,         /* create per-directory config structure */
    merge_dir_config,          /* merge per-directory config structures */
    create_server_config,      /* create per-server config structure */
    merge_server_config,       /* merge per-server config structures */
    cmds,                      /* command apr_table_t */
    register_hooks,            /* register hooks */
#if defined(AP_MODULE_FLAG_NONE)
    AP_MODULE_FLAG_NONE        /* flags */
#endif
};
