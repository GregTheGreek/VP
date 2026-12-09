#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void note(const char *line)
{
    const char *path = getenv("VP_TRACE");
    FILE *f = path ? fopen(path, "a") : NULL;
    if (f) {
        fputs(line, f);
        fclose(f);
    }
}

int fsync(int fd)
{
    static int (*real)(int);
    char link[64], target[4096], line[4200];
    ssize_t n;
    if (!real)
        real = dlsym(RTLD_NEXT, "fsync");
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    n = readlink(link, target, sizeof target - 1);
    if (n > 0) {
        target[n] = 0;
        snprintf(line, sizeof line, "fsync %s\n", target);
        note(line);
    }
    return real(fd);
}

static int armed(const char *to)
{
    const char *suffix = getenv("VP_FAIL_RENAME"), *control = getenv("VP_FAIL_RENAME_N");
    size_t a = suffix ? strlen(suffix) : 0, b = strlen(to);
    FILE *f;
    int n = -1;
    if (!a || !control || b < a || strcmp(to + b - a, suffix))
        return 0;
    f = fopen(control, "r");
    if (!f)
        return 0;
    if (fscanf(f, "%d", &n) != 1)
        n = -1;
    fclose(f);
    if (n < 0)
        return 0;
    f = fopen(control, "w");
    if (f) {
        fprintf(f, "%d\n", n > 0 ? n - 1 : -1);
        fclose(f);
    }
    return n == 0;
}

int rename(const char *from, const char *to)
{
    static int (*real)(const char *, const char *);
    char line[8300];
    if (!real)
        real = dlsym(RTLD_NEXT, "rename");
    if (armed(to)) {
        errno = EIO;
        return -1;
    }
    snprintf(line, sizeof line, "rename %s %s\n", from, to);
    note(line);
    return real(from, to);
}

static void note_create(int dirfd, const char *path, int flags)
{
    char cwd[4096], line[8300];
    if (!(flags & O_CREAT) || (dirfd != AT_FDCWD && path[0] != '/') || !getcwd(cwd, sizeof cwd))
        return;
    if (faccessat(dirfd, path, F_OK, 0) == 0)
        return;
    snprintf(line, sizeof line, "create %s%s%s\n", path[0] == '/' ? "" : cwd, path[0] == '/' ? "" : "/", path);
    note(line);
}

#define OPENER(name) \
    int name(const char *path, int flags, ...) \
    { \
        static int (*real)(const char *, int, ...); \
        mode_t mode = 0; \
        va_list ap; \
        if (!real) \
            real = dlsym(RTLD_NEXT, #name); \
        if (flags & O_CREAT) { \
            va_start(ap, flags); \
            mode = va_arg(ap, mode_t); \
            va_end(ap); \
        } \
        note_create(AT_FDCWD, path, flags); \
        return real(path, flags, mode); \
    }

OPENER(open)
OPENER(open64)
