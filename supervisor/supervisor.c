#define _GNU_SOURCE
#define _POSIX_C_SOURCE 200809L

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

enum {
    RC_OK = 0,
    RC_ARG = 1,
    RC_CONFIG = 2,
    RC_ACTION = 3,
    RC_TIMEOUT = 4,
    RC_STATE = 5,
    RC_EXITING = 6,
    RC_DENIED = 7
};

#define MAX_NAME 64
#define MAX_LINE 1024
#define LOG_LIMIT (256U * 1024U)

/*
 * Directory layout. There is one root, ROOT_DIR, and everything else is
 * derived from it:
 *   SERVER_DIR = ROOT_DIR/etc/init.d      the service scripts: the merged view
 *                                         of /etc (image plus writable config)
 *   BOOT_DIR   = ROOT_DIR/etc/rc.d        the Sxx/Kxx entries, in the same view
 * On the device only ROOT_DIR/etc exists at run time; the image's own copy of
 * /etc, named etc_ro, is seen only by rcS and the image build.
 * ROOT_DIR is resolved from, lowest priority first: the built-in default
 * below, a compile-time definition (-DROOT_DIR='"/path"'), the environment
 * variable ROOT_DIR, and the --root option.
 */
#define DEFAULT_ROOT_DIR "/usr/java"
#define DEFAULT_BOOT_REL "etc/rc.d"
#define DEFAULT_SERVER_REL "etc/init.d"
#define DEFAULT_STATE_DIR "/tmp/supervisor"
/* PATH for actions when the supervisor itself was started without one. */
#define DEFAULT_ACTION_PATH "/usr/sbin:/usr/bin:/sbin:/bin"
#define DEFAULT_SOCKET_PATH "/tmp/supervisor/control.sock"

#ifdef ROOT_DIR
#define BUILD_ROOT_DIR ROOT_DIR
#else
#define BUILD_ROOT_DIR DEFAULT_ROOT_DIR
#endif

typedef enum {
    T_ONESHOT,
    T_RESPAWN
} ServiceType;

typedef enum {
    M_PARALLEL,
    M_SERIAL
} ServiceMode;

typedef enum {
    IO_INHERIT,
    IO_LOG,
    IO_DISCARD
} IoMode;

typedef enum {
    ST_DISABLED,
    ST_CONFIG,
    ST_STOPPED,
    ST_INITIALIZING,
    ST_INITIALIZED,
    ST_STARTING,
    ST_RUNNING,
    ST_COMPLETED,
    ST_START_FAILED,
    ST_CLEANUP_FAILED,
    ST_RATE_LIMITED,
    ST_STOPPING,
    ST_UNINITIALIZING,
    ST_FAILED,
    ST_ORPHANED
} State;

typedef struct {
    ServiceType type;
    ServiceMode mode;
    int start_order, stop_order;
    unsigned restart_sec, limit_interval, limit_burst, reset_sec;
    unsigned action_timeout, stop_timeout, graceful_timeout, terminate_timeout;
    unsigned kill_timeout, start_timeout;
    IoMode stdout_mode, stderr_mode;
    bool have_start, have_stop, config_ok;
} Config;

typedef struct Service Service;

struct Service {
    char name[MAX_NAME + 1], path[PATH_MAX];
    Config cfg;
    State state;
    bool enabled, duplicate_s, duplicate_k, initialized, cleanup_done;
    int s_order, k_order;
    pid_t pid, pgid;
    uint64_t run_id;
    uint64_t started_ms;
    int last_exit, last_signal;
    char reason[160];
    uint64_t next_restart_ms;
    unsigned backoff_level;
    uint64_t *starts;
    size_t nstarts, capstarts;
};

typedef struct {
    /* Resolved directory layout, see the comment above DEFAULT_ROOT_DIR. */
    char root[PATH_MAX];   /* ROOT_DIR: the image mount point */
    char boot[PATH_MAX];   /* ROOT_DIR/etc/rc.d: holds the Sxx/Kxx entries */
    char server[PATH_MAX]; /* ROOT_DIR/etc/init.d: holds the service scripts */
    char state[PATH_MAX], socket[PATH_MAX];
    char logdir[PATH_MAX];
    bool exiting, degraded;
    bool fatal; /* the supervisor cannot work any more: shut down and exit */
    int lockfd, listenfd, sigpipe[2];
    uint64_t next_run;
    Service *svcs;
    size_t nsvcs;
} App;

typedef struct {
    int fd;
    char buf[MAX_LINE];
    size_t len;
    bool allowed; /* peer is root or the user running the supervisor */
} Client;

static App app;
static Client clients[32];
static volatile sig_atomic_t sig_flags;
static bool scan_had_config_error;

enum {
    F_CHLD = 1,
    F_TERM = 2,
    F_HUP = 4
};

