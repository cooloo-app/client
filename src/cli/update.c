/* Self-updater for cooloo client binaries using GitHub Releases + SHA256SUMS. */
#ifndef _WIN32
#define _XOPEN_SOURCE 700
#endif

#include "update.h"
#include "cli.h"
#include "machine.h"

#include <ctype.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <wchar.h>
#else
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
#endif

#define DEFAULT_UPDATE_API "https://api.github.com/repos/cooloo-app/client/releases/latest"
#define MAX_JSON_BYTES (1024u * 1024u)
#define MAX_SUMS_BYTES (256u * 1024u)

/* --- Pure C99 SHA-256 (FIPS 180-4) --- */

typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t data[64];
    size_t datalen;
} sha256_ctx;

static uint32_t rotr32(uint32_t x, uint32_t n) { return (x >> n) | (x << (32 - n)); }

static void sha256_transform(sha256_ctx *ctx, const uint8_t block[64])
{
    static const uint32_t k[64] = {
        0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
        0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
        0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
        0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
        0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
        0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
        0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
        0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
    };
    uint32_t m[64], a, b, c, d, e, f, g, h;
    int i;
    for (i = 0; i < 16; ++i) {
        m[i] = ((uint32_t)block[i * 4] << 24) | ((uint32_t)block[i * 4 + 1] << 16) |
               ((uint32_t)block[i * 4 + 2] << 8) | (uint32_t)block[i * 4 + 3];
    }
    for (; i < 64; ++i) {
        uint32_t s0 = rotr32(m[i - 15], 7) ^ rotr32(m[i - 15], 18) ^ (m[i - 15] >> 3);
        uint32_t s1 = rotr32(m[i - 2], 17) ^ rotr32(m[i - 2], 19) ^ (m[i - 2] >> 10);
        m[i] = m[i - 16] + s0 + m[i - 7] + s1;
    }
    a = ctx->state[0]; b = ctx->state[1]; c = ctx->state[2]; d = ctx->state[3];
    e = ctx->state[4]; f = ctx->state[5]; g = ctx->state[6]; h = ctx->state[7];
    for (i = 0; i < 64; ++i) {
        uint32_t S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t temp1 = h + S1 + ch + k[i] + m[i];
        uint32_t S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t temp2 = S0 + maj;
        h = g; g = f; f = e; e = d + temp1;
        d = c; c = b; b = a; a = temp1 + temp2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void sha256_init(sha256_ctx *ctx)
{
    ctx->datalen = 0;
    ctx->bitlen = 0;
    ctx->state[0] = 0x6a09e667u; ctx->state[1] = 0xbb67ae85u;
    ctx->state[2] = 0x3c6ef372u; ctx->state[3] = 0xa54ff53au;
    ctx->state[4] = 0x510e527fu; ctx->state[5] = 0x9b05688cu;
    ctx->state[6] = 0x1f83d9abu; ctx->state[7] = 0x5be0cd19u;
}

static void sha256_update(sha256_ctx *ctx, const uint8_t *data, size_t len)
{
    size_t i;
    for (i = 0; i < len; ++i) {
        ctx->data[ctx->datalen++] = data[i];
        if (ctx->datalen == 64) {
            sha256_transform(ctx, ctx->data);
            ctx->bitlen += 512;
            ctx->datalen = 0;
        }
    }
}

static void sha256_final(sha256_ctx *ctx, uint8_t hash[32])
{
    size_t i = ctx->datalen;
    if (ctx->datalen < 56) {
        ctx->data[i++] = 0x80;
        while (i < 56) ctx->data[i++] = 0x00;
    } else {
        ctx->data[i++] = 0x80;
        while (i < 64) ctx->data[i++] = 0x00;
        sha256_transform(ctx, ctx->data);
        memset(ctx->data, 0, 56);
    }
    ctx->bitlen += (uint64_t)ctx->datalen * 8u;
    ctx->data[63] = (uint8_t)(ctx->bitlen);
    ctx->data[62] = (uint8_t)(ctx->bitlen >> 8);
    ctx->data[61] = (uint8_t)(ctx->bitlen >> 16);
    ctx->data[60] = (uint8_t)(ctx->bitlen >> 24);
    ctx->data[59] = (uint8_t)(ctx->bitlen >> 32);
    ctx->data[58] = (uint8_t)(ctx->bitlen >> 40);
    ctx->data[57] = (uint8_t)(ctx->bitlen >> 48);
    ctx->data[56] = (uint8_t)(ctx->bitlen >> 56);
    sha256_transform(ctx, ctx->data);
    for (i = 0; i < 8; ++i) {
        hash[i * 4] = (uint8_t)(ctx->state[i] >> 24);
        hash[i * 4 + 1] = (uint8_t)(ctx->state[i] >> 16);
        hash[i * 4 + 2] = (uint8_t)(ctx->state[i] >> 8);
        hash[i * 4 + 3] = (uint8_t)(ctx->state[i]);
    }
}

/* --- Error & path helpers --- */

static int fail(const char *code, const char *message)
{
    if (cooloo_machine)
        return machine_error(code, message);
    fprintf(stderr, "cooloo: %s\n", message);
    return 1;
}

static int is_loopback_http(const char *url)
{
    return !strncmp(url, "http://127.0.0.1:", 17) ||
           !strncmp(url, "http://127.0.0.1/", 17) ||
           !strcmp(url, "http://127.0.0.1") ||
           !strncmp(url, "http://localhost:", 17) ||
           !strncmp(url, "http://localhost/", 17) ||
           !strcmp(url, "http://localhost");
}

static int url_allowed(const char *url, int allow_loopback_http)
{
    const unsigned char *p = (const unsigned char *)url;
    if (!url || !*url)
        return 0;
    for (; *p; ++p) {
        if (*p <= 32 || *p == 127)
            return 0;
    }
    if (!strncmp(url, "https://", 8))
        return 1;
    if (allow_loopback_http && is_loopback_http(url))
        return 1;
    return 0;
}

#ifdef _WIN32
static wchar_t *utf8_to_wide(const char *s)
{
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    wchar_t *w;
    if (n <= 0)
        return NULL;
    w = malloc((size_t)n * sizeof *w);
    if (!w)
        return NULL;
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n);
    return w;
}

static char *wide_to_utf8(const wchar_t *w)
{
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    char *s;
    if (n <= 0)
        return NULL;
    s = malloc((size_t)n);
    if (!s)
        return NULL;
    WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL);
    return s;
}

