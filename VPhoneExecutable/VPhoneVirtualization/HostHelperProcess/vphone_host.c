#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <crt_externs.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#define VPHONE_HOST_SUFFIX "/Contents/Helpers/VPhone.app/Contents/MacOS/vphone-host"
#define VPHONE_HV_SUFFIX   "/Contents/MacOS/vphone-hv"
#define VPHONE_EX_NOPERM   77
#define VPHONE_EX_OSERR    71

static void snapshot_open_fds(int **out_fds, size_t *out_count) {
    *out_fds = NULL;
    *out_count = 0;

    int needed = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, NULL, 0);
    if (needed > 0) {
        size_t buf_size = (size_t)needed + 16 * sizeof(struct proc_fdinfo);
        struct proc_fdinfo *info = malloc(buf_size);
        if (info != NULL) {
            int filled = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, info, (int)buf_size);
            if (filled > 0) {
                size_t n = (size_t)filled / sizeof(struct proc_fdinfo);
                int *fds = malloc((n > 0 ? n : 1) * sizeof(int));
                if (fds != NULL) {
                    size_t count = 0;
                    for (size_t i = 0; i < n; i++) {
                        if (info[i].proc_fd >= 0) {
                            fds[count++] = info[i].proc_fd;
                        }
                    }
                    free(info);
                    *out_fds = fds;
                    *out_count = count;
                    return;
                }
            }
            free(info);
        }
    }

    int *fallback = malloc(3 * sizeof(int));
    if (fallback != NULL) {
        fallback[0] = STDIN_FILENO;
        fallback[1] = STDOUT_FILENO;
        fallback[2] = STDERR_FILENO;
        *out_fds = fallback;
        *out_count = 3;
    }
}

static bool resolve_sibling_hypervisor(char hv_real[PATH_MAX]) {
    uint32_t size = PATH_MAX;
    char *raw = malloc(size);
    if (raw == NULL) {
        fprintf(stderr, "vphone-host: out of memory resolving executable path\n");
        return false;
    }
    int rc = _NSGetExecutablePath(raw, &size);
    if (rc != 0) {
        free(raw);
        raw = malloc(size);
        if (raw == NULL || _NSGetExecutablePath(raw, &size) != 0) {
            free(raw);
            fprintf(stderr, "vphone-host: failed to read executable path\n");
            return false;
        }
    }

    char self_real[PATH_MAX];
    if (realpath(raw, self_real) == NULL) {
        fprintf(stderr, "vphone-host: failed to resolve own path: %s\n", strerror(errno));
        free(raw);
        return false;
    }
    free(raw);

    size_t self_len = strlen(self_real);
    size_t suffix_len = strlen(VPHONE_HOST_SUFFIX);
    if (self_len <= suffix_len ||
        strcmp(self_real + (self_len - suffix_len), VPHONE_HOST_SUFFIX) != 0) {
        fprintf(stderr, "vphone-host: refusing to run outside %s\n", VPHONE_HOST_SUFFIX);
        return false;
    }

    size_t bundle_len = self_len - suffix_len;
    size_t hv_suffix_len = strlen(VPHONE_HV_SUFFIX);
    if (bundle_len + hv_suffix_len >= PATH_MAX) {
        fprintf(stderr, "vphone-host: sibling vphone-hv path exceeds PATH_MAX\n");
        return false;
    }

    char expected_hv[PATH_MAX];
    memcpy(expected_hv, self_real, bundle_len);
    memcpy(expected_hv + bundle_len, VPHONE_HV_SUFFIX, hv_suffix_len + 1);

    if (realpath(expected_hv, hv_real) == NULL) {
        fprintf(stderr, "vphone-host: failed to resolve sibling vphone-hv at %s: %s\n",
                expected_hv, strerror(errno));
        return false;
    }

    if (strcmp(expected_hv, hv_real) != 0) {
        fprintf(stderr, "vphone-host: refusing symlinked vphone-hv (%s -> %s)\n",
                expected_hv, hv_real);
        return false;
    }

    return true;
}