static uint64_t now_ms(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void msleep(unsigned ms)
{
    struct timespec t = {ms / 1000, (long)(ms % 1000) * 1000000};
    while (nanosleep(&t, &t) < 0 && errno == EINTR) {
    }
}

static void set_reason(Service *s, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(s->reason, sizeof s->reason, fmt, ap);
    va_end(ap);
}

static const char *state_name(State s)
{
    static const char *x[] = {"disabled",       "config-error",   "stopped",      "initializing",
                              "initialized",    "starting",       "running",      "completed",
                              "start-failed",   "cleanup-failed", "rate-limited", "stopping",
                              "uninitializing", "failed",         "orphaned"};
    return x[s];
}

static const char *type_name(ServiceType t)
{
    return t == T_RESPAWN ? "respawn" : "oneshot";
}

static void logmsg(const char *level, const Service *s, uint64_t run, pid_t pid, pid_t pgid,
                   const char *action, const char *fmt, ...)
{
    char text[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(text, sizeof text, fmt, ap);
    va_end(ap);
    fprintf(stderr, "[%llu] %s service=%s run_id=%llu action=%s pid=%ld pgid=%ld %s\n",
            (unsigned long long)time(NULL), level, s ? s->name : "-", (unsigned long long)run,
            action ? action : "event", (long)pid, (long)pgid, text);
    fflush(stderr);
}

static void signal_handler(int sig)
{
    int saved = errno;
    if (sig == SIGCHLD) {
        sig_flags |= F_CHLD;
    } else if (sig == SIGTERM || sig == SIGINT) {
        sig_flags |= F_TERM;
    } else if (sig == SIGHUP) {
        sig_flags |= F_HUP;
    }
    if (app.sigpipe[1] >= 0) {
        char c = (char)sig;
        ssize_t written = write(app.sigpipe[1], &c, 1);
        (void)written;
    }
    errno = saved;
}

static bool join_path(char *out, size_t z, const char *a, const char *b)
{
    size_t na = strlen(a), nb = strlen(b);
    if (na == 0 || na + 1 + nb >= z) {
        return false;
    }
    memcpy(out, a, na);
    out[na] = '/';
    memcpy(out + na + 1, b, nb + 1);
    return true;
}

static bool append_suffix(char *out, size_t z, const char *base, const char *suffix)
{
    size_t nb = strlen(base), ns = strlen(suffix);
    if (nb + ns >= z) {
        return false;
    }
    memcpy(out, base, nb);
    memcpy(out + nb, suffix, ns + 1);
    return true;
}

static bool ordered_path(char *out, size_t z, const char *dir, char phase, int order,
                         const char *name)
{
    char leaf[MAX_NAME + 8];
    int n = snprintf(leaf, sizeof leaf, "%c%02d%s", phase, order, name);
    return n >= 0 && (size_t)n < sizeof leaf && join_path(out, z, dir, leaf);
}

static int mkdir_p(const char *p, mode_t mode)
{
    char tmp[PATH_MAX];
    size_t n = strlen(p);
    if (n >= sizeof tmp) {
        return -1;
    }
    memcpy(tmp, p, n + 1);
    for (char *q = tmp + 1; *q; q++) {
        if (*q == '/') {
            *q = 0;
            if (mkdir(tmp, mode) && errno != EEXIST) {
                return -1;
            }
            *q = '/';
        }
    }
    return mkdir(tmp, mode) && errno != EEXIST ? -1 : 0;
}

static bool valid_name(const char *n)
{
    size_t z = strlen(n);
    if (!z || z > 64 || !isalnum((unsigned char)n[0]) || strstr(n, "..")) {
        return false;
    }
    for (size_t i = 0; i < z; i++) {
        if (!(isalnum((unsigned char)n[i]) || n[i] == '_' || n[i] == '-' || n[i] == '.')) {
            return false;
        }
    }
    return true;
}

static char *trim(char *s)
{
    while (*s == ' ' || *s == '\t') {
        s++;
    }
    size_t n = strlen(s);
    while (n && (s[n - 1] == ' ' || s[n - 1] == '\t' || s[n - 1] == '\r' || s[n - 1] == '\n')) {
        s[--n] = 0;
    }
    return s;
}

static bool parse_uint(const char *v, unsigned lo, unsigned hi, unsigned *out)
{
    if (!*v) {
        return false;
    }
    for (const char *p = v; *p; p++) {
        if (*p < '0' || *p > '9') {
            return false;
        }
    }
    errno = 0;
    unsigned long x = strtoul(v, NULL, 10);
    if (errno || x < lo || x > hi) {
        return false;
    }
    *out = (unsigned)x;
    return true;
}

static bool parse_order(const char *v, int *out)
{
    unsigned x;
    if (!parse_uint(v, 0, 99, &x)) {
        return false;
    }
    *out = (int)x;
    return true;
}

static bool is_metadata(char *line, char **kv)
{
    char *p = line;
    while (*p == ' ' || *p == '\t') {
        p++;
    }
    if (*p != '#') {
        return false;
    }
    p++;
    while (*p == ' ' || *p == '\t') {
        p++;
    }
    if (strncmp(p, "supervisor:", 11) != 0) {
        return false;
    }
    /* The key follows the colon directly: "# supervisor:Key=Value". */
    *kv = p + 11;
    return true;
}

static void cfg_defaults(Config *c)
{
    memset(c, 0, sizeof *c);
    c->type = T_ONESHOT;
    c->mode = M_PARALLEL;
    c->restart_sec = 0;
    c->limit_interval = 60;
    c->limit_burst = 5;
    c->reset_sec = 60;
    c->action_timeout = 30;
    c->stop_timeout = 5;
    c->graceful_timeout = 5;
    c->terminate_timeout = 5;
    c->kill_timeout = 1;
    c->start_timeout = 3600;
    c->stdout_mode = IO_INHERIT;
    c->stderr_mode = IO_INHERIT;
    c->start_order = c->stop_order = -1;
}

static bool parse_config(Service *s)
{
    Config c;
    cfg_defaults(&c);
    int fd = open(s->path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) {
        set_reason(s, "cannot read script: %s", strerror(errno));
        return false;
    }
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode)) {
        close(fd);
        set_reason(s, "script is not a regular file");
        return false;
    }
    FILE *f = fdopen(fd, "r");
    if (!f) {
        close(fd);
        set_reason(s, "fdopen failed");
        return false;
    }
    char line[1024];
    bool first = true, header = true, ok = true;
    unsigned lineno = 0;
    unsigned seen = 0;
    bool reset_set = false;
    while (fgets(line, sizeof line, f)) {
        lineno++;
        if (!strchr(line, '\n') && !feof(f)) {
            ok = false;
            set_reason(s, "line %u is too long", lineno);
            break;
        }
        if (first) {
            first = false;
            if (strncmp(line, "#!", 2) != 0) {
                ok = false;
                set_reason(s, "invalid shebang");
            }
            continue;
        }
        if (!header) {
            continue;
        }
        char *kv = NULL;
        if (!is_metadata(line, &kv)) {
            header = false;
            continue;
        }
        char *eq = strchr(kv, '=');
        if (!eq || strchr(eq + 1, '=')) {
            ok = false;
            set_reason(s, "invalid metadata at line %u", lineno);
            break;
        }
        *eq = 0;
        char *key = trim(kv), *val = trim(eq + 1);
        if (!*key || !*val) {
            ok = false;
            set_reason(s, "empty metadata at line %u", lineno);
            break;
        }
        /* Duplicate tracking uses a small local key list, avoiding execution of the script. */
        static const char *keys[] = {"Type",
                                     "Mode",
                                     "Start",
                                     "Stop",
                                     "RestartSec",
                                     "StartLimitIntervalSec",
                                     "StartLimitBurst",
                                     "RespawnResetSec",
                                     "ActionTimeoutSec",
                                     "StopTimeoutSec",
                                     "GracefulTimeoutSec",
                                     "TerminateTimeoutSec",
                                     "KillTimeoutSec",
                                     "StartTimeoutSec",
                                     "Stdout",
                                     "Stderr"};
        bool already = false;
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
            if (!strcmp(key, keys[i])) {
                if (seen & (1u << i)) {
                    already = true;
                }
                seen |= 1u << i;
                break;
            }
        }
        if (already) {
            ok = false;
            set_reason(s, "duplicate metadata key %s", key);
            break;
        }
        if (strcmp(key, "Type") && strcmp(key, "Mode") && strcmp(key, "Start") &&
            strcmp(key, "Stop") && strcmp(key, "RestartSec") &&
            strcmp(key, "StartLimitIntervalSec") && strcmp(key, "StartLimitBurst") &&
            strcmp(key, "RespawnResetSec") && strcmp(key, "ActionTimeoutSec") &&
            strcmp(key, "StopTimeoutSec") && strcmp(key, "GracefulTimeoutSec") &&
            strcmp(key, "TerminateTimeoutSec") && strcmp(key, "KillTimeoutSec") &&
            strcmp(key, "StartTimeoutSec") && strcmp(key, "Stdout") && strcmp(key, "Stderr")) {
            ok = false;
            set_reason(s, "unknown metadata key %s", key);
            break;
        }
        unsigned u;
        if (!strcmp(key, "Type")) {
            if (strcmp(val, "oneshot") && strcmp(val, "respawn")) {
                ok = false;
            } else {
                c.type = !strcmp(val, "respawn") ? T_RESPAWN : T_ONESHOT;
            }
        } else if (!strcmp(key, "Mode")) {
            if (strcmp(val, "parallel") && strcmp(val, "serial")) {
                ok = false;
            } else {
                c.mode = !strcmp(val, "serial") ? M_SERIAL : M_PARALLEL;
            }
        } else if (!strcmp(key, "Start")) {
            if (!parse_order(val, &c.start_order)) {
                ok = false;
            } else {
                c.have_start = true;
            }
        } else if (!strcmp(key, "Stop")) {
            if (!parse_order(val, &c.stop_order)) {
                ok = false;
            } else {
                c.have_stop = true;
            }
        } else if (!strcmp(key, "RestartSec")) {
            if (!parse_uint(val, 0, 86400, &u)) {
                ok = false;
            } else {
                c.restart_sec = u;
            }
        } else if (!strcmp(key, "StartLimitIntervalSec")) {
            if (!parse_uint(val, 1, 86400, &u)) {
                ok = false;
            } else {
                c.limit_interval = u;
            }
        } else if (!strcmp(key, "StartLimitBurst")) {
            if (!parse_uint(val, 1, 1000, &u)) {
                ok = false;
            } else {
                c.limit_burst = u;
            }
        } else if (!strcmp(key, "RespawnResetSec")) {
            if (!parse_uint(val, 1, 86400, &u)) {
                ok = false;
            } else {
                c.reset_sec = u;
                reset_set = true;
            }
        } else if (!strcmp(key, "ActionTimeoutSec")) {
            if (!parse_uint(val, 1, 3600, &u)) {
                ok = false;
            } else {
                c.action_timeout = u;
            }
        } else if (!strcmp(key, "StopTimeoutSec")) {
            if (!parse_uint(val, 1, 3600, &u)) {
                ok = false;
            } else {
                c.stop_timeout = u;
            }
        } else if (!strcmp(key, "GracefulTimeoutSec")) {
            if (!parse_uint(val, 1, 3600, &u)) {
                ok = false;
            } else {
                c.graceful_timeout = u;
            }
        } else if (!strcmp(key, "TerminateTimeoutSec")) {
            if (!parse_uint(val, 1, 3600, &u)) {
                ok = false;
            } else {
                c.terminate_timeout = u;
            }
        } else if (!strcmp(key, "KillTimeoutSec")) {
            if (!parse_uint(val, 1, 60, &u)) {
                ok = false;
            } else {
                c.kill_timeout = u;
            }
        } else if (!strcmp(key, "StartTimeoutSec")) {
            if (!parse_uint(val, 1, 86400, &u)) {
                ok = false;
            } else {
                c.start_timeout = u;
            }
        } else if (!strcmp(key, "Stdout") || !strcmp(key, "Stderr")) {
            IoMode *m = !strcmp(key, "Stdout") ? &c.stdout_mode : &c.stderr_mode;
            if (!strcmp(val, "inherit")) {
                *m = IO_INHERIT;
            } else if (!strcmp(val, "log")) {
                *m = IO_LOG;
            } else if (!strcmp(val, "discard")) {
                *m = IO_DISCARD;
            } else {
                ok = false;
            }
        }
        if (!ok) {
            set_reason(s, "invalid value for %s", key);
            break;
        }
    }
    fclose(f);
    if (!reset_set) {
        c.reset_sec = c.limit_interval;
    }
    if (c.type == T_RESPAWN && c.mode == M_SERIAL) {
        ok = false;
        set_reason(s, "respawn cannot use serial mode");
    }
    if (!ok) {
        return false;
    }
    s->cfg = c;
    return true;
}

static bool trusted_interpreter(const char *p)
{
    if (p[0] != '/') {
        return false;
    }
    const char *dirs[] = {"/bin/",          "/usr/bin/",          "/sbin/", "/usr/sbin/",
                          "/usr/java/bin/", "/usr/java/usr/bin/", NULL};
    for (int i = 0; dirs[i]; i++) {
        if (!strncmp(p, dirs[i], strlen(dirs[i]))) {
            return true;
        }
    }
    return false;
}

static bool check_script(const Service *s)
{
    int fd = open(s->path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) {
        return false;
    }
    struct stat st;
    bool ok = true;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || !(st.st_mode & 0111)) {
        ok = false;
    }
    char line[512] = {0};
    ssize_t n = read(fd, line, sizeof line - 1);
    close(fd);
    if (n < 3 || strncmp(line, "#!", 2) != 0) {
        ok = false;
    }
    char *p = line + 2;
    while (*p == ' ' || *p == '\t') {
        p++;
    }
    char *e = p;
    while (*e && *e != ' ' && *e != '\t' && *e != '\r' && *e != '\n') {
        e++;
    }
    char save = *e;
    *e = 0;
    if (!trusted_interpreter(p)) {
        ok = false;
    }
    struct stat is;
    if (!*p || stat(p, &is) || !S_ISREG(is.st_mode) || access(p, X_OK)) {
        ok = false;
    }
    *e = save;
    if (!ok) {
        return false;
    }
    return true;
}

static Service *find_service(const char *name)
{
    for (size_t i = 0; i < app.nsvcs; i++) {
        if (!strcmp(app.svcs[i].name, name)) {
            return &app.svcs[i];
        }
    }
    return NULL;
}