static int append_quoted_wide(wchar_t **buf, size_t *cap, size_t *len, const wchar_t *arg, int need_space)
{
    size_t i, bs = 0, need = wcslen(arg) * 2 + 4 + (size_t)need_space;
    if (*len + need >= *cap) {
        size_t ncap = (*cap ? *cap * 2 : 512) + need;
        wchar_t *nb = realloc(*buf, ncap * sizeof *nb);
        if (!nb)
            return -1;
        *buf = nb;
        *cap = ncap;
    }
    if (need_space)
        (*buf)[(*len)++] = L' ';
    (*buf)[(*len)++] = L'"';
    for (i = 0; arg[i]; ++i) {
        if (arg[i] == L'\\') {
            bs++;
        } else if (arg[i] == L'"') {
            size_t j;
            for (j = 0; j < bs * 2 + 1; ++j)
                (*buf)[(*len)++] = L'\\';
            (*buf)[(*len)++] = L'"';
            bs = 0;
        } else {
            size_t j;
            for (j = 0; j < bs; ++j)
                (*buf)[(*len)++] = L'\\';
            bs = 0;
            (*buf)[(*len)++] = arg[i];
        }
    }
    for (i = 0; i < bs * 2; ++i)
        (*buf)[(*len)++] = L'\\';
    (*buf)[(*len)++] = L'"';
    (*buf)[*len] = L'\0';
    return 0;
}

static FILE *open_utf8(const char *path, const char *mode)
{
    wchar_t *wp = utf8_to_wide(path);
    wchar_t *wm = utf8_to_wide(mode);
    FILE *f = NULL;
    if (wp && wm)
        f = _wfopen(wp, wm);
    free(wp);
    free(wm);
    return f;
}

static void remove_utf8(const char *path)
{
    wchar_t *wp = utf8_to_wide(path);
    if (wp) {
        DeleteFileW(wp);
        free(wp);
    }
}

static int file_exists_utf8(const char *path)
{
    wchar_t *wp = utf8_to_wide(path);
    DWORD attr;
    if (!wp)
        return 0;
    attr = GetFileAttributesW(wp);
    free(wp);
    return attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY);
}
#else
static FILE *open_utf8(const char *path, const char *mode) { return fopen(path, mode); }
static void remove_utf8(const char *path) { (void)unlink(path); }
static int file_exists_utf8(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode);
}
#endif