static bool extract_validated_team_id(CFDictionaryRef info, char out_team[33], bool *has_team) {
    *has_team = false;
    out_team[0] = '\0';

    CFTypeRef team_val = CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier);
    if (team_val == NULL) {
        return true;
    }
    if (CFGetTypeID(team_val) != CFStringGetTypeID()) {
        fprintf(stderr, "vphone-host: invalid TeamIdentifier type\n");
        return false;
    }

    if (!CFStringGetCString((CFStringRef)team_val, out_team, 33, kCFStringEncodingASCII)) {
        fprintf(stderr, "vphone-host: failed to read ASCII TeamIdentifier\n");
        return false;
    }

    size_t len = strlen(out_team);
    if (len == 0) {
        return true;
    }
    if (len > 32) {
        fprintf(stderr, "vphone-host: TeamIdentifier exceeds 32 characters\n");
        return false;
    }
    for (size_t i = 0; i < len; i++) {
        if (!isalnum((unsigned char)out_team[i])) {
            fprintf(stderr, "vphone-host: non-alphanumeric character in TeamIdentifier\n");
            return false;
        }
    }
    *has_team = true;
    return true;
}

static bool verify_hypervisor_signature(const char *hv_real) {
    bool ok = false;
    SecCodeRef self_code = NULL;
    SecStaticCodeRef self_static = NULL;
    CFDictionaryRef self_info = NULL;
    CFURLRef hv_url = NULL;
    SecStaticCodeRef hv_static = NULL;
    SecRequirementRef team_req = NULL;
    CFDictionaryRef hv_info = NULL;

    OSStatus status = SecCodeCopySelf(kSecCSDefaultFlags, &self_code);
    if (status != errSecSuccess || self_code == NULL) {
        fprintf(stderr, "vphone-host: SecCodeCopySelf failed (%d)\n", (int)status);
        goto cleanup;
    }

    status = SecCodeCopyStaticCode(self_code, kSecCSDefaultFlags, &self_static);
    if (status != errSecSuccess || self_static == NULL) {
        fprintf(stderr, "vphone-host: SecCodeCopyStaticCode failed (%d)\n", (int)status);
        goto cleanup;
    }

    status = SecCodeCopySigningInformation(self_static, kSecCSSigningInformation, &self_info);
    if (status != errSecSuccess || self_info == NULL) {
        fprintf(stderr, "vphone-host: SecCodeCopySigningInformation(self) failed (%d)\n", (int)status);
        goto cleanup;
    }

    char team_id[33];
    bool has_team = false;
    if (!extract_validated_team_id(self_info, team_id, &has_team)) {
        goto cleanup;
    }

    if (has_team) {
        char req_buf[128];
        int written = snprintf(
            req_buf,
            sizeof(req_buf),
            "anchor apple generic and certificate leaf[subject.OU] = \"%s\"",
            team_id
        );
        if (written <= 0 || (size_t)written >= sizeof(req_buf)) {
            fprintf(stderr, "vphone-host: failed to format team requirement\n");
            goto cleanup;
        }
        CFStringRef req_str = CFStringCreateWithCString(NULL, req_buf, kCFStringEncodingASCII);
        if (req_str == NULL) {
            fprintf(stderr, "vphone-host: failed to allocate team requirement string\n");
            goto cleanup;
        }
        status = SecRequirementCreateWithString(req_str, kSecCSDefaultFlags, &team_req);
        CFRelease(req_str);
        if (status != errSecSuccess || team_req == NULL) {
            fprintf(stderr, "vphone-host: SecRequirementCreateWithString failed (%d)\n", (int)status);
            goto cleanup;
        }
    }

    hv_url = CFURLCreateFromFileSystemRepresentation(
        NULL,
        (const UInt8 *)hv_real,
        (CFIndex)strlen(hv_real),
        false
    );
    if (hv_url == NULL) {
        fprintf(stderr, "vphone-host: failed to create URL for vphone-hv\n");
        goto cleanup;
    }

    status = SecStaticCodeCreateWithPath(hv_url, kSecCSDefaultFlags, &hv_static);
    if (status != errSecSuccess || hv_static == NULL) {
        fprintf(stderr, "vphone-host: SecStaticCodeCreateWithPath(vphone-hv) failed (%d)\n", (int)status);
        goto cleanup;
    }

    SecCSFlags check_flags = (team_req != NULL) ? kSecCSStrictValidate : kSecCSDefaultFlags;
    status = SecStaticCodeCheckValidity(hv_static, check_flags, team_req);
    if (status != errSecSuccess) {
        fprintf(stderr, "vphone-host: vphone-hv failed code signature validation (%d)\n", (int)status);
        goto cleanup;
    }

    status = SecCodeCopySigningInformation(hv_static, kSecCSSigningInformation, &hv_info);
    if (status != errSecSuccess || hv_info == NULL) {
        fprintf(stderr, "vphone-host: SecCodeCopySigningInformation(vphone-hv) failed (%d)\n", (int)status);
        goto cleanup;
    }

    CFTypeRef entitlements = CFDictionaryGetValue(hv_info, kSecCodeInfoEntitlementsDict);
    if (entitlements == NULL || CFGetTypeID(entitlements) != CFDictionaryGetTypeID()) {
        fprintf(stderr, "vphone-host: vphone-hv carries no entitlements dictionary\n");
        goto cleanup;
    }

    CFTypeRef hv_ent = CFDictionaryGetValue(
        (CFDictionaryRef)entitlements,
        CFSTR("com.apple.security.hypervisor")
    );
    if (hv_ent != kCFBooleanTrue) {
        fprintf(stderr, "vphone-host: vphone-hv is missing com.apple.security.hypervisor\n");
        goto cleanup;
    }

    ok = true;

cleanup:
    if (hv_info != NULL) CFRelease(hv_info);
    if (team_req != NULL) CFRelease(team_req);
    if (hv_static != NULL) CFRelease(hv_static);
    if (hv_url != NULL) CFRelease(hv_url);
    if (self_info != NULL) CFRelease(self_info);
    if (self_static != NULL) CFRelease(self_static);
    if (self_code != NULL) CFRelease(self_code);
    return ok;
}