static Service *get_service(const char *name)
{
    Service *s = find_service(name);
    if (s) {
        return s;
    }
    if (!valid_name(name) || strlen(name) >= sizeof s->name) {
        return NULL;
    }
    Service *p = realloc(app.svcs, (app.nsvcs + 1) * sizeof *p);
    if (!p) {
        return NULL;
    }
    app.svcs = p;
    s = &app.svcs[app.nsvcs++];
    memset(s, 0, sizeof *s);
    snprintf(s->name, sizeof s->name, "%s", name);
    if (!join_path(s->path, sizeof s->path, app.server, name)) {
        app.nsvcs--;
        return NULL;
    }
    cfg_defaults(&s->cfg);
    s->s_order = s->k_order = -1;
    s->state = ST_CONFIG;
    return s;
}

static int cmp_s(const void *a, const void *b)
{
    const Service *x = *(Service **)a, *y = *(Service **)b;
    if (x->s_order != y->s_order) {
        return x->s_order - y->s_order;
    }
    return strcmp(x->name, y->name);
}

static int cmp_k(const void *a, const void *b)
{
    const Service *x = *(Service **)a, *y = *(Service **)b;
    if (x->k_order != y->k_order) {
        return x->k_order - y->k_order;
    }
    return strcmp(x->name, y->name);
}

static bool parse_link_name(const char *n, char *phase, int *ord, char *svc)
{
    if (strlen(n) < 4 || (n[0] != 'S' && n[0] != 'K') || !isdigit((unsigned char)n[1]) ||
        !isdigit((unsigned char)n[2])) {
        return false;
    }
    if (n[3] == 0) {
        return false;
    }
    *phase = n[0];
    *ord = (n[1] - '0') * 10 + n[2] - '0';
    snprintf(svc, MAX_NAME + 1, "%s", n + 3);
    return valid_name(svc);
}

static void reset_scan_state(void)
{
    for (size_t i = 0; i < app.nsvcs; i++) {
        Service *s = &app.svcs[i];
        s->enabled = false;
        s->s_order = s->k_order = -1;
        s->duplicate_s = s->duplicate_k = false;
        s->cfg.config_ok = false;
        s->state = ST_CONFIG;
    }
}

/* Register every regular file in SERVER_DIR that has a valid service name. */
static void scan_scripts(DIR *d)
{
    struct dirent *de;

    while ((de = readdir(d))) {
        char path[PATH_MAX];
        struct stat st;

        if (de->d_name[0] == '.') {
            continue;
        }
        if (!join_path(path, sizeof path, app.server, de->d_name)) {
            continue;
        }
        if (lstat(path, &st)) {
            continue;
        }
        if (S_ISREG(st.st_mode) && valid_name(de->d_name)) {
            get_service(de->d_name);
        }
    }
}

/*
 * Record the Sxx/Kxx entries in BOOT_DIR. An entry enables the service named in
 * it, whatever kind of file it is: a symbolic link (absolute or relative), a
 * hard link, or a plain file. The entry is examined by its own path, with
 * lstat, and its target is never read or joined to a path by hand: the kernel
 * follows relative and absolute links when a path is used. The script that
 * runs is always SERVER_DIR/<name>. A directory is not an entry.
 */
static void scan_links(DIR *d)
{
    struct dirent *de;

    while ((de = readdir(d))) {
        char path[PATH_MAX], svcname[MAX_NAME + 1], phase;
        struct stat st;
        Service *s;
        int order;

        if (de->d_name[0] == '.') {
            continue;
        }
        if (!join_path(path, sizeof path, app.boot, de->d_name)) {
            continue;
        }
        if (lstat(path, &st) || S_ISDIR(st.st_mode)) {
            continue;
        }
        if (!parse_link_name(de->d_name, &phase, &order, svcname)) {
            continue;
        }
        /* find_service, not get_service: an entry without a script must not create a service. */
        s = find_service(svcname);
        if (!s) {
            logmsg("ERROR", NULL, 0, 0, 0, "scan", "entry %s names no service script",
                   de->d_name);
            continue;
        }
        if (phase == 'S') {
            if (s->s_order >= 0) {
                s->duplicate_s = true;
            } else {
                s->s_order = order;
            }
        } else {
            if (s->k_order >= 0) {
                s->duplicate_k = true;
            } else {
                s->k_order = order;
            }
        }
    }
}

static bool scan_services(void)
{
    DIR *sd, *bd;

    scan_had_config_error = false;
    sd = opendir(app.server);
    if (!sd) {
        return false;
    }
    /* A missing BOOT_DIR just means nothing is enabled yet. */
    bd = opendir(app.boot);
    if (!bd && errno != ENOENT) {
        closedir(sd);
        return false;
    }
    reset_scan_state();
    scan_scripts(sd);
    closedir(sd);
    if (bd) {
        scan_links(bd);
        closedir(bd);
    }
    for (size_t i = 0; i < app.nsvcs; i++) {
        Service *s = &app.svcs[i];
        bool safe = check_script(s);
        bool parsed = parse_config(s);
        s->cfg.config_ok = safe && parsed;
        if (!s->cfg.config_ok) {
            s->state = ST_CONFIG;
            set_reason(s, "%s", safe ? s->reason : "script security check failed");
        }
        s->enabled = s->s_order >= 0 && s->k_order >= 0 && !s->duplicate_s && !s->duplicate_k;
        if (!s->cfg.config_ok && s->enabled) {
            scan_had_config_error = true;
        }
        if (!s->enabled && s->cfg.config_ok) {
            s->state = s->pid > 0 ? ST_RUNNING : ST_DISABLED;
        } else if (s->enabled && s->cfg.config_ok) {
            s->state = s->pid > 0 ? ST_RUNNING : (s->initialized ? ST_INITIALIZED : ST_STOPPED);
        } else if (!s->cfg.config_ok) {
            s->state = ST_CONFIG;
        }
        if (s->enabled && (!s->cfg.have_start || !s->cfg.have_stop)) {
            scan_had_config_error = true;
            s->cfg.config_ok = false;
            s->state = ST_CONFIG;
            set_reason(s, "enabled service lacks Start or Stop");
        }
    }
    return true;
}

static Service **ordered(bool k, size_t *n)
{
    Service **a = NULL;
    *n = 0;
    for (size_t i = 0; i < app.nsvcs; i++) {
        Service *s = &app.svcs[i];
        if (s->enabled && s->cfg.config_ok && ((k && s->k_order >= 0) || (!k && s->s_order >= 0))) {
            Service **p = realloc(a, (*n + 1) * sizeof *p);
            if (!p) {
                free(a);
                return NULL;
            }
            a = p;
            a[(*n)++] = s;
        }
    }
    /* qsort() must not be given a null base, even for zero elements. */
    if (*n > 1) {
        qsort(a, *n, sizeof *a, k ? cmp_k : cmp_s);
    }
    return a;
}