static int resolve_self_path(char *out, size_t out_sz)
{
    const char *override = getenv("COOLOO_UPDATE_TARGET");
    if (override && *override) {
        if (strlen(override) >= out_sz)
            return -1;
        strcpy(out, override);
        return 0;
    }
#ifdef _WIN32
    {
        wchar_t wpath[32768];
        DWORD n = GetModuleFileNameW(NULL, wpath, 32768);
        char *u8;
        if (!n || n >= 32768)
            return -1;
        u8 = wide_to_utf8(wpath);
        if (!u8 || strlen(u8) >= out_sz) {
            free(u8);
            return -1;
        }
        strcpy(out, u8);
        free(u8);
        return 0;
    }
#elif defined(__APPLE__)
    {
        uint32_t size = 0;
        char *raw, *resolved;
        _NSGetExecutablePath(NULL, &size);
        raw = malloc(size ? size : 1);
        if (!raw || _NSGetExecutablePath(raw, &size)) {
            free(raw);
            return -1;
        }
        resolved = realpath(raw, NULL);
        free(raw);
        if (!resolved || strlen(resolved) >= out_sz) {
            free(resolved);
            return -1;
        }
        strcpy(out, resolved);
        free(resolved);
        return 0;
    }
#else
    {
        ssize_t n = readlink("/proc/self/exe", out, out_sz - 1);
        if (n < 0 || (size_t)n >= out_sz - 1)
            return -1;
        out[n] = '\0';
        return 0;
    }
#endif
}

void cooloo_upgrade_cleanup_old(void)
{
#ifdef _WIN32
    wchar_t wpath[32768];
    DWORD n = GetModuleFileNameW(NULL, wpath, 32768);
    if (n > 0 && n + 5 < 32768) {
        wcscpy(wpath + n, L".old");
        DeleteFileW(wpath);
    }
#endif
}

static const char *default_asset_name(void)
{
    const char *env = getenv("COOLOO_UPDATE_ASSET");
    if (env && *env)
        return env;
#if defined(__APPLE__) && (defined(__aarch64__) || defined(__arm64__))
#ifdef COOLOO_CLI_ONLY
    return "cooloo-cli-darwin-arm64";
#else
    return "cooloo-darwin-arm64";
#endif
#elif defined(_WIN32)
#ifdef COOLOO_CLI_ONLY
    return "cooloo-cli-windows-x86_64.exe";
#else
    return "cooloo-windows-x86_64.exe";
#endif
#else
    return NULL;
#endif
}

static int run_curl_download(const char *url, const char *out_path, const char *accept_header)
{
    char ua[64];
    snprintf(ua, sizeof ua, "User-Agent: cooloo-client/%s", COOLOO_VERSION);

#ifdef _WIN32
    {
        const char *argv_utf8[15];
        int argc_curl = 0, i;
        wchar_t *cmd = NULL;
        size_t cap = 0, len = 0;
        STARTUPINFOW si;
        PROCESS_INFORMATION pi;
        SECURITY_ATTRIBUTES sa;
        HANDLE nul = INVALID_HANDLE_VALUE;
        DWORD exit_code = 1;

        argv_utf8[argc_curl++] = "curl.exe";
        argv_utf8[argc_curl++] = "-fsSL";
        argv_utf8[argc_curl++] = "--connect-timeout";
        argv_utf8[argc_curl++] = "15";
        argv_utf8[argc_curl++] = "--max-time";
        argv_utf8[argc_curl++] = "120";
        if (accept_header) {
            argv_utf8[argc_curl++] = "-H";
            argv_utf8[argc_curl++] = accept_header;
        }
        argv_utf8[argc_curl++] = "-H";
        argv_utf8[argc_curl++] = ua;
        argv_utf8[argc_curl++] = "-o";
        argv_utf8[argc_curl++] = out_path;
        argv_utf8[argc_curl++] = url;
        argv_utf8[argc_curl] = NULL;

        for (i = 0; i < argc_curl; ++i) {
            wchar_t *warg = utf8_to_wide(argv_utf8[i]);
            int rc = warg ? append_quoted_wide(&cmd, &cap, &len, warg, i > 0) : -1;
            free(warg);
            if (rc) {
                free(cmd);
                return -1;
            }
        }

        ZeroMemory(&sa, sizeof sa);
        sa.nLength = sizeof sa;
        sa.bInheritHandle = TRUE;
        nul = CreateFileW(L"NUL", GENERIC_READ | GENERIC_WRITE,
                          FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL);

        ZeroMemory(&si, sizeof si);
        si.cb = sizeof si;
        if (nul != INVALID_HANDLE_VALUE) {
            si.dwFlags = STARTF_USESTDHANDLES;
            si.hStdInput = nul;
            si.hStdOutput = nul;
            si.hStdError = nul;
        }
        ZeroMemory(&pi, sizeof pi);
        if (!CreateProcessW(NULL, cmd, NULL, NULL, nul != INVALID_HANDLE_VALUE,
                            CREATE_NO_WINDOW, NULL, NULL, &si, &pi)) {
            free(cmd);
            if (nul != INVALID_HANDLE_VALUE)
                CloseHandle(nul);
            return -1;
        }
        free(cmd);
        if (nul != INVALID_HANDLE_VALUE)
            CloseHandle(nul);
        WaitForSingleObject(pi.hProcess, INFINITE);
        GetExitCodeProcess(pi.hProcess, &exit_code);
        CloseHandle(pi.hProcess);
        CloseHandle(pi.hThread);
        return exit_code == 0 ? 0 : -1;
    }
#else
    {
        const char *argv_curl[15];
        int argc_curl = 0;
        pid_t pid;
        int status = 0;

        argv_curl[argc_curl++] = "curl";
        argv_curl[argc_curl++] = "-fsSL";
        argv_curl[argc_curl++] = "--connect-timeout";
        argv_curl[argc_curl++] = "15";
        argv_curl[argc_curl++] = "--max-time";
        argv_curl[argc_curl++] = "120";
        if (accept_header) {
            argv_curl[argc_curl++] = "-H";
            argv_curl[argc_curl++] = accept_header;
        }
        argv_curl[argc_curl++] = "-H";
        argv_curl[argc_curl++] = ua;
        argv_curl[argc_curl++] = "-o";
        argv_curl[argc_curl++] = out_path;
        argv_curl[argc_curl++] = url;
        argv_curl[argc_curl] = NULL;

        pid = fork();
        if (pid < 0)
            return -1;
        if (pid == 0) {
            int devnull = open("/dev/null", O_RDWR);
            if (devnull >= 0) {
                dup2(devnull, STDIN_FILENO);
                dup2(devnull, STDOUT_FILENO);
                dup2(devnull, STDERR_FILENO);
                if (devnull > STDERR_FILENO)
                    close(devnull);
            }
            execvp("curl", (char *const *)argv_curl);
            _exit(127);
        }
        while (waitpid(pid, &status, 0) < 0) {
            if (errno != EINTR)
                return -1;
        }
        return (WIFEXITED(status) && WEXITSTATUS(status) == 0) ? 0 : -1;
    }
#endif
}