int main(int argc, char **argv) {
    (void)signal(SIGPIPE, SIG_IGN);

    int *inherited_fds = NULL;
    size_t inherited_fd_count = 0;
    snapshot_open_fds(&inherited_fds, &inherited_fd_count);

    char hv_real[PATH_MAX];
    if (!resolve_sibling_hypervisor(hv_real)) {
        free(inherited_fds);
        return VPHONE_EX_NOPERM;
    }
    if (!verify_hypervisor_signature(hv_real)) {
        free(inherited_fds);
        return VPHONE_EX_NOPERM;
    }

    int kq = kqueue();
    if (kq < 0) {
        fprintf(stderr, "vphone-host: kqueue failed: %s\n", strerror(errno));
        free(inherited_fds);
        return VPHONE_EX_OSERR;
    }
    (void)fcntl(kq, F_SETFD, FD_CLOEXEC);

    const int forwarded_signals[] = { SIGINT, SIGTERM, SIGHUP, SIGQUIT };
    const size_t forwarded_count = sizeof(forwarded_signals) / sizeof(forwarded_signals[0]);

    sigset_t child_sigdef;
    sigemptyset(&child_sigdef);
    sigset_t child_sigmask;
    pthread_sigmask(SIG_BLOCK, NULL, &child_sigmask);

    struct kevent sig_changes[4];
    size_t sig_change_count = 0;
    int signals_to_ignore[4];
    size_t ignore_count = 0;

    for (size_t i = 0; i < forwarded_count; i++) {
        int sig = forwarded_signals[i];
        struct sigaction prev;
        memset(&prev, 0, sizeof(prev));
        (void)sigaction(sig, NULL, &prev);
        bool was_ignored = ((prev.sa_flags & SA_SIGINFO) == 0) && (prev.sa_handler == SIG_IGN);
        if (was_ignored && (sig == SIGHUP || sig == SIGQUIT)) {
            continue;
        }
        if (!was_ignored) {
            sigaddset(&child_sigdef, sig);
            sigdelset(&child_sigmask, sig);
            signals_to_ignore[ignore_count++] = sig;
        }
        EV_SET(&sig_changes[sig_change_count++], (uintptr_t)sig, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    }

    if (sig_change_count > 0 && kevent(kq, sig_changes, (int)sig_change_count, NULL, 0, NULL) != 0) {
        fprintf(stderr, "vphone-host: failed to register signal events: %s\n", strerror(errno));
        close(kq);
        free(inherited_fds);
        return VPHONE_EX_OSERR;
    }

    for (size_t i = 0; i < ignore_count; i++) {
        struct sigaction ign;
        memset(&ign, 0, sizeof(ign));
        ign.sa_handler = SIG_IGN;
        (void)sigaction(signals_to_ignore[i], &ign, NULL);
    }

    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        fprintf(stderr, "vphone-host: posix_spawn_file_actions_init failed\n");
        close(kq);
        free(inherited_fds);
        return VPHONE_EX_OSERR;
    }

    for (size_t i = 0; i < inherited_fd_count; i++) {
        int fd = inherited_fds[i];
        if (fd >= 0 && fd != kq && fcntl(fd, F_GETFD) != -1) {
            (void)posix_spawn_file_actions_addinherit_np(&actions, fd);
        }
    }

    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr) != 0) {
        fprintf(stderr, "vphone-host: posix_spawnattr_init failed\n");
        posix_spawn_file_actions_destroy(&actions);
        close(kq);
        free(inherited_fds);
        return VPHONE_EX_OSERR;
    }

    short flags = POSIX_SPAWN_CLOEXEC_DEFAULT
                | POSIX_SPAWN_SETPGROUP
                | POSIX_SPAWN_SETSIGDEF
                | POSIX_SPAWN_SETSIGMASK;
    (void)posix_spawnattr_setflags(&attr, flags);
    (void)posix_spawnattr_setpgroup(&attr, 0);
    (void)posix_spawnattr_setsigdefault(&attr, &child_sigdef);
    (void)posix_spawnattr_setsigmask(&attr, &child_sigmask);

    char **child_argv = calloc((size_t)argc + 1, sizeof(char *));
    if (child_argv == NULL) {
        fprintf(stderr, "vphone-host: out of memory allocating argv\n");
        posix_spawnattr_destroy(&attr);
        posix_spawn_file_actions_destroy(&actions);
        close(kq);
        free(inherited_fds);
        return VPHONE_EX_OSERR;
    }
    child_argv[0] = hv_real;
    for (int i = 1; i < argc; i++) {
        child_argv[i] = argv[i];
    }
    child_argv[argc] = NULL;

    bool manage_tty = false;
    pid_t saved_fg_pgrp = -1;
    if (isatty(STDIN_FILENO) != 0) {
        pid_t current_fg = tcgetpgrp(STDIN_FILENO);
        if (current_fg > 0 && current_fg == getpgrp()) {
            manage_tty = true;
            saved_fg_pgrp = current_fg;
            (void)signal(SIGTTOU, SIG_IGN);
            (void)signal(SIGTTIN, SIG_IGN);
        }
    }

    pid_t hv_pid = 0;
    int spawn_err = posix_spawn(&hv_pid, hv_real, &actions, &attr, child_argv, *_NSGetEnviron());
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    free(child_argv);

    if (spawn_err != 0) {
        fprintf(stderr, "vphone-host: failed to spawn %s: %s\n", hv_real, strerror(spawn_err));
        close(kq);
        free(inherited_fds);
        return VPHONE_EX_OSERR;
    }

    // Close any inherited fds above stdio (such as --net-fd) in vphone-host
    // so only vphone-hv holds them open.
    for (size_t i = 0; i < inherited_fd_count; i++) {
        int fd = inherited_fds[i];
        if (fd > STDERR_FILENO && fd != kq) {
            (void)close(fd);
        }
    }
    free(inherited_fds);

    if (manage_tty) {
        (void)tcsetpgrp(STDIN_FILENO, hv_pid);
    }

    struct kevent proc_ev;
    EV_SET(&proc_ev, (uintptr_t)hv_pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    bool running = (kevent(kq, &proc_ev, 1, NULL, 0, NULL) == 0);

    while (running) {
        struct kevent ev;
        int n = kevent(kq, NULL, 0, &ev, 1, NULL);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (n == 0) {
            continue;
        }
        if (ev.filter == EVFILT_SIGNAL) {
            int sig = (int)ev.ident;
            if (kill(-hv_pid, sig) != 0 && errno == ESRCH) {
                (void)kill(hv_pid, sig);
            }
        } else if (ev.filter == EVFILT_PROC) {
            running = false;
        }
    }

    int status = 0;
    while (waitpid(hv_pid, &status, 0) < 0) {
        if (errno != EINTR) {
            break;
        }
    }

    if (manage_tty && saved_fg_pgrp > 0) {
        (void)tcsetpgrp(STDIN_FILENO, saved_fg_pgrp);
    }
    close(kq);

    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        int sig = WTERMSIG(status);
        struct rlimit zero_core = { 0, 0 };
        (void)setrlimit(RLIMIT_CORE, &zero_core);
        (void)signal(sig, SIG_DFL);
        sigset_t unblock;
        sigemptyset(&unblock);
        sigaddset(&unblock, sig);
        (void)sigprocmask(SIG_UNBLOCK, &unblock, NULL);
        (void)kill(getpid(), sig);
        return 128 + sig;
    }
    return 1;
}
