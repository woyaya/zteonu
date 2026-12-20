/*
 * wrapper.c -- the /bin/java setuid-root ELF for zteonu-fw.
 *
 * On a ZTE ONT running the stock firmware, the device's `osgid` daemon
 * (running as root) forks a child, calls setuid(58327) to permanently
 * drop to the unprivileged `osgi` user, and then execve()s a long
 * command line of the form:
 *
 *   /usr/java/bin/java -Djava.security.policy=...
 *                      -Dorg.osgi.framework.security=osgi
 *                      -Xss128k -XX:+UseAdaptiveSizePolicy ...
 *                      -jar /usr/java/bin/felix.jar
 *
 * This replacement wrapper, deployed at /usr/java/bin/java and installed
 * mode 4755 (setuid root, owner root), serves these purposes at exec time:
 *
 *   1. The kernel re-elevates the effective UID of the exec'd process to
 *      0 because the file carries the setuid bit and is owned by root.
 *      This gives us real root privileges inside this process regardless
 *      of the fact that the caller (osgid) had already dropped to uid
 *      58327. (Validated empirically on the target device; see the
 *      project's prior analysis document.)
 *
 *   2. We ignore what the caller passed, except that a root caller may set
 *      CONFIG_DIR (see CONFIG DIRECTORY below). Nothing else the caller
 *      provides may choose a directory that root runs code from.
 *
 *   3. We find the image's mount point from /proc/self/exe, the file the
 *      kernel actually executed. We set a fixed PATH and ROOT_DIR as the only
 *      environment, then run the boot script rcS, once per boot, to
 *      completion. rcS is looked up in <CONFIG_DIR>/etc, then in
 *      <ROOT_DIR>/etc_ro (see find_rcs()).
 *
 *   4. We execve() <ROOT_DIR>/sbin/supervisor with `--root <ROOT_DIR>`. It
 *      takes over this process (same PID) and, from then on, starts, watches
 *      and stops the services; see supervisor/ and supervisor/README.md.
 *
 * DIRECTORY LAYOUT. ROOT_DIR is the one directory the program needs: the
 * image's mount point. Everything else is below it:
 *
 *   <ROOT_DIR>/etc_ro/   the image's own /etc content (read-only): rcS, the
 *                        service scripts, the defaults. Only rcS, and only
 *                        when it sets up etc, reads this directory.
 *   <ROOT_DIR>/etc/      the writable merged view of /etc, which the
 *                        supervisor uses; rcS mounts it (overlay, bind or
 *                        tmpfs)
 *   <CONFIG_DIR>/etc/    the overlay's upper layer, where the changes live
 *
 * ROOT_DIR is inferred from /proc/self/exe, which must be <ROOT_DIR>/bin/java.
 * If it is not, the built-in default is used. The built-in default is the
 * source value below; config.mak replaces it at build time
 * (-DROOT_DIR='"..."').
 *
 * /proc/self/exe cannot be changed by the process: the kernel sets it at
 * execve(), and argv and the environment do not affect it. Its file is the
 * setuid-root file itself. Taking ROOT_DIR from it therefore points at the
 * image that owns the privilege, not at a directory the caller chose.
 *
 * This program must remain a real ELF (not a shell script): the Linux
 * kernel ignores the setuid bit on scripts for security reasons, so the
 * privilege-regain mechanic only works for a compiled binary.
 *
 * MOUNT POINT: the osgi.img squashfs is mounted at /usr/java on the device
 * (the stock osgid-managed location). That is the default ROOT_DIR, and the
 * service scripts and config files of the image name /usr/java literally.
 * To try a build, mount it at /usr/java, or change the build-time default
 * in wrapper/config.mak.
 */

#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

/* Source default for the image's mount point. config.mak replaces it at build time. */
#ifndef ROOT_DIR
#define ROOT_DIR "/usr/java"
#endif

/*
 * Default for the writable configuration directory, used when neither the
 * command line, the environment nor a build-time CONFIG_DIR gives one.
 */