static char *read_bounded_file(const char *path, size_t max_bytes, size_t *out_len)
{
    FILE *f = open_utf8(path, "rb");
    char *buf;
    size_t used = 0, cap = 4096;
    if (!f)
        return NULL;
    buf = malloc(cap + 1);
    if (!buf) {
        fclose(f);
        return NULL;
    }
    for (;;) {
        size_t n;
        if (used == cap) {
            char *nb;
            if (cap >= max_bytes) {
                free(buf);
                fclose(f);
                return NULL;
            }
            cap *= 2;
            if (cap > max_bytes)
                cap = max_bytes;
            nb = realloc(buf, cap + 1);
            if (!nb) {
                free(buf);
                fclose(f);
                return NULL;
            }
            buf = nb;
        }
        n = fread(buf + used, 1, cap - used, f);
        used += n;
        if (n == 0) {
            if (ferror(f)) {
                free(buf);
                fclose(f);
                return NULL;
            }
            break;
        }
    }
    fclose(f);
    buf[used] = '\0';
    if (out_len)
        *out_len = used;
    return buf;
}

static int sha256_file_hex(const char *path, char hex_out[65])
{
    FILE *f = open_utf8(path, "rb");
    sha256_ctx ctx;
    uint8_t buf[16384], digest[32];
    size_t n, i;
    if (!f)
        return -1;
    sha256_init(&ctx);
    while ((n = fread(buf, 1, sizeof buf, f)) > 0)
        sha256_update(&ctx, buf, n);
    if (ferror(f)) {
        fclose(f);
        return -1;
    }
    fclose(f);
    sha256_final(&ctx, digest);
    for (i = 0; i < 32; ++i)
        sprintf(hex_out + i * 2, "%02x", digest[i]);
    hex_out[64] = '\0';
    return 0;
}

/* --- Minimal bounded JSON release parser --- */

typedef struct {
    const char *p;
} json_cursor;

static void json_skip_ws(json_cursor *c)
{
    while (*c->p == ' ' || *c->p == '\t' || *c->p == '\r' || *c->p == '\n')
        c->p++;
}

static int hex_val(char ch)
{
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
}

