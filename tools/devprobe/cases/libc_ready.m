// What select and poll say of a descriptor that is no socket (behaviour): a
// device, a file, a directory and a pipe. A library for any Unix gathers its
// randomness this way -- it opens /dev/urandom, asks select whether it can be
// read, and reads it only if told so -- and one told no has no key to make.

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <string.h>
#include <sys/select.h>
#include <sys/time.h>
#include <unistd.h>

#import "devprobe.h"

// "r-- 1" is ready to be read alone, and the count that came back.
static NSString *selected(int fd, int which, long usec) {
    fd_set sets[3];
    for (int i = 0; i < 3; ++i) {
        FD_ZERO(&sets[i]);
        if (which & (1 << i)) FD_SET(fd, &sets[i]);
    }
    struct timeval t = {0, (__typeof__(((struct timeval *)0)->tv_usec))usec};
    errno = 0;
    const int got = select(fd + 1, &sets[0], &sets[1], &sets[2], &t);
    if (got < 0) return [NSString stringWithFormat:@"errno %d", errno];
    return [NSString stringWithFormat:@"%c%c%c %d%@", FD_ISSET(fd, &sets[0]) ? 'r' : '-', FD_ISSET(fd, &sets[1]) ? 'w' : '-',
                                      FD_ISSET(fd, &sets[2]) ? 'e' : '-', got, t.tv_usec == usec ? @"" : @", the time changed"];
}

static NSString *polled(int fd, short events) {
    struct pollfd p = {fd, events, 0};
    errno = 0;
    const int got = poll(&p, 1, 0);
    if (got < 0) return [NSString stringWithFormat:@"errno %d", errno];
    return [NSString stringWithFormat:@"%#x %d", (unsigned)(unsigned short)p.revents, got];
}

static void say(DPCase *c, const char *name, int fd) {
    if (fd < 0) {
        DPReport(c, name, YES, nil, DPJStr([NSString stringWithFormat:@"not opened, errno %d", errno]));
        return;
    }
    DPReport(c, name, YES, nil, DPJObject(
        @"select read", DPJStr(selected(fd, 1, 0)),
        @"select read, 10 ms", DPJStr(selected(fd, 1, 10000)),
        @"select write", DPJStr(selected(fd, 2, 0)),
        @"select all", DPJStr(selected(fd, 7, 0)),
        @"poll read", DPJStr(polled(fd, POLLIN)),
        @"poll write", DPJStr(polled(fd, POLLOUT)),
        @"poll all", DPJStr(polled(fd, POLLIN | POLLOUT | POLLPRI)),
        nil));
}

DP_CASE(libc_ready, behaviour) {
    static const struct {
        const char *name, *file;
        int how;
    } kFiles[] = {
        {"libc.ready.urandom", "/dev/urandom", O_RDONLY | O_NONBLOCK | O_NOCTTY},
        {"libc.ready.urandom.blocking", "/dev/urandom", O_RDONLY},
        {"libc.ready.random", "/dev/random", O_RDONLY},
        {"libc.ready.null", "/dev/null", O_RDWR},
        {"libc.ready.zero", "/dev/zero", O_RDONLY},
        {"libc.ready.directory", "/", O_RDONLY},
    };
    for (size_t i = 0; i < sizeof kFiles / sizeof kFiles[0]; ++i) {
        const int fd = open(kFiles[i].file, kFiles[i].how);
        say(c, kFiles[i].name, fd);
        if (fd >= 0) close(fd);
    }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ready"];
    const int file = open(path.fileSystemRepresentation, O_RDWR | O_CREAT | O_TRUNC, 0600);
    say(c, "libc.ready.file.empty", file);
    if (file >= 0) {
        const ssize_t put = write(file, "four", 4);
        lseek(file, 0, SEEK_SET);
        say(c, put == 4 ? "libc.ready.file" : "libc.ready.file.unwritten", file);
        close(file);
    }
    unlink(path.fileSystemRepresentation);
    int ends[2];
    if (pipe(ends) != 0) return;
    say(c, "libc.ready.pipe.empty", ends[0]);
    const ssize_t put = write(ends[1], "x", 1);
    say(c, put == 1 ? "libc.ready.pipe.full" : "libc.ready.pipe.unwritten", ends[0]);
    // A device beside a pipe with nothing in it: whether the one hides the other.
    char took;
    const ssize_t taken = read(ends[0], &took, 1);
    const int device = open("/dev/urandom", O_RDONLY);
    if (device >= 0 && taken == 1) {
        fd_set both;
        FD_ZERO(&both);
        FD_SET(device, &both);
        FD_SET(ends[0], &both);
        struct timeval t = {0, 0};
        const int got = select((device > ends[0] ? device : ends[0]) + 1, &both, NULL, NULL, &t);
        DPReport(c, "libc.ready.beside", YES, nil,
                 DPJStr([NSString stringWithFormat:@"%d, device %d, pipe %d", got, FD_ISSET(device, &both) != 0,
                                                   FD_ISSET(ends[0], &both) != 0]));
        close(device);
    }
    close(ends[1]);
    say(c, "libc.ready.pipe.ended", ends[0]);
    close(ends[0]);
    // And one that is not open at all.
    say(c, "libc.ready.closed", ends[0]);
}