static int log_fd(Service *s, bool err)
{
    IoMode mode = err ? s->cfg.stderr_mode : s->cfg.stdout_mode;
    if (mode == IO_DISCARD) {
        return open("/dev/null", O_WRONLY | O_CLOEXEC);
    }
    if (mode == IO_INHERIT) {
        return -1;
    }
    char p[PATH_MAX], leaf[MAX_NAME + 8], old[PATH_MAX];
    if (snprintf(leaf, sizeof leaf, "%s.log", s->name) < 0 ||
        !join_path(p, sizeof p, app.logdir, leaf)) {
        return -1;
    }
    if (mkdir_p(app.logdir, 0755)) {
        return -1;
    }
    struct stat st;
    if (stat(p, &st) == 0 && st.st_size >= LOG_LIMIT) {
        if (append_suffix(old, sizeof old, p, ".1")) {
            (void)rename(p, old);
        }
    }
    int fd = open(p, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    return fd;
}

/* printf into a freshly malloc()ed string; NULL when out of memory. */
static char *env_entry(const char *fmt, ...)
{
    va_list ap, ap2;
    char *out = NULL;
    int n;

    va_start(ap, fmt);
    va_copy(ap2, ap);
    n = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (n >= 0) {
        out = malloc((size_t)n + 1);
        if (out) {
            vsnprintf(out, (size_t)n + 1, fmt, ap2);
        }
    }
    va_end(ap2);
    return out;
}

/*
 * The environment of every action, and so of every process a service starts.
 * It is built from scratch (nothing like LD_PRELOAD leaks in), but carries what
 * the layout needs: ROOT_DIR as resolved by this supervisor, and
 * PATH as the supervisor itself received it (the wrapper has appended the
 * image's directories to it).
 */
static int make_env(const Service *s, const char *action, uint64_t run, pid_t pid, pid_t pgid,
                    const char *reason, char ***out)
{
    char state_dir[PATH_MAX];
    const char *path = getenv("PATH");
    size_t n = 0;

    if (!join_path(state_dir, sizeof state_dir, app.state, s->name)) {
        return -1;
    }
    if (!path || !path[0]) {
        path = DEFAULT_ACTION_PATH;
    }
    char **e = calloc(16, sizeof *e);
    if (!e) {
        return -1;
    }
    e[n++] = env_entry("PATH=%s", path);
    e[n++] = env_entry("IFS= \t\n");
    e[n++] = env_entry("HOME=/");
    e[n++] = env_entry("SHELL=/bin/sh");
    e[n++] = env_entry("ROOT_DIR=%s", app.root);
    e[n++] = env_entry("SUPERVISOR_SERVICE=%s", s->name);
    e[n++] = env_entry("SUPERVISOR_ACTION=%s", action);
    e[n++] = env_entry("SUPERVISOR_RUN_ID=%llu", (unsigned long long)run);
    e[n++] = env_entry("SUPERVISOR_STATE_DIR=%s", state_dir);
    /* Empty, not 0, when no start process is associated: kill 0 would hit a whole group. */
    e[n++] = pid > 0 ? env_entry("SUPERVISOR_PID=%ld", (long)pid) : env_entry("SUPERVISOR_PID=");
    e[n++] =
        pgid > 0 ? env_entry("SUPERVISOR_PGID=%ld", (long)pgid) : env_entry("SUPERVISOR_PGID=");
    e[n++] = env_entry("SUPERVISOR_REASON=%s", reason ? reason : "startup");
    for (size_t i = 0; i < n; i++) {
        if (!e[i]) {
            for (size_t j = 0; j < n; j++) {
                free(e[j]);
            }
            free(e);
            return -1;
        }
    }
    *out = e;
    return 0;
}

static void free_env(char **e)
{
    if (!e) {
        return;
    }
    for (int i = 0; e[i]; i++) {
        free(e[i]);
    }
    free(e);
}

typedef struct {
    pid_t pid;
    uint64_t run;
} Child;

/*
 * The supervisor runs as whoever started it and checks no permissions up front.
 * If the system refuses it the right to keep its own state, it cannot work at
 * all, and failing every action one by one is no help: mark it fatal, and the
 * main loop stops the services and exits.
 */
static void note_state_error(int err, const char *what)
{
    if (err == EACCES || err == EPERM || err == EROFS) {
        logmsg("ERROR", NULL, 0, 0, 0, "fatal", "cannot use %s: %s; exiting", what, strerror(err));
        app.fatal = true;
    }
}

static int spawn_action(Service *s, const char *action, const char *a1, const char *a2,
                        pid_t service_pid, pid_t service_pgid, const char *reason, Child *out,
                        bool group)
{
    if (!check_script(s)) {
        return -1;
    }
    if (mkdir_p(app.state, 0755)) {
        note_state_error(errno, app.state);
        set_reason(s, "cannot create state directory");
        return -1;
    }
    char sd[PATH_MAX];
    if (!join_path(sd, sizeof sd, app.state, s->name)) {
        set_reason(s, "service state path is too long");
        return -1;
    }
    if (mkdir_p(sd, 0755)) {
        note_state_error(errno, sd);
        set_reason(s, "cannot create service state directory");
        return -1;
    }
    char *argv[5];
    int n = 0;
    argv[n++] = s->path;
    argv[n++] = (char *)action;
    if (a1) {
        argv[n++] = (char *)a1;
    }
    if (a2) {
        argv[n++] = (char *)a2;
    }
    argv[n] = NULL;
    char **env = NULL;
    if (make_env(s, action, app.next_run++, service_pid, service_pgid, reason, &env)) {
        return -1;
    }
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t at;
    if (posix_spawn_file_actions_init(&fa)) {
        free_env(env);
        return -1;
    }
    if (posix_spawnattr_init(&at)) {
        posix_spawn_file_actions_destroy(&fa);
        free_env(env);
        return -1;
    }
    int fo = log_fd(s, false), fe = log_fd(s, true);
    if (fo >= 0) {
        posix_spawn_file_actions_adddup2(&fa, fo, STDOUT_FILENO);
    }
    if (fe >= 0) {
        posix_spawn_file_actions_adddup2(&fa, fe, STDERR_FILENO);
    }
    short flags = 0;
    if (group) {
        flags |= POSIX_SPAWN_SETPGROUP;
        if (posix_spawnattr_setpgroup(&at, 0)) {
            posix_spawnattr_destroy(&at);
            posix_spawn_file_actions_destroy(&fa);
            free_env(env);
            if (fo >= 0) {
                close(fo);
            }
            if (fe >= 0) {
                close(fe);
            }
            return -1;
        }
    }
    if (posix_spawnattr_setflags(&at, flags)) {
        posix_spawnattr_destroy(&at);
        posix_spawn_file_actions_destroy(&fa);
        free_env(env);
        if (fo >= 0) {
            close(fo);
        }
        if (fe >= 0) {
            close(fe);
        }
        return -1;
    }
    pid_t pid = 0;
    int rc = posix_spawn(&pid, s->path, &fa, &at, argv, env);
    if (fo >= 0) {
        close(fo);
    }
    if (fe >= 0) {
        close(fe);
    }
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&at);
    free_env(env);
    if (rc) {
        set_reason(s, "spawn %s failed: %s", action, strerror(rc));
        return -1;
    }
    out->pid = pid;
    out->run = app.next_run - 1;
    return 0;
}

static int wait_child(pid_t pid, int *status, uint64_t deadline, bool *timed)
{
    *timed = false;
    for (;;) {
        pid_t r = waitpid(pid, status, WNOHANG);
        if (r == pid) {
            return 0;
        }
        if (r < 0 && errno == ECHILD) {
            return 0;
        }
        if (r < 0 && errno != EINTR) {
            return -1;
        }
        if (now_ms() >= deadline) {
            *timed = true;
            return 0;
        }
        struct pollfd p = {app.sigpipe[0], POLLIN, 0};
        int left = (int)(deadline - now_ms());
        poll(&p, 1, left > 25 ? 25 : left);
        if (p.revents & POLLIN) {
            char b[64];
            while (read(app.sigpipe[0], b, sizeof b) > 0) {
            }
        }
    }
}

static int action(Service *s, const char *name, unsigned timeout, const char *a1, const char *a2,
                  pid_t pid, pid_t pgid, const char *reason, int *status, bool *timeouted)
{
    *timeouted = false;
    Child c;
    if (spawn_action(s, name, a1, a2, pid, pgid, reason, &c, true)) {
        return -1;
    }
    uint64_t end = now_ms() + (uint64_t)timeout * 1000;
    int st = 0;
    if (wait_child(c.pid, &st, end, timeouted) < 0) {
        return -1;
    }
    if (*timeouted) {
        (void)kill(-c.pid, SIGKILL);
        (void)kill(c.pid, SIGKILL);
        (void)waitpid(c.pid, &st, 0);
        return -2;
    }
    *status = st;
    return WIFEXITED(st) && WEXITSTATUS(st) == 0 ? 0 : 1;
}

static void record_exit(Service *s, int st)
{
    if (WIFEXITED(st)) {
        s->last_exit = WEXITSTATUS(st);
        s->last_signal = 0;
    } else if (WIFSIGNALED(st)) {
        s->last_exit = 0;
        s->last_signal = WTERMSIG(st);
    }
}

static void prune_starts(Service *s)
{
    uint64_t n = now_ms(), win = (uint64_t)s->cfg.limit_interval * 1000;
    size_t k = 0;
    for (size_t i = 0; i < s->nstarts; i++) {
        if (n - s->starts[i] < win) {
            s->starts[k++] = s->starts[i];
        }
    }
    s->nstarts = k;
}

static bool can_start(Service *s)
{
    prune_starts(s);
    if (s->nstarts >= s->cfg.limit_burst) {
        return false;
    }
    if (s->nstarts == s->capstarts) {
        size_t cap = s->capstarts ? 2 * s->capstarts : 8;
        uint64_t *p = realloc(s->starts, cap * sizeof *p);
        if (!p) {
            set_reason(s, "cannot allocate start limit history");
            return false;
        }
        s->starts = p;
        s->capstarts = cap;
    }
    return true;
}

static void record_start(Service *s)
{
    if (s->nstarts < s->capstarts) {
        s->starts[s->nstarts++] = now_ms();
    }
}

static void reset_limits(Service *s)
{
    s->nstarts = 0;
    s->backoff_level = 0;
    s->next_restart_ms = 0;
}

static unsigned backoff(Service *s)
{
    unsigned x = 10;
    unsigned n = s->backoff_level ? s->backoff_level : 1;
    while (n > 1 && x < 200) {
        x *= 2;
        n--;
    }
    return x > 200 ? 200 : x;
}

static bool do_uninitial(Service *s, const char *reason)
{
    if (!s->initialized) {
        return true;
    }
    bool preserve_cleanup = s->state == ST_CLEANUP_FAILED;
    s->state = ST_UNINITIALIZING;
    int st;
    bool to = false;
    int r = action(s, "uninitial", s->cfg.action_timeout, NULL, NULL, 0, 0, reason, &st, &to);
    if (r) {
        set_reason(s, to ? "uninitial timeout" : "uninitial failed");
        s->state = preserve_cleanup ? ST_CLEANUP_FAILED : ST_FAILED;
        return false;
    }
    s->initialized = false;
    if (!preserve_cleanup) {
        s->state = ST_STOPPED;
    }
    return true;
}

static bool do_cleanup(Service *s, int st, pid_t start_pid, pid_t start_pgid)
{
    if (s->cleanup_done) {
        return true;
    }
    char a[16], b[16];
    int sig = 0, ex = 0;
    if (WIFEXITED(st)) {
        ex = WEXITSTATUS(st);
    } else if (WIFSIGNALED(st)) {
        sig = WTERMSIG(st);
    }
    snprintf(a, sizeof a, "%d", ex);
    snprintf(b, sizeof b, "%d", sig);
    bool to = false;
    int hs = 0;
    int r = action(s, "cleanup", s->cfg.action_timeout, a, b, start_pid, start_pgid, "cleanup", &hs,
                   &to);
    s->cleanup_done = true;
    if (r) {
        s->state = ST_CLEANUP_FAILED;
        set_reason(s, to ? "cleanup timeout" : "cleanup failed");
        return false;
    }
    return true;
}

static bool wait_until_exit(pid_t pid, int *status, uint64_t deadline)
{
    for (;;) {
        pid_t r = waitpid(pid, status, WNOHANG);
        if (r == pid) {
            return true;
        }
        if (r < 0 && errno == ECHILD) {
            return true;
        }
        if (r < 0 && errno != EINTR) {
            return false;
        }
        if (now_ms() >= deadline) {
            return false;
        }
        msleep(20);
    }
}

static bool terminate_start_group(pid_t pid, pid_t pgid, int *status, unsigned terminate_sec,
                                  unsigned kill_sec)
{
    (void)kill(-pgid, SIGTERM);
    if (wait_until_exit(pid, status, now_ms() + (uint64_t)terminate_sec * 1000)) {
        return true;
    }
    (void)kill(-pgid, SIGKILL);
    return wait_until_exit(pid, status, now_ms() + (uint64_t)kill_sec * 1000);
}