static int json_read_string(json_cursor *c, char *out, size_t out_sz)
{
    size_t used = 0;
    json_skip_ws(c);
    if (*c->p != '"')
        return -1;
    c->p++;
    while (*c->p) {
        char ch = *c->p++;
        if (ch == '"') {
            if (out && out_sz)
                out[used < out_sz ? used : out_sz - 1] = '\0';
            return 0;
        }
        if ((unsigned char)ch < 32)
            return -1;
        if (ch == '\\') {
            char esc = *c->p++;
            if (!esc)
                return -1;
            switch (esc) {
            case '"': case '\\': case '/': ch = esc; break;
            case 'b': ch = '\b'; break;
            case 'f': ch = '\f'; break;
            case 'n': ch = '\n'; break;
            case 'r': ch = '\r'; break;
            case 't': ch = '\t'; break;
            case 'u': {
                int h0 = hex_val(c->p[0]), h1 = hex_val(c->p[1]),
                    h2 = hex_val(c->p[2]), h3 = hex_val(c->p[3]);
                unsigned int cp;
                if (h0 < 0 || h1 < 0 || h2 < 0 || h3 < 0)
                    return -1;
                c->p += 4;
                cp = (unsigned int)((h0 << 12) | (h1 << 8) | (h2 << 4) | h3);
                ch = (cp < 0x80u) ? (char)cp : '?';
                break;
            }
            default:
                return -1;
            }
        }
        if (out && out_sz && used + 1 < out_sz)
            out[used++] = ch;
    }
    return -1;
}

static int json_skip_value(json_cursor *c, int depth);

static int json_skip_container(json_cursor *c, char open_ch, char close_ch, int depth)
{
    if (depth > 32)
        return -1;
    json_skip_ws(c);
    if (*c->p != open_ch)
        return -1;
    c->p++;
    json_skip_ws(c);
    if (*c->p == close_ch) {
        c->p++;
        return 0;
    }
    for (;;) {
        if (open_ch == '{') {
            if (json_read_string(c, NULL, 0))
                return -1;
            json_skip_ws(c);
            if (*c->p != ':')
                return -1;
            c->p++;
        }
        if (json_skip_value(c, depth + 1))
            return -1;
        json_skip_ws(c);
        if (*c->p == close_ch) {
            c->p++;
            return 0;
        }
        if (*c->p != ',')
            return -1;
        c->p++;
    }
}

static int json_skip_value(json_cursor *c, int depth)
{
    if (depth > 32)
        return -1;
    json_skip_ws(c);
    if (*c->p == '"')
        return json_read_string(c, NULL, 0);
    if (*c->p == '{')
        return json_skip_container(c, '{', '}', depth);
    if (*c->p == '[')
        return json_skip_container(c, '[', ']', depth);
    if (!strncmp(c->p, "true", 4)) { c->p += 4; return 0; }
    if (!strncmp(c->p, "false", 5)) { c->p += 5; return 0; }
    if (!strncmp(c->p, "null", 4)) { c->p += 4; return 0; }
    if (*c->p == '-' || (*c->p >= '0' && *c->p <= '9')) {
        if (*c->p == '-')
            c->p++;
        if (*c->p < '0' || *c->p > '9')
            return -1;
        while (*c->p >= '0' && *c->p <= '9') c->p++;
        if (*c->p == '.') {
            c->p++;
            if (*c->p < '0' || *c->p > '9') return -1;
            while (*c->p >= '0' && *c->p <= '9') c->p++;
        }
        if (*c->p == 'e' || *c->p == 'E') {
            c->p++;
            if (*c->p == '+' || *c->p == '-') c->p++;
            if (*c->p < '0' || *c->p > '9') return -1;
            while (*c->p >= '0' && *c->p <= '9') c->p++;
        }
        return 0;
    }
    return -1;
}

typedef struct {
    int draft;
    char tag_name[128];
    char version[128];
    char html_url[1024];
    char asset_url[1024];
    char sums_url[1024];
} release_info;

static int parse_asset_object(json_cursor *c, const char *wanted_asset, release_info *info)
{
    char name[256] = {0}, url[1024] = {0};
    json_skip_ws(c);
    if (*c->p != '{')
        return -1;
    c->p++;
    json_skip_ws(c);
    if (*c->p == '}') {
        c->p++;
        return 0;
    }
    for (;;) {
        char key[64];
        if (json_read_string(c, key, sizeof key))
            return -1;
        json_skip_ws(c);
        if (*c->p != ':')
            return -1;
        c->p++;
        json_skip_ws(c);
        if (!strcmp(key, "name") && *c->p == '"') {
            if (json_read_string(c, name, sizeof name))
                return -1;
        } else if (!strcmp(key, "browser_download_url") && *c->p == '"') {
            if (json_read_string(c, url, sizeof url))
                return -1;
        } else {
            if (json_skip_value(c, 2))
                return -1;
        }
        json_skip_ws(c);
        if (*c->p == '}') {
            c->p++;
            break;
        }
        if (*c->p != ',')
            return -1;
        c->p++;
    }
    if (!strcmp(name, wanted_asset) && url[0] && !info->asset_url[0])
        strcpy(info->asset_url, url);
    else if (!strcmp(name, "SHA256SUMS") && url[0] && !info->sums_url[0])
        strcpy(info->sums_url, url);
    return 0;
}