#define DEFAULT_CONFIG_DIR "/userconfig"
#ifdef CONFIG_DIR
#define BUILD_CONFIG_DIR CONFIG_DIR
#else
#define BUILD_CONFIG_DIR DEFAULT_CONFIG_DIR
#endif

/*
 * The PATH that every process started from here gets, before the image's own
 * directories are appended. Fixed: the caller's PATH is never used.
 */
#define SYSTEM_PATH "/usr/sbin:/usr/bin:/sbin:/bin"

/* Names of the variables this program sets for the boot script and the supervisor. */
#define ENV_ROOT_DIR   "ROOT_DIR"
#define ENV_CONFIG_DIR "CONFIG_DIR"
#define OPT_CONFIG_DIR "--config-dir"

/* A resolved directory layout. */
typedef struct {
    char root[PATH_MAX];   /* ROOT_DIR: the image mount point */
    char config[PATH_MAX]; /* CONFIG_DIR: the writable configuration directory */
} Layout;

/*
 * The boot script rcS is looked up by find_rcs() (see there). The marker lives
 * on /var (a tmpfs, emptied at every boot), so "once" means once per boot even
 * if osgid restarts this wrapper in the meantime.
 */
#ifndef RCS_DONE_MARKER
#define RCS_DONE_MARKER "/var/run/zteonu-rcS.done"
#endif

#define SUPERVISOR_REL  "/sbin/supervisor"

/*
 * Log to stderr. osgid typically plumbs stderr to the device's shellproxy
 * log stream, so this is observable from the device-side log collector.
 */
static void log_msg(const char *fmt, ...)
{
    char buf[512];
    va_list ap;

    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    fprintf(stderr, "[java-wrapper] %s\n", buf);
    fflush(stderr);
}

/* True if value is an absolute path that fits in a buffer of size bytes. */
static bool is_absolute_fitting(const char *value, size_t size)
{
    return value[0] == '/' && strlen(value) < size;
}

/* dst = base followed by rel; false if the result does not fit. */
static bool join_path(char *dst, size_t size, const char *base, const char *rel)
{
    int n = snprintf(dst, size, "%s%s", base, rel);

    return n >= 0 && (size_t)n < size;
}

/*
 * <root>/bin/java -> <root>. path must be absolute and already resolved.
 * Returns 0 and fills root, or -1 if path is not of that shape.
 */
static int root_from_path(const char *abs_path, char *root, size_t size)
{
    char path[PATH_MAX];
    char *slash;

    if (!abs_path || abs_path[0] != '/' || strlen(abs_path) >= sizeof path)
        return -1;
    strcpy(path, abs_path);

    slash = strrchr(path, '/');          /* .../bin/java -> .../bin */
    if (slash == path)
        return -1;
    *slash = '\0';
    slash = strrchr(path, '/');          /* .../bin -> ... */
    if (!slash || strcmp(slash + 1, "bin") != 0)
        return -1;
    if (slash == path)
        strcpy(path, "/");               /* the image is mounted at / */
    else
        *slash = '\0';

    if (strlen(path) >= size)
        return -1;
    strcpy(root, path);
    return 0;
}

/*
 * The image's mount point, from the file this process was executed from:
 * /proc/self/exe must be <root>/bin/java. Returns 0 and fills root, or -1.
 */