static int start_instance(Service *s, const char *reason)
{
    if (!s->cfg.config_ok || !s->enabled) {
        return RC_CONFIG;
    }
    if (s->pid > 0) {
        return RC_OK;
    }
    if (!can_start(s)) {
        s->state = ST_RATE_LIMITED;
        if (!s->reason[0]) {
            set_reason(s, "start limit reached");
        }
        return RC_STATE;
    }
    s->state = ST_STARTING;
    Child c;
    if (spawn_action(s, "start", NULL, NULL, 0, 0, reason, &c, true)) {
        s->state = ST_START_FAILED;
        return RC_ACTION;
    }
    record_start(s);
    s->pid = c.pid;
    s->pgid = c.pid;
    s->run_id = c.run;
    s->started_ms = now_ms();
    s->cleanup_done = false;
    s->state = ST_RUNNING;
    logmsg("INFO", s, s->run_id, s->pid, s->pgid, "start", "start spawned");
    if (s->cfg.type == T_ONESHOT && s->cfg.mode == M_SERIAL) {
        int st = 0;
        bool to = false;
        if (wait_child(s->pid, &st, s->started_ms + (uint64_t)s->cfg.start_timeout * 1000, &to) <
            0) {
            return RC_ACTION;
        }
        pid_t start_pid = s->pid, start_pgid = s->pgid;
        if (to) {
            bool exited = terminate_start_group(start_pid, start_pgid, &st,
                                                s->cfg.terminate_timeout, s->cfg.kill_timeout);
            s->pid = 0;
            record_exit(s, st);
            s->state = ST_START_FAILED;
            set_reason(s, exited ? "start timeout" : "start process group did not exit");
            (void)do_cleanup(s, st, start_pid, start_pgid);
            (void)do_uninitial(s, "start-timeout");
            s->state = exited ? ST_START_FAILED : ST_ORPHANED;
            return RC_TIMEOUT;
        }
        s->pid = 0;
        record_exit(s, st);
        bool ok = do_cleanup(s, st, start_pid, start_pgid);
        s->state = ok ? ST_COMPLETED : ST_CLEANUP_FAILED;
        if (!ok) {
            (void)do_uninitial(s, "startup");
        }
        return ok ? RC_OK : RC_ACTION;
    }
    return RC_OK;
}

static int initialize_and_start(Service *s, const char *reason)
{
    if (s->initialized) {
        return start_instance(s, reason);
    }
    s->state = ST_INITIALIZING;
    int st;
    bool to, r = action(s, "initial", s->cfg.action_timeout, NULL, NULL, 0, 0, reason, &st, &to);
    if (r) {
        s->state = to ? ST_START_FAILED : ST_START_FAILED;
        set_reason(s, to ? "initial timeout" : "initial failed");
        return to ? RC_TIMEOUT : RC_ACTION;
    }
    s->initialized = true;
    s->state = ST_INITIALIZED;
    int rc = start_instance(s, reason);
    if (rc && s->initialized && !s->pid) {
        State failed_state = s->state;
        do_uninitial(s, reason);
        s->state = (failed_state == ST_CLEANUP_FAILED) ? ST_CLEANUP_FAILED : ST_START_FAILED;
    }
    return rc;
}

static int stop_service(Service *s, const char *reason)
{
    if (!s || !s->cfg.config_ok) {
        return RC_CONFIG;
    }
    if (s->state == ST_STOPPED || s->state == ST_DISABLED ||
        (!s->pid && !s->initialized && !s->next_restart_ms)) {
        return RC_OK;
    }
    s->state = ST_STOPPING;
    s->next_restart_ms = 0;
    pid_t pid = s->pid, pg = s->pgid;
    int st = 0;
    bool have = pid > 0;
    if (have) {
        bool to = false;
        int ar = action(s, "stop", s->cfg.stop_timeout, NULL, NULL, pid, pg, reason, &st, &to);
        uint64_t end = now_ms() + (uint64_t)s->cfg.graceful_timeout * 1000;
        bool exited = false;
        while (!exited && now_ms() < end) {
            pid_t r = waitpid(pid, &st, WNOHANG);
            if (r == pid) {
                exited = true;
                record_exit(s, st);
                break;
            }
            msleep(20);
        }
        if (!exited) {
            kill(-pg, SIGTERM);
            end = now_ms() + (uint64_t)s->cfg.terminate_timeout * 1000;
            while (now_ms() < end) {
                pid_t r = waitpid(pid, &st, WNOHANG);
                if (r == pid) {
                    exited = true;
                    record_exit(s, st);
                    break;
                }
                msleep(20);
            }
        }
        if (!exited) {
            kill(-pg, SIGKILL);
            end = now_ms() + (uint64_t)s->cfg.kill_timeout * 1000;
            while (now_ms() < end) {
                pid_t r = waitpid(pid, &st, WNOHANG);
                if (r == pid) {
                    exited = true;
                    record_exit(s, st);
                    break;
                }
                msleep(20);
            }
            if (!exited) {
                s->state = ST_ORPHANED;
                set_reason(s, "process group did not exit");
                return RC_TIMEOUT;
            }
        }
        s->pid = 0;
        if (ar == RC_TIMEOUT || to) {
            set_reason(s, "stop action timed out");
        }
        if (!do_cleanup(s, st, pid, pg)) {
            return RC_ACTION;
        }
    }
    if (!do_uninitial(s, reason)) {
        return RC_ACTION;
    }
    s->state = ST_STOPPED;
    return RC_OK;
}

static void reap_services(void)
{
    for (size_t i = 0; i < app.nsvcs; i++) {
        Service *s = &app.svcs[i];
        if (s->pid <= 0 || s->state == ST_STOPPING) {
            continue;
        }
        pid_t current_pid = s->pid, current_pgid = s->pgid;
        if (s->cfg.type == T_ONESHOT &&
            now_ms() - s->started_ms >= (uint64_t)s->cfg.start_timeout * 1000) {
            int ts = 0;
            bool exited = terminate_start_group(current_pid, current_pgid, &ts,
                                                s->cfg.terminate_timeout, s->cfg.kill_timeout);
            s->pid = 0;
            record_exit(s, ts);
            s->state = ST_START_FAILED;
            set_reason(s, exited ? "start timeout" : "start process group did not exit");
            (void)do_cleanup(s, ts, current_pid, current_pgid);
            (void)do_uninitial(s, "start-timeout");
            if (!exited) {
                s->state = ST_ORPHANED;
            } else {
                s->state = ST_START_FAILED;
            }
            continue;
        }
        int st = 0;
        pid_t r = waitpid(current_pid, &st, WNOHANG);
        if (r != current_pid) {
            continue;
        }
        record_exit(s, st);
        s->pid = 0;
        uint64_t lived = now_ms() - s->started_ms;
        bool reset = lived >= (uint64_t)s->cfg.reset_sec * 1000;
        logmsg("INFO", s, s->run_id, current_pid, current_pgid, "start",
               "start exited status=%d signal=%d", s->last_exit, s->last_signal);
        if (!do_cleanup(s, st, current_pid, current_pgid)) {
            (void)do_uninitial(s, "cleanup-failed");
            continue;
        }
        if (s->cfg.type == T_ONESHOT) {
            s->state = (WIFEXITED(st) && WEXITSTATUS(st) == 0) ? ST_COMPLETED : ST_START_FAILED;
            if (s->state == ST_START_FAILED) {
                set_reason(s, "start exited with failure");
            }
            continue;
        }
        if (reset) {
            reset_limits(s);
        }
        if (app.exiting || s->state == ST_STOPPING || !s->enabled) {
            (void)do_uninitial(s, "stop");
            continue;
        }
        if (!can_start(s)) {
            s->state = ST_RATE_LIMITED;
            if (!s->reason[0]) {
                set_reason(s, "start limit reached");
            }
            (void)do_uninitial(s, "rate-limit");
            s->state = ST_RATE_LIMITED;
            continue;
        }
        s->backoff_level++;
        unsigned d = backoff(s);
        unsigned base = s->cfg.restart_sec > UINT_MAX / 1000 ? UINT_MAX : s->cfg.restart_sec * 1000;
        s->next_restart_ms = now_ms() + (d > base ? d : base);
        s->state = ST_INITIALIZED;
    }
}

static void scheduled_starts(void)
{
    uint64_t n = now_ms();
    for (size_t i = 0; i < app.nsvcs; i++) {
        Service *s = &app.svcs[i];
        if (s->next_restart_ms && s->next_restart_ms <= n && !app.exiting) {
            s->next_restart_ms = 0;
            int rc = start_instance(s, "respawn");
            if (rc && s->initialized && !s->pid) {
                /*
                 * The respawn could not be started (spawn failure, or the service was
                 * disabled while it waited) and nothing will retry it. Undo `initial`
                 * now instead of leaving what it set up in place with no process behind
                 * it. The state that explains the failure stays visible.
                 */
                State failed_state = s->state;
                if (do_uninitial(s, "respawn-failed")) {
                    s->state = failed_state;
                }
            }
        }
    }
}

/*
 * Check the entry at p, which enable_service() is about to create. An entry of
 * any kind (link, hard link, plain file) already enables the service, so it is
 * left as it is and *exists_good is set. A directory cannot be an entry, so it
 * makes the enable fail.
 */
static bool safe_link_destination(const char *p, bool *exists_good)
{
    struct stat st;
    if (lstat(p, &st)) {
        if (errno == ENOENT) {
            *exists_good = false;
            return true;
        }
        return false;
    }
    if (S_ISDIR(st.st_mode)) {
        return false;
    }
    *exists_good = true;
    return true;
}