static int parse_release_json(const char *json_text, const char *wanted_asset, release_info *info)
{
    json_cursor cur;
    cur.p = json_text;
    memset(info, 0, sizeof *info);
    strcpy(info->html_url, "https://github.com/cooloo-app/client/releases");
    json_skip_ws(&cur);
    if (*cur.p != '{')
        return -1;
    cur.p++;
    json_skip_ws(&cur);
    if (*cur.p == '}')
        return -1;
    for (;;) {
        char key[64];
        if (json_read_string(&cur, key, sizeof key))
            return -1;
        json_skip_ws(&cur);
        if (*cur.p != ':')
            return -1;
        cur.p++;
        json_skip_ws(&cur);
        if (!strcmp(key, "draft")) {
            if (!strncmp(cur.p, "true", 4)) {
                info->draft = 1;
                cur.p += 4;
            } else if (!strncmp(cur.p, "false", 5)) {
                info->draft = 0;
                cur.p += 5;
            } else {
                return -1;
            }
        } else if (!strcmp(key, "tag_name") && *cur.p == '"') {
            if (json_read_string(&cur, info->tag_name, sizeof info->tag_name))
                return -1;
        } else if (!strcmp(key, "html_url") && *cur.p == '"') {
            if (json_read_string(&cur, info->html_url, sizeof info->html_url))
                return -1;
        } else if (!strcmp(key, "assets") && *cur.p == '[') {
            cur.p++;
            json_skip_ws(&cur);
            if (*cur.p != ']') {
                for (;;) {
                    if (parse_asset_object(&cur, wanted_asset, info))
                        return -1;
                    json_skip_ws(&cur);
                    if (*cur.p == ']') {
                        cur.p++;
                        break;
                    }
                    if (*cur.p != ',')
                        return -1;
                    cur.p++;
                }
            } else {
                cur.p++;
            }
        } else {
            if (json_skip_value(&cur, 1))
                return -1;
        }
        json_skip_ws(&cur);
        if (*cur.p == '}')
            break;
        if (*cur.p != ',')
            return -1;
        cur.p++;
    }
    if (info->draft || !info->tag_name[0])
        return -1;
    {
        const char *v = info->tag_name;
        if (*v == 'v' || *v == 'V')
            v++;
        if (!*v)
            return -1;
        strcpy(info->version, v);
    }
    return 0;
}

/* Compare semantic versions like AppUpdater.compareVersions in Android. */
static int compare_versions(const char *v1, const char *v2)
{
    const char *p1 = v1, *p2 = v2;
    if (*p1 == 'v' || *p1 == 'V') p1++;
    if (*p2 == 'v' || *p2 == 'V') p2++;
    for (;;) {
        unsigned long a = 0, b = 0;
        int has1 = (*p1 && *p1 != '-');
        int has2 = (*p2 && *p2 != '-');
        if (!has1 && !has2)
            return 0;
        if (has1) {
            while (*p1 && *p1 != '.' && *p1 != '-') {
                if (*p1 >= '0' && *p1 <= '9')
                    a = a * 10u + (unsigned long)(*p1 - '0');
                p1++;
            }
            if (*p1 == '.') p1++;
        }
        if (has2) {
            while (*p2 && *p2 != '.' && *p2 != '-') {
                if (*p2 >= '0' && *p2 <= '9')
                    b = b * 10u + (unsigned long)(*p2 - '0');
                p2++;
            }
            if (*p2 == '.') p2++;
        }
        if (a < b) return -1;
        if (a > b) return 1;
    }
}