static int infer_root(char *root, size_t size)
{
    char path[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", path, sizeof path - 1);

    if (n <= 0)
        return -1;
    path[n] = '\0';
    return root_from_path(path, root, size);
}

/*
 * CONFIG DIRECTORY. Its value is taken from, highest priority first:
 *   1. the command line:  --config-dir DIR (or --config-dir=DIR) in argv
 *   2. the environment:   CONFIG_DIR
 *   3. the build-time value (-DCONFIG_DIR, see config.mak)
 *   4. DEFAULT_CONFIG_DIR, /userconfig
 * Only a root caller may override it (1 and 2). osgid runs this program as the
 * unprivileged osgi user, and rcS then runs as root and writes below
 * CONFIG_DIR, so a caller-chosen CONFIG_DIR would let that user pick where root
 * writes and deletes. A root caller can do that already, so it is allowed.
 * The real uid (not the effective one) decides, so it is read before
 * become_root() changes it.
 */
static bool is_safe_config_dir(const char *value)
{
    if (!is_absolute_fitting(value, PATH_MAX))
        return false;
    size_t n = strlen(value);
    if (strstr(value, "/../") || (n >= 3 && strcmp(value + n - 3, "/..") == 0))
        return false;
    return true;
}

/*
 * Find --config-dir in argv. Returns the value, NULL if the option is absent,
 * or the empty string if it has no value.
 */
static const char *argv_config_dir(int argc, char **argv)
{
    for (int i = 1; i < argc; i++) {
        if (strncmp(argv[i], OPT_CONFIG_DIR "=", strlen(OPT_CONFIG_DIR) + 1) == 0)
            return argv[i] + strlen(OPT_CONFIG_DIR) + 1;
        if (strcmp(argv[i], OPT_CONFIG_DIR) == 0)
            return (i + 1 < argc) ? argv[i + 1] : "";
    }
    return NULL;
}

static int resolve_config_dir(int argc, char **argv, bool caller_is_root, char *out, size_t size)
{
    const char *value = NULL, *from = NULL;
    const char *arg = argv_config_dir(argc, argv);
    const char *env = getenv(ENV_CONFIG_DIR);

    if (arg && caller_is_root) {
        value = arg;
        from = "command line";
    } else if (env && env[0] && caller_is_root) {
        value = env;
        from = "environment";
    } else {
        if (arg || (env && env[0]))
            log_msg("CONFIG_DIR given by the caller is ignored: only root may set it");
        value = BUILD_CONFIG_DIR;
        from = (strcmp(BUILD_CONFIG_DIR, DEFAULT_CONFIG_DIR) == 0) ? "default" : "build-time value";
    }

    if (!is_safe_config_dir(value) || strlen(value) >= size) {
        log_msg("FATAL: CONFIG_DIR \"%s\" (from %s) must be an absolute path without \"..\"", value, from);
        return -1;
    }
    strcpy(out, value);
    log_msg("CONFIG_DIR=%s (%s)", out, from);
    return 0;
}

/*
 * Choose ROOT_DIR (see the comment at the top of the file) and CONFIG_DIR. Returns
 * 0, or -1 after logging an error if a value is not usable.
 */
static int resolve_layout(int argc, char **argv, bool caller_is_root, Layout *out)
{
    char inferred[PATH_MAX];
    const char *root_from = "built-in default";

    if (!is_absolute_fitting(ROOT_DIR, sizeof out->root)) {
        log_msg("FATAL: built-in ROOT_DIR must be an absolute path");
        return -1;
    }
    strcpy(out->root, ROOT_DIR);

    if (infer_root(inferred, sizeof inferred) == 0) {
        strcpy(out->root, inferred);
        root_from = "from /proc/self/exe";
    } else {
        log_msg("ROOT_DIR not inferred from /proc/self/exe (not <root>/bin/java); using the default");
    }

    log_msg("ROOT_DIR=%s (%s)", out->root, root_from);
    return resolve_config_dir(argc, argv, caller_is_root, out->config, sizeof out->config);
}

/*
 * Drop every variable the caller passed. The caller's environment is not
 * trusted: it may carry LD_*, PATH, BOOT_DIR, SERVER_DIR and the like, and
 * everything started from here would inherit them, as root.
 */
static void clear_environment(void)
{
    static char *none[] = { NULL };

    environ = none;
}

/*
 * The only environment from here on: a fixed PATH, then ROOT_DIR and CONFIG_DIR.
 * PATH is SYSTEM_PATH followed by the image's own directories (bin, sbin,
 * usr/bin, usr/sbin), so the image's tools are found after the system's. Returns
 * 0, or -1 if the environment could not be set.
 */
static int set_environment(const Layout *l)
{
    char path[5 * PATH_MAX];
    int n;

    n = snprintf(path, sizeof path, "%s:%s/bin:%s/sbin:%s/usr/bin:%s/usr/sbin",
                 SYSTEM_PATH, l->root, l->root, l->root, l->root);
    if (n < 0 || (size_t)n >= sizeof path) {
        log_msg("FATAL: PATH would be too long");
        return -1;
    }
    if (setenv("PATH", path, 1) != 0 || setenv(ENV_ROOT_DIR, l->root, 1) != 0 ||
        setenv(ENV_CONFIG_DIR, l->config, 1) != 0) {
        log_msg("FATAL: cannot set PATH, ROOT_DIR and CONFIG_DIR: %s", strerror(errno));
        return -1;
    }
    return 0;
}

/*
 * Become fully root, not just effective-root.
 *
 * osgid starts us as uid 58327; the setuid bit only raised the EFFECTIVE
 * uid to 0, leaving the real uid at 58327. Many programs (and shells such
 * as dash and bash, which deliberately drop back to the real uid when the
 * two differ) behave as that unprivileged user in that state, which would
 * make rcS and every service silently lose their privileges. With
 * euid 0, setuid(0)/setgid(0) set the real and saved ids to 0 as well.
 * gid first, while we are still certain to be allowed to.
 *
 * Failure is reported, not fatal: geteuid() == 0 was already checked, so
 * we are no worse off than before.
 */
static void become_root(void)
{
    if (setgid(0) != 0)
        log_msg("warning: setgid(0) failed: %s", strerror(errno));
    if (setuid(0) != 0)
        log_msg("warning: setuid(0) failed: %s", strerror(errno));
    if (getuid() != 0 || getgid() != 0)
        log_msg("warning: not fully root: uid=%u euid=%u gid=%u",
                (unsigned)getuid(), (unsigned)geteuid(), (unsigned)getgid());
}

/*
 * Run an external command synchronously; return its exit status, or -1
 * on fork/exec failure. We fork+exec rather than using system() to avoid
 * invoking /bin/sh, which would look up its own environment and PATH.
 */
static int run_cmd(const char *path, char *const argv[])
{
    pid_t pid = fork();
    int status = 0;

    if (pid < 0) {
        log_msg("fork failed: %s", strerror(errno));
        return -1;
    }
    if (pid == 0) {
        execv(path, argv);
        _exit(127);
    }
    if (waitpid(pid, &status, 0) < 0) {
        log_msg("waitpid failed: %s", strerror(errno));
        return -1;
    }
    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    return -1;
}

/*
 * Run the boot script once per boot, to completion, before the supervisor.
 *
 * It is executed directly, so it needs a shebang line and the executable
 * bit. It runs synchronously and nothing else starts until it returns, so
 * it must not block. A missing script is not an error (the file is
 * optional); a script that is present but fails does not stop the
 * services from starting either, because a device with no ssh to log in
 * and look at is worse than one with a half-run rcS. The failure is
 * logged. To make it fatal instead, make this function return nonzero and
 * have main() give up.
 *
 * The done-marker is written after the attempt whatever its outcome, so
 * a failing script is not re-run every time osgid restarts us.
 */
static void run_rcs_once(const char *rcs)
{
    struct stat st;
    char *argv[] = { "rcS", NULL };
    int rc, fd;

    if (mkdir("/var/run", 0755) < 0 && errno != EEXIST)
        log_msg("mkdir /var/run failed: %s", strerror(errno));

    if (stat(RCS_DONE_MARKER, &st) == 0) {
        log_msg("%s already ran this boot; not running it again", rcs);
        return;
    }
    if (stat(rcs, &st) != 0) {
        log_msg("%s not found; nothing to run first", rcs);
        return;
    }
    if (access(rcs, X_OK) != 0) {
        log_msg("%s exists but is not executable (%s); skipping it", rcs, strerror(errno));
        return;
    }

    log_msg("running %s", rcs);
    rc = run_cmd(rcs, argv);
    if (rc == 0)
        log_msg("%s finished", rcs);
    else if (rc == 127)
        log_msg("%s could not be executed (missing shebang interpreter?); continuing", rcs);
    else
        log_msg("%s failed (status %d); continuing", rcs, rc);

    fd = open(RCS_DONE_MARKER, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0)
        close(fd);
    else
        log_msg("warning: cannot create %s: %s", RCS_DONE_MARKER, strerror(errno));
}

/* True when base+rel names a regular file; out receives the path either way. */
static bool rcs_candidate(char *out, size_t size, const char *base, const char *rel)
{
    struct stat st;
    return join_path(out, size, base, rel) && stat(out, &st) == 0 && S_ISREG(st.st_mode);
}

/*
 * Choose the boot script rcS: the first of these that is a regular file.
 *
 *   1. <CONFIG_DIR>/etc/rcS. rcS runs before <ROOT_DIR>/etc is mounted, so
 *      <ROOT_DIR>/etc is only an empty mount point here. A copy of rcS in the
 *      config directory exists in two cases: the overlay's upper layer holds
 *      it because it was changed (overlayfs copies a file up only when it is
 *      written), or the bind fallback copied it there at an earlier boot.
 *   2. <ROOT_DIR>/etc_ro/rcS. The image's own script, for the first run and for
 *      an unchanged rcS on an overlay system.
 *
 * Returns 0 and fills out, or -1 when neither exists.
 */
static int find_rcs(const Layout *l, char *out, size_t size)
{
    if (rcs_candidate(out, size, l->config, "/etc/rcS") ||
        rcs_candidate(out, size, l->root, "/etc_ro/rcS"))
        return 0;
    log_msg("no rcS in %s/etc or %s/etc_ro; nothing to run first", l->config, l->root);
    return -1;
}

int main(int argc, char **argv)
{
    Layout layout;
    char rcs[PATH_MAX];
    char supervisor[PATH_MAX];
    char *supervisor_argv[4];
    bool caller_is_root;

    /*
     * argv is read only for --config-dir, and only from a root caller (see
     * resolve_config_dir). osgid passes a long list of JVM-specific arguments,
     * which are ignored.
     */
    caller_is_root = getuid() == 0;

    log_msg("starting; euid=%u uid=%u", (unsigned)geteuid(), (unsigned)getuid());

    /*
     * If for any reason the kernel did not grant us euid 0 (e.g. the
     * setuid bit was stripped during install), bail out loudly rather
     * than running the supervisor unprivileged. Supervision of system
     * services requires root.
     */
    if (geteuid() != 0) {
        log_msg("FATAL: euid != 0; was /bin/java installed with mode 4755 owned by root?");
        return 1;
    }

    become_root();

    if (resolve_layout(argc, argv, caller_is_root, &layout) != 0)
        return 1;
    if (!join_path(supervisor, sizeof supervisor, layout.root, SUPERVISOR_REL)) {
        log_msg("FATAL: ROOT_DIR is too long for the supervisor path");
        return 1;
    }

    clear_environment();
    if (set_environment(&layout) != 0)
        return 1;

    if (find_rcs(&layout, rcs, sizeof rcs) == 0)
        run_rcs_once(rcs);

    /*
     * Hand off. We execve() so this process BECOMES the supervisor (same
     * PID) and stays resident for the lifetime of the system; osgid
     * keeps seeing "its" /bin/java process running. environ is the fixed
     * environment set above.
     */
    supervisor_argv[0] = "supervisor";
    supervisor_argv[1] = "--root";
    supervisor_argv[2] = layout.root;
    supervisor_argv[3] = NULL;
    execve(supervisor, supervisor_argv, environ);
    log_msg("execve(%s) failed: %s", supervisor, strerror(errno));
    return 1;
}