/*
 * Make the symbolic link at tmp, an entry for service s in BOOT_DIR. The
 * relative target "../init.d/<name>" is preferred: from BOOT_DIR (etc/rc.d) it
 * is SERVER_DIR/<name>, the same form the image's links use (ENABLE_SERVICES in
 * build.mk). It is kept only when the kernel resolves it to a regular file.
 * Otherwise the link is made absolute, to SERVER_DIR/<name>. The supervisor
 * never reads the target, so either form enables the service.
 */
static bool make_entry_link(const char *tmp, const Service *s)
{
    char rel[MAX_NAME + 16];
    struct stat st;
    if (snprintf(rel, sizeof rel, "../init.d/%s", s->name) < (int)sizeof rel &&
        symlink(rel, tmp) == 0) {
        if (stat(tmp, &st) == 0 && S_ISREG(st.st_mode)) {
            return true;
        }
        (void)unlink(tmp);
    }
    return symlink(s->path, tmp) == 0;
}

/*
 * Create SERVER_DIR/<name>'s Sxx and Kxx entries in BOOT_DIR. See
 * make_entry_link() for the form of the links.
 */
static int enable_service(Service *s)
{
    if (!s || !s->cfg.config_ok || !s->cfg.have_start || !s->cfg.have_stop) {
        return RC_CONFIG;
    }
    char sp[PATH_MAX], kp[PATH_MAX], stmp[PATH_MAX], ktmp[PATH_MAX];
    if (snprintf(sp, sizeof sp, "%s/S%02d%s", app.boot, s->cfg.start_order, s->name) >=
            (int)sizeof sp ||
        snprintf(kp, sizeof kp, "%s/K%02d%s", app.boot, s->cfg.stop_order, s->name) >=
            (int)sizeof kp) {
        return RC_CONFIG;
    }
    if (mkdir_p(app.boot, 0755)) {
        set_reason(s, "cannot create %s: %s", app.boot, strerror(errno));
        return RC_ACTION;
    }
    bool a, b;
    if (!safe_link_destination(sp, &a) || !safe_link_destination(kp, &b)) {
        return RC_CONFIG;
    }
    if (snprintf(stmp, sizeof stmp, "%s/.supervisor.S.%ld", app.boot, (long)getpid()) >=
            (int)sizeof stmp ||
        snprintf(ktmp, sizeof ktmp, "%s/.supervisor.K.%ld", app.boot, (long)getpid()) >=
            (int)sizeof ktmp) {
        return RC_CONFIG;
    }
    bool installed_s = false;
    if (!a && !make_entry_link(stmp, s)) {
        return RC_ACTION;
    }
    if (!b && !make_entry_link(ktmp, s)) {
        if (!a) {
            (void)unlink(stmp);
        }
        return RC_ACTION;
    }
    if (!a && rename(stmp, sp)) {
        (void)unlink(stmp);
        if (!b) {
            (void)unlink(ktmp);
        }
        return RC_ACTION;
    }
    if (!a) {
        installed_s = true;
    }
    if (!b && rename(ktmp, kp)) {
        (void)unlink(ktmp);
        if (installed_s) {
            (void)unlink(sp);
        }
        return RC_ACTION;
    }
    if (!scan_services()) {
        return RC_CONFIG;
    }
    return RC_OK;
}

static int disable_service(Service *s)
{
    if (!s) {
        return RC_ARG;
    }
    char p[PATH_MAX];
    int removed = 0;
    for (int k = 0; k < 2; k++) {
        for (int o = 0; o < 100; o++) {
            if (!ordered_path(p, sizeof p, app.boot, k ? 'K' : 'S', o, s->name)) {
                continue;
            }
            struct stat st;
            if (lstat(p, &st) == 0 && !S_ISDIR(st.st_mode) && unlink(p) == 0) {
                removed++;
            }
        }
    }
    scan_services();
    return removed || !s->enabled ? RC_OK : RC_ACTION;
}

static void response(int fd, const char *id, int rc, const char *state, const char *msg)
{
    char b[2048];
    snprintf(b, sizeof b, "%s %d %s %s\n", id, rc, state ? state : "-", msg ? msg : "-");
    ssize_t written = write(fd, b, strlen(b));
    (void)written;
}

static int do_reload_config(void)
{
    size_t old_n = app.nsvcs;
    Service *backup = old_n ? malloc(old_n * sizeof *backup) : NULL;
    if (old_n && !backup) {
        return RC_ACTION;
    }
    if (old_n) {
        memcpy(backup, app.svcs, old_n * sizeof *backup);
    }
    bool ok = scan_services();
    if (!ok || scan_had_config_error) {
        if (app.nsvcs > old_n) {
            for (size_t i = old_n; i < app.nsvcs; i++) {
                free(app.svcs[i].starts);
            }
        }
        Service *p = old_n ? realloc(app.svcs, old_n * sizeof *p) : NULL;
        if (old_n && p) {
            app.svcs = p;
        } else if (!old_n) {
            free(app.svcs);
            app.svcs = NULL;
        }
        if (old_n) {
            memcpy(app.svcs, backup, old_n * sizeof *backup);
        }
        app.nsvcs = old_n;
        free(backup);
        app.degraded = true;
        return RC_CONFIG;
    }
    for (size_t i = 0; i < app.nsvcs; i++) {
        Service *s = &app.svcs[i];
        if (s->pid > 0) {
            s->state = ST_RUNNING;
        } else if (s->initialized && s->state != ST_CONFIG) {
            s->state = ST_INITIALIZED;
        }
    }
    app.degraded = false;
    free(backup);
    return RC_OK;
}

static void status_line(Service *s, char *out, size_t z)
{
    snprintf(out, z,
             "%s type=%s state=%s run_id=%llu pid=%ld pgid=%ld start_count=%zu window_start=%llu "
             "next_restart=%llu last_exit=%d last_signal=%d reason=%s",
             s->name, type_name(s->cfg.type), state_name(s->state), (unsigned long long)s->run_id,
             (long)s->pid, (long)s->pgid, s->nstarts,
             (unsigned long long)(s->nstarts ? s->starts[0] : 0),
             (unsigned long long)s->next_restart_ms, s->last_exit, s->last_signal,
             s->reason[0] ? s->reason : "-");
}

/* What `help COMMAND` says. One table for the daemon and for the systemctl client. */
static const struct {
    const char *name, *text;
} help_topics[] = {
    {"enable", "enable SERVICE: create its Sxx/Kxx links so that it starts with the supervisor"},
    {"disable", "disable SERVICE: remove its links (a running service is not stopped)"},
    {"start", "start SERVICE: initialise and start it"},
    {"stop", "stop SERVICE: stop it, then clean up"},
    {"restart", "restart SERVICE: stop it, then start it again"},
    {"reload", "reload SERVICE: run its reload action, or start it if it is not running"},
    {"status", "status SERVICE: show its state"},
    {"reload-config", "reload-config: re-read the service scripts and links"},
    {"help", "help [COMMAND]: show this help"},
};

static const char *help_topic(const char *name)
{
    for (size_t i = 0; i < sizeof help_topics / sizeof help_topics[0]; i++) {
        if (!strcmp(help_topics[i].name, name)) {
            return help_topics[i].text;
        }
    }
    return NULL;
}

static bool is_help_command(const char *cmd)
{
    return !strcmp(cmd, "help") || !strcmp(cmd, "-h") || !strcmp(cmd, "--help");
}

static void handle_request(int fd, char *line, bool allowed)
{
    char *save = NULL, *id = strtok_r(line, " \t\r\n", &save),
         *cmd = strtok_r(NULL, " \t\r\n", &save), *arg = strtok_r(NULL, " \t\r\n", &save);
    if (!allowed) {
        response(fd, id ? id : "-", RC_DENIED, "-",
                 "permission denied: only root and the user running the supervisor may do this");
        return;
    }
    if (!id || !cmd) {
        response(fd, id ? id : "-", RC_ARG, "-", "invalid request");
        return;
    }
    if (is_help_command(cmd)) {
        if (arg && !help_topic(arg)) {
            response(fd, id, RC_ARG, "-", "unknown help topic");
            return;
        }
        response(fd, id, RC_OK, "running",
                 arg ? help_topic(arg)
                     : "help: enable disable start stop restart reload reload-config status help");
        return;
    }
    if (app.exiting) {
        response(fd, id, RC_EXITING, "stopping", "supervisor is exiting");
        return;
    }
    if (!strcmp(cmd, "reload-config")) {
        int r = do_reload_config();
        response(fd, id, r, r == RC_OK ? "running" : "degraded",
                 r == RC_OK ? "configuration reloaded" : "configuration reload failed");
        return;
    }
    if (!strcmp(cmd, "status")) {
        Service *s = arg ? find_service(arg) : NULL;
        if (!s) {
            response(fd, id, RC_ARG, "-", "service not found");
            return;
        }
        char b[1024];
        status_line(s, b, sizeof b);
        response(fd, id, RC_OK, state_name(s->state), b);
        return;
    }
    if (!arg || strtok_r(NULL, " \t\r\n", &save)) {
        response(fd, id, RC_ARG, "-", "expected one service name");
        return;
    }
    Service *s = find_service(arg);
    int r = RC_OK;
    if (!s) {
        response(fd, id, RC_ARG, "-", "service not found");
        return;
    }
    if (!strcmp(cmd, "enable")) {
        r = enable_service(s);
    } else if (!strcmp(cmd, "disable")) {
        r = disable_service(s);
    } else if (!strcmp(cmd, "start")) {
        reset_limits(s);
        r = initialize_and_start(s, "startup");
    } else if (!strcmp(cmd, "stop")) {
        r = stop_service(s, "stop");
    } else if (!strcmp(cmd, "restart")) {
        r = stop_service(s, "restart");
        if (r == RC_OK) {
            reset_limits(s);
            r = initialize_and_start(s, "restart");
        }
    } else if (!strcmp(cmd, "reload")) {
        if (s->pid > 0) {
            int st;
            bool to = false;
            r = action(s, "reload", s->cfg.action_timeout, NULL, NULL, s->pid, s->pgid, "reload",
                       &st, &to);
            if (to) {
                r = RC_TIMEOUT;
            } else if (r) {
                r = RC_ACTION;
            }
        } else {
            reset_limits(s);
            r = initialize_and_start(s, "reload");
        }
    } else {
        response(fd, id, RC_ARG, "-", "unknown command");
        return;
    }
    response(fd, id, r, state_name(s->state), r == RC_OK ? "ok" : s->reason);
}