static int parse_sha256sums(const char *text, const char *asset_name, char out_hex[65])
{
    const char *line = text;
    while (*line) {
        const char *nl = strchr(line, '\n');
        size_t line_len = nl ? (size_t)(nl - line) : strlen(line);
        size_t pos = 0;
        while (pos < line_len && (line[pos] == ' ' || line[pos] == '\t' || line[pos] == '\r'))
            pos++;
        if (pos + 64 < line_len) {
            size_t i;
            int hex_ok = 1;
            for (i = 0; i < 64; ++i) {
                if (hex_val(line[pos + i]) < 0) {
                    hex_ok = 0;
                    break;
                }
            }
            if (hex_ok && (line[pos + 64] == ' ' || line[pos + 64] == '\t')) {
                size_t name_start = pos + 64;
                size_t name_end = line_len;
                const char *base;
                size_t base_len;
                while (name_start < name_end && (line[name_start] == ' ' || line[name_start] == '\t'))
                    name_start++;
                if (name_start < name_end && line[name_start] == '*')
                    name_start++;
                while (name_end > name_start &&
                       (line[name_end - 1] == ' ' || line[name_end - 1] == '\t' || line[name_end - 1] == '\r'))
                    name_end--;
                base = line + name_start;
                base_len = name_end - name_start;
                for (i = 0; i < base_len; ++i) {
                    if (base[i] == '/' || base[i] == '\\') {
                        base = line + name_start + i + 1;
                        base_len = name_end - (name_start + i + 1);
                        i = (size_t)-1;
                    }
                }
                if (base_len == strlen(asset_name) && !strncmp(base, asset_name, base_len)) {
                    for (i = 0; i < 64; ++i)
                        out_hex[i] = (char)tolower((unsigned char)line[pos + i]);
                    out_hex[64] = '\0';
                    return 0;
                }
            }
        }
        if (!nl)
            break;
        line = nl + 1;
    }
    return -1;
}

static int is_python_managed(const char *target_path)
{
    const char *slash = NULL, *p;
    char dir[4096], manifest[4128];
    const char *base;
    size_t dir_len;

    for (p = target_path; *p; ++p) {
        if (*p == '/' || *p == '\\')
            slash = p;
    }
    if (!slash)
        return 0;
    dir_len = (size_t)(slash - target_path);
    if (dir_len == 0 || dir_len + 16 >= sizeof dir)
        return 0;
    memcpy(dir, target_path, dir_len);
    dir[dir_len] = '\0';
    base = dir;
    for (p = dir; *p; ++p) {
        if (*p == '/' || *p == '\\')
            base = p + 1;
    }
    if (strcmp(base, "_bin"))
        return 0;
    if (snprintf(manifest, sizeof manifest, "%s%cmanifest.json", dir, *slash) >= (int)sizeof manifest)
        return 0;
    return file_exists_utf8(manifest);
}

static int build_sibling_temp(const char *target_path, const char *suffix, char *out, size_t out_sz)
{
    int n = snprintf(out, out_sz, "%s%s", target_path, suffix);
    return (n > 0 && (size_t)n < out_sz) ? 0 : -1;
}

static int make_temp_file_path(const char *target_dir_ref, const char *suffix, char *out, size_t out_sz)
{
#ifdef _WIN32
    if (build_sibling_temp(target_dir_ref, suffix, out, out_sz))
        return -1;
    return 0;
#else
    const char *tmp = getenv("TMPDIR");
    (void)target_dir_ref;
    if (!tmp || !*tmp)
        tmp = "/tmp";
    if (snprintf(out, out_sz, "%s/cooloo-up-%ld-%s", tmp, (long)getpid(), suffix) >= (int)out_sz)
        return -1;
    return 0;
#endif
}

static int replace_target_file(const char *part_path, const char *target_path)
{
#ifdef _WIN32
    char old_path[4096];
    wchar_t *wpart, *wtarget, *wold;
    if (build_sibling_temp(target_path, ".old", old_path, sizeof old_path))
        return -1;
    wpart = utf8_to_wide(part_path);
    wtarget = utf8_to_wide(target_path);
    wold = utf8_to_wide(old_path);
    if (!wpart || !wtarget || !wold) {
        free(wpart); free(wtarget); free(wold);
        return -1;
    }
    DeleteFileW(wold);
    if (file_exists_utf8(target_path) && !MoveFileExW(wtarget, wold, MOVEFILE_REPLACE_EXISTING)) {
        free(wpart); free(wtarget); free(wold);
        return -1;
    }
    if (!MoveFileExW(wpart, wtarget, MOVEFILE_REPLACE_EXISTING)) {
        MoveFileExW(wold, wtarget, MOVEFILE_REPLACE_EXISTING);
        free(wpart); free(wtarget); free(wold);
        return -1;
    }
    free(wpart); free(wtarget); free(wold);
    return 0;
#else
    if (chmod(part_path, 0755))
        return -1;
    if (rename(part_path, target_path))
        return -1;
    return 0;
#endif
}

static void print_json_result(const release_info *info, int update_available, int updated)
{
    printf("{\"schema\":1,\"type\":\"result\",\"current_version\":");
    machine_string(COOLOO_VERSION);
    printf(",\"latest_version\":");
    machine_string(info->version);
    printf(",\"tag\":");
    machine_string(info->tag_name);
    printf(",\"update_available\":%s,\"updated\":%s,\"release_url\":",
           update_available ? "true" : "false",
           updated ? "true" : "false");
    machine_string(info->html_url);
    puts("}");
}