static int setup_socket(void)
{
    unlink(app.socket);
    app.listenfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (app.listenfd < 0) {
        return -1;
    }
    struct sockaddr_un a;
    memset(&a, 0, sizeof a);
    a.sun_family = AF_UNIX;
    if (strlen(app.socket) >= sizeof a.sun_path) {
        return -1;
    }
    strcpy(a.sun_path, app.socket);
    /* Owner only: root, who ignores file modes anyway, and the user running us. */
    mode_t old_umask = umask(077);
    int bad = bind(app.listenfd, (struct sockaddr *)&a, sizeof a);
    umask(old_umask);
    if (bad || chmod(app.socket, 0600) || listen(app.listenfd, 16)) {
        return -1;
    }
    fcntl(app.listenfd, F_SETFL, fcntl(app.listenfd, F_GETFL, 0) | O_NONBLOCK);
    return 0;
}

static void close_clients(void)
{
    for (size_t i = 0; i < sizeof clients / sizeof clients[0]; i++) {
        if (clients[i].fd >= 0) {
            close(clients[i].fd);
            clients[i].fd = -1;
        }
    }
}

/*
 * Only root and the user the supervisor runs as may give it orders. The file
 * mode of the socket already says so; this also checks the credentials the
 * kernel recorded for the connection, so it holds if the socket was put
 * somewhere with looser permissions.
 */
static bool peer_allowed(int fd)
{
    struct ucred cred;
    socklen_t len = sizeof cred;

    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &len) != 0) {
        return false;
    }
    return cred.uid == 0 || cred.uid == geteuid();
}

static void process_clients(void)
{
    for (size_t i = 0; i < sizeof clients / sizeof clients[0]; i++) {
        Client *c = &clients[i];
        if (c->fd < 0) {
            continue;
        }
        ssize_t n = read(c->fd, c->buf + c->len, sizeof c->buf - c->len - 1);
        if (n > 0) {
            c->len += n;
            c->buf[c->len] = 0;
            char *nl = strchr(c->buf, '\n');
            if (nl) {
                *nl = 0;
                handle_request(c->fd, c->buf, c->allowed);
                close(c->fd);
                c->fd = -1;
            }
        } else if (n == 0) {
            close(c->fd);
            c->fd = -1;
        } else if (errno != EAGAIN && errno != EINTR) {
            close(c->fd);
            c->fd = -1;
        }
    }
}

static void accept_clients(void)
{
    for (;;) {
        int fd = accept4(app.listenfd, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
        if (fd < 0) {
            if (errno == EAGAIN || errno == EINTR) {
                return;
            }
            return;
        }
        bool put = false;
        for (size_t i = 0; i < sizeof clients / sizeof clients[0]; i++) {
            if (clients[i].fd < 0) {
                clients[i].fd = fd;
                clients[i].len = 0;
                clients[i].allowed = peer_allowed(fd);
                put = true;
                break;
            }
        }
        if (!put) {
            close(fd);
        }
    }
}

static int cmp_shutdown(const void *a, const void *b)
{
    const Service *x = *(Service **)a, *y = *(Service **)b;
    if (x->cfg.stop_order != y->cfg.stop_order) {
        return x->cfg.stop_order - y->cfg.stop_order;
    }
    return strcmp(x->name, y->name);
}

static void shutdown_all(void)
{
    app.exiting = true;
    Service **a = NULL;
    size_t n = 0;
    for (size_t i = 0; i < app.nsvcs; i++) {
        Service *s = &app.svcs[i];
        if (s->cfg.config_ok && (s->initialized || s->pid > 0 || s->next_restart_ms)) {
            Service **p = realloc(a, (n + 1) * sizeof *p);
            if (p) {
                a = p;
                a[n++] = s;
            }
        }
    }
    if (n > 1) {
        qsort(a, n, sizeof *a, cmp_shutdown);
    }
    for (size_t i = 0; i < n; i++) {
        stop_service(a[i], "shutdown");
    }
    free(a);
    close_clients();
    if (app.listenfd >= 0) {
        close(app.listenfd);
        unlink(app.socket);
    }
    if (app.lockfd >= 0) {
        flock(app.lockfd, LOCK_UN);
        close(app.lockfd);
    }
}

static void usage(const char *p)
{
    printf("Usage: %s [options]\n"
           "\n"
           "Directory options. ROOT_DIR is resolved from, lowest priority first: built-in\n"
           "default, compile-time definition, environment variable, command line.\n"
           "  --root DIR      image mount point              ROOT_DIR    [%s]\n"
           "The service scripts are read from ROOT_DIR/%s and the Sxx/Kxx links are\n"
           "kept in ROOT_DIR/%s. The path must be absolute.\n"
           "\n"
           "Started through a hard link named systemctl, this binary is instead the\n"
           "control client: systemctl COMMAND [SERVICE] (see systemctl help).\n"
           "\n"
           "Other options:\n"
           "  --state DIR        runtime state directory     [%s]\n"
           "  --socket PATH      control socket              [%s]\n"
           "  help, -h, --help   show this help and exit\n",
           p, BUILD_ROOT_DIR, DEFAULT_SERVER_REL, DEFAULT_BOOT_REL,
           DEFAULT_STATE_DIR, DEFAULT_SOCKET_PATH);
}

/* Values given on the command line; NULL means "not given". */
typedef struct {
    const char *root, *state, *socket;
} CliOptions;

/* One directory setting and everything needed to resolve it. */
typedef struct {
    char *dst;
    size_t size;
    const char *what;     /* used in error messages */
    const char *cli;      /* command-line value */
    const char *env_name; /* environment variable name */
    const char *built_in; /* compile-time value or built-in default; NULL when derived */
    const char *base;     /* derive from this resolved directory ... */
    const char *rel;      /* ... plus this relative path */
} PathSetting;

static int copy_string(char *dst, size_t size, const char *what, const char *value)
{
    size_t n = strlen(value);

    if (n >= size) {
        fprintf(stderr, "%s is too long\n", what);
        return -1;
    }
    memcpy(dst, value, n + 1);
    return 0;
}

static int option_value(int ac, char **av, int *i, const char **out)
{
    if (*i + 1 >= ac) {
        fprintf(stderr, "option %s requires a value\n", av[*i]);
        return -1;
    }
    *out = av[++*i];
    return 0;
}

static int parse_cli(int ac, char **av, CliOptions *cli)
{
    for (int i = 1; i < ac; i++) {
        const char *a = av[i];
        int rc;

        if (!strcmp(a, "help") || !strcmp(a, "--help") || !strcmp(a, "-h")) {
            usage(av[0]);
            exit(0);
        } else if (!strcmp(a, "--root")) {
            rc = option_value(ac, av, &i, &cli->root);
        } else if (!strcmp(a, "--state")) {
            rc = option_value(ac, av, &i, &cli->state);
        } else if (!strcmp(a, "--socket")) {
            rc = option_value(ac, av, &i, &cli->socket);
        } else {
            fprintf(stderr, "unknown option: %s\n", a);
            return -1;
        }
        if (rc) {
            return -1;
        }
    }
    return 0;
}

/*
 * Pick the highest-priority explicit value: command line, then environment,
 * then the compile-time value. An empty environment variable counts as unset.
 * Returns NULL when none of them is set.
 */
static const char *pick_setting(const PathSetting *ps)
{
    const char *env;

    if (ps->cli) {
        return ps->cli;
    }
    env = getenv(ps->env_name);
    if (env && env[0]) {
        return env;
    }
    if (ps->built_in && ps->built_in[0]) {
        return ps->built_in;
    }
    return NULL;
}

static int resolve_path(const PathSetting *ps)
{
    const char *v = pick_setting(ps);

    if (v) {
        if (v[0] != '/') {
            fprintf(stderr, "%s must be an absolute path: \"%s\"\n", ps->what, v);
            return -1;
        }
        return copy_string(ps->dst, ps->size, ps->what, v);
    }
    if (!ps->base) {
        fprintf(stderr, "%s is not set\n", ps->what);
        return -1;
    }
    if (!join_path(ps->dst, ps->size, ps->base, ps->rel)) {
        fprintf(stderr, "%s is too long\n", ps->what);
        return -1;
    }
    return 0;
}

static int options(int ac, char **av)
{
    CliOptions cli;

    memset(&cli, 0, sizeof cli);
    if (parse_cli(ac, av, &cli)) {
        return -1;
    }

    const PathSetting root = {app.root, sizeof app.root, "root (--root, ROOT_DIR)", cli.root,
                              "ROOT_DIR", BUILD_ROOT_DIR, NULL, NULL};
    if (resolve_path(&root)) {
        return -1;
    }
    /* The two directories below the root; they have no settings of their own. */
    if (!join_path(app.boot, sizeof app.boot, app.root, DEFAULT_BOOT_REL) ||
        !join_path(app.server, sizeof app.server, app.root, DEFAULT_SERVER_REL)) {
        fprintf(stderr, "root is too long: \"%s\"\n", app.root);
        return -1;
    }

    if (copy_string(app.state, sizeof app.state, "state (--state)",
                    cli.state ? cli.state : DEFAULT_STATE_DIR) ||
        copy_string(app.socket, sizeof app.socket, "socket (--socket)",
                    cli.socket ? cli.socket : DEFAULT_SOCKET_PATH)) {
        return -1;
    }
    return 0;
}

/*
 * systemctl mode. The image ships this binary twice, as sbin/supervisor and
 * as a hard link sbin/systemctl; the name it was started under decides
 * whether it is the daemon or the control client. The client sends one
 * request line to the daemon's socket, prints the answer and exits with the
 * request's result code.
 */

static bool invoked_as(const char *argv0, const char *name)
{
    const char *base = strrchr(argv0, '/');

    base = base ? base + 1 : argv0;
    return !strcmp(base, name);
}

static void systemctl_usage(FILE *out)
{
    fprintf(out,
            "Usage: systemctl [--socket PATH] COMMAND [SERVICE]\n"
            "\n"
            "Commands:\n"
            "  enable|disable|start|stop|restart|reload|status SERVICE\n"
            "  reload-config        re-read the service scripts\n"
            "  help [COMMAND]\n"
            "\n"
            "The exit status is the result code of the request: 0 success, 1 bad\n"
            "request, 2 configuration error, 3 action failed, 4 timeout, 5 not allowed in\n"
            "the current state, 6 supervisor unreachable or shutting down, 7 permission denied.\n"
            "Only root and the user running the supervisor may give orders; help is for anybody\n"
            "and is answered here, without contacting the supervisor.\n"
            "The socket defaults to %s.\n",
            DEFAULT_SOCKET_PATH);
}

/* `help [COMMAND]`, answered locally: it needs no socket, so any user can run it. */
static int systemctl_help(const char *topic)
{
    if (!topic) {
        systemctl_usage(stdout);
        return RC_OK;
    }
    const char *text = help_topic(topic);

    if (!text) {
        fprintf(stderr, "systemctl: no help for \"%s\"\n", topic);
        return RC_ARG;
    }
    printf("systemctl %s\n", text);
    return RC_OK;
}

static int systemctl_connect(const char *path)
{
    struct sockaddr_un addr;
    size_t n = strlen(path);
    int fd;

    if (n >= sizeof addr.sun_path) {
        errno = ENAMETOOLONG;
        return -1;
    }
    fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        return -1;
    }
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, n + 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr)) {
        int saved = errno;

        close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

/* Send all of buf; false on error. MSG_NOSIGNAL: a dead daemon is an error, not SIGPIPE. */
static bool send_all(int fd, const char *buf, size_t len)
{
    while (len > 0) {
        ssize_t n = send(fd, buf, len, MSG_NOSIGNAL);

        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        buf += n;
        len -= (size_t)n;
    }
    return true;
}

/* Read the one-line answer into out (NUL-terminated, newline removed). */
static bool read_answer(int fd, char *out, size_t size)
{
    size_t len = 0;

    while (len + 1 < size) {
        ssize_t n = read(fd, out + len, size - 1 - len);

        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            break;
        }
        len += (size_t)n;
        if (memchr(out, '\n', len)) {
            break;
        }
    }
    out[len] = '\0';
    char *nl = strchr(out, '\n');

    if (nl) {
        *nl = '\0';
    }
    return len > 0;
}