int cooloo_cli_upgrade(int argc, char **argv)
{
    int check_only = 0, force = 0, i;
    const char *api_url, *asset_name;
    int allow_loopback;
    char target_path[4096], json_tmp[4096], sums_tmp[4096], part_path[4096];
    char *json_text = NULL, *sums_text = NULL;
    release_info info;
    char expected_sha[65], actual_sha[65];
    int cmp, update_available;

    for (i = 2; i < argc; ++i) {
        if (!strcmp(argv[i], "--check"))
            check_only = 1;
        else if (!strcmp(argv[i], "--force"))
            force = 1;
        else
            return 2;
    }

    asset_name = default_asset_name();
    if (!asset_name)
        return fail("unsupported-platform", "no prebuilt release binary for this platform; set COOLOO_UPDATE_ASSET to override");

    api_url = getenv("COOLOO_UPDATE_API");
    if (!api_url || !*api_url)
        api_url = DEFAULT_UPDATE_API;
    allow_loopback = is_loopback_http(api_url);
    if (!url_allowed(api_url, allow_loopback))
        return fail("invalid-url", "update API URL must use https://");

    if (resolve_self_path(target_path, sizeof target_path))
        return fail("target-path-error", "cannot resolve target executable path");

    if (make_temp_file_path(target_path, ".upgrade-meta.json", json_tmp, sizeof json_tmp) ||
        make_temp_file_path(target_path, ".upgrade-sums.txt", sums_tmp, sizeof sums_tmp) ||
        build_sibling_temp(target_path, ".upgrade.part", part_path, sizeof part_path))
        return fail("target-path-error", "executable path is too long");

    if (run_curl_download(api_url, json_tmp, "Accept: application/vnd.github+json")) {
        remove_utf8(json_tmp);
        return fail("network-error", "failed to fetch latest release metadata");
    }
    json_text = read_bounded_file(json_tmp, MAX_JSON_BYTES, NULL);
    remove_utf8(json_tmp);
    if (!json_text)
        return fail("parse-error", "failed to read release metadata");

    if (parse_release_json(json_text, asset_name, &info)) {
        free(json_text);
        return fail("parse-error", "invalid release metadata");
    }
    free(json_text);

    cmp = compare_versions(info.version, COOLOO_VERSION);
    update_available = cmp > 0;

    if (!update_available && !force) {
        if (cooloo_machine)
            print_json_result(&info, 0, 0);
        else
            printf("cooloo %s is already up to date (latest %s)\n", COOLOO_VERSION, info.tag_name);
        return 0;
    }

    if (check_only) {
        if (cooloo_machine)
            print_json_result(&info, update_available, 0);
        else
            printf("Update available: %s -> %s (%s)\n", COOLOO_VERSION, info.tag_name, info.html_url);
        return 0;
    }

    if (!force && is_python_managed(target_path))
        return fail("managed-by-python",
                    "this binary is managed by Python pip/pipx; run 'pip install --upgrade cooloo' or 'pipx upgrade cooloo' (or pass --force)");

    if (!info.asset_url[0])
        return fail("asset-missing", "release does not contain an artifact for this platform");
    if (!info.sums_url[0])
        return fail("checksum-missing", "release does not contain SHA256SUMS");
    if (!url_allowed(info.asset_url, allow_loopback) || !url_allowed(info.sums_url, allow_loopback))
        return fail("invalid-url", "release asset URL must use https://");

    if (run_curl_download(info.sums_url, sums_tmp, NULL)) {
        remove_utf8(sums_tmp);
        return fail("network-error", "failed to download SHA256SUMS");
    }
    sums_text = read_bounded_file(sums_tmp, MAX_SUMS_BYTES, NULL);
    remove_utf8(sums_tmp);
    if (!sums_text || parse_sha256sums(sums_text, asset_name, expected_sha)) {
        free(sums_text);
        return fail("checksum-missing", "SHA256SUMS does not list this platform artifact");
    }
    free(sums_text);

    remove_utf8(part_path);
    if (run_curl_download(info.asset_url, part_path, NULL)) {
        remove_utf8(part_path);
        return fail("network-error", "failed to download release binary");
    }
    if (sha256_file_hex(part_path, actual_sha) || strcmp(actual_sha, expected_sha)) {
        remove_utf8(part_path);
        return fail("checksum-mismatch", "SHA-256 checksum verification failed; upgrade aborted");
    }

    if (replace_target_file(part_path, target_path)) {
        remove_utf8(part_path);
        return fail("replace-failed", "failed to replace executable (check directory permissions)");
    }

    if (cooloo_machine)
        print_json_result(&info, update_available, 1);
    else
        printf("Upgraded cooloo to %s. Restart cooloo to use the new version.\n", info.tag_name);
    return 0;
}