static int systemctl_main(int ac, char **av)
{
    const char *sock = DEFAULT_SOCKET_PATH;
    const char *cmd = NULL, *arg = NULL;
    char req[256], answer[4096];
    int fd;

    for (int i = 1; i < ac; i++) {
        if (!strcmp(av[i], "-h") || !strcmp(av[i], "--help")) {
            systemctl_usage(stdout);
            return RC_OK;
        } else if (!strcmp(av[i], "--socket")) {
            if (++i >= ac) {
                fprintf(stderr, "systemctl: --socket requires a value\n");
                return RC_ARG;
            }
            sock = av[i];
        } else if (!cmd) {
            cmd = av[i];
        } else if (!arg) {
            arg = av[i];
        } else {
            fprintf(stderr, "systemctl: too many arguments\n");
            return RC_ARG;
        }
    }
    if (!cmd) {
        systemctl_usage(stderr);
        return RC_ARG;
    }
    /* The wire format is whitespace separated, so reject anything that could split it. */
    if (!valid_name(cmd) || (arg && !valid_name(arg))) {
        fprintf(stderr, "systemctl: invalid command or service name\n");
        return RC_ARG;
    }
    if (is_help_command(cmd)) {
        return systemctl_help(arg);
    }
    if (snprintf(req, sizeof req, "%ld %s%s%s\n", (long)getpid(), cmd, arg ? " " : "",
                 arg ? arg : "") >= (int)sizeof req) {
        fprintf(stderr, "systemctl: request too long\n");
        return RC_ARG;
    }

    fd = systemctl_connect(sock);
    if (fd < 0) {
        fprintf(stderr, "systemctl: cannot reach the supervisor at %s: %s\n", sock,
                strerror(errno));
        /* Not allowed to open the socket: only root and the supervisor's own user may. */
        return (errno == EACCES || errno == EPERM) ? RC_DENIED : RC_EXITING;
    }
    if (!send_all(fd, req, strlen(req)) || !read_answer(fd, answer, sizeof answer)) {
        fprintf(stderr, "systemctl: no answer from the supervisor\n");
        close(fd);
        return RC_EXITING;
    }
    close(fd);

    /* The answer is "<id> <result-code> <state> <message>". */
    char *save = NULL;
    (void)strtok_r(answer, " ", &save);
    char *rc_text = strtok_r(NULL, " ", &save);
    char *state = strtok_r(NULL, " ", &save);
    char *message = save ? save : "";
    char *end = NULL;
    long rc = rc_text ? strtol(rc_text, &end, 10) : -1;

    if (!rc_text || *end != '\0' || rc < 0 || rc > RC_DENIED || !state) {
        fprintf(stderr, "systemctl: unexpected answer from the supervisor\n");
        return RC_ACTION;
    }
    if (rc == RC_OK) {
        printf("%s\n", message);
    } else {
        fprintf(stderr, "systemctl: %s [%s]\n", message, state);
    }
    return (int)rc;
}

int main(int ac, char **av)
{
    if (ac > 0 && invoked_as(av[0], "systemctl")) {
        return systemctl_main(ac, av);
    }
    memset(&app, 0, sizeof app);
    app.lockfd = app.listenfd = -1;
    app.sigpipe[0] = app.sigpipe[1] = -1;
    for (size_t i = 0; i < sizeof clients / sizeof clients[0]; i++) {
        clients[i].fd = -1;
    }
    if (options(ac, av)) {
        return 1;
    }
    /*
     * Service actions run in "/". The supervisor sits there and every child
     * inherits the directory. (posix_spawn_file_actions_addchdir_np would do
     * it per child, but it is glibc 2.29+, and the device has glibc 2.26.)
     * All the paths given to the supervisor are absolute, so this does not
     * affect them.
     */
    if (chdir("/")) {
        fprintf(stderr, "cannot change to /: %s\n", strerror(errno));
        return 1;
    }
    logmsg("INFO", NULL, 0, 0, 0, "config",
           "root=%s boot=%s server=%s state=%s socket=%s", app.root, app.boot, app.server,
           app.state, app.socket);
    if (mkdir_p(app.state, 0755)) {
        fprintf(stderr, "cannot create %s: %s\n", app.state, strerror(errno));
        return 1;
    }
    char lockpath[PATH_MAX];
    if (!join_path(lockpath, sizeof lockpath, app.state, "supervisor.lock")) {
        return 1;
    }
    app.lockfd = open(lockpath, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (app.lockfd < 0) {
        fprintf(stderr, "cannot open %s: %s\n", lockpath, strerror(errno));
        return 1;
    }
    if (flock(app.lockfd, LOCK_EX | LOCK_NB)) {
        if (errno == EWOULDBLOCK) {
            fprintf(stderr, "another supervisor is running\n");
        } else {
            fprintf(stderr, "cannot lock %s: %s\n", lockpath, strerror(errno));
        }
        return 1;
    }
    if (pipe2(app.sigpipe, O_NONBLOCK | O_CLOEXEC)) {
        perror("pipe");
        return 1;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = signal_handler;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGCHLD, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
    if (!scan_services()) {
        fprintf(stderr, "cannot scan %s or %s: %s\n", app.server, app.boot, strerror(errno));
        return 1;
    }
    app.next_run = 1;
    if (setup_socket()) {
        perror("control socket");
        return 1;
    }
    int status = 0;
    size_t n = 0;
    Service **ord = ordered(false, &n);
    for (size_t i = 0; i < n; i++) {
        initialize_and_start(ord[i], "startup");
    }
    free(ord);
    for (;;) {
        if (sig_flags & F_HUP) {
            sig_flags &= ~F_HUP;
            do_reload_config();
        }
        if (sig_flags & F_TERM) {
            sig_flags &= ~F_TERM;
            shutdown_all();
            break;
        }
        if (app.fatal) {
            shutdown_all();
            status = 1;
            break;
        }
        reap_services();
        scheduled_starts();
        struct pollfd pf[2 + 32];
        int nf = 0;
        pf[nf++] = (struct pollfd){app.sigpipe[0], POLLIN, 0};
        pf[nf++] = (struct pollfd){app.listenfd, POLLIN, 0};
        for (size_t i = 0; i < sizeof clients / sizeof clients[0]; i++) {
            if (clients[i].fd >= 0) {
                pf[nf++] = (struct pollfd){clients[i].fd, POLLIN, 0};
            }
        }
        int r = poll(pf, nf, 100);
        if (r > 0) {
            if (pf[0].revents & POLLIN) {
                char b[64];
                while (read(app.sigpipe[0], b, sizeof b) > 0) {
                }
            }
            if (pf[1].revents & POLLIN) {
                accept_clients();
            }
            process_clients();
        }
    }
    close(app.sigpipe[0]);
    close(app.sigpipe[1]);
    for (size_t i = 0; i < app.nsvcs; i++) {
        free(app.svcs[i].starts);
    }
    free(app.svcs);
    return status;
}
