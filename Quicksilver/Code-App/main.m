//
//  main.m
//  Quicksilver
//
//  Created by Alcor on Sun Jun 29 2003.
//  Copyright (c) 2003 Blacktree, Inc. All rights reserved.
//

#import <Cocoa/Cocoa.h>
#import <errno.h>
#import <limits.h>
#import <sys/resource.h>
#import <sys/sysctl.h>

static void QSRaiseFileDescriptorLimit(void) {
    struct rlimit limits;
    if (getrlimit(RLIMIT_NOFILE, &limits) != 0) {
        NSLog(@"Quicksilver FD limits could not read the initial limit (errno %d)", errno);
        return;
    }

    rlim_t previousSoftLimit = limits.rlim_cur;
    int kernelCap;
    size_t capSize = sizeof(kernelCap);
    if (sysctlbyname("kern.maxfilesperproc", &kernelCap, &capSize, NULL, 0) != 0 ||
        kernelCap <= 0) {
        kernelCap = OPEN_MAX;
    }
    rlim_t target = MIN((rlim_t)kernelCap, limits.rlim_max);

    if (target > previousSoftLimit) {
        limits.rlim_cur = target;
        if (setrlimit(RLIMIT_NOFILE, &limits) != 0) {
            NSLog(@"Quicksilver FD limits could not raise the soft limit to %llu (errno %d)",
                  (unsigned long long)target, errno);
        }
        if (getrlimit(RLIMIT_NOFILE, &limits) != 0) {
            NSLog(@"Quicksilver FD limits soft before=%llu, could not read the final limit (errno %d)",
                  (unsigned long long)previousSoftLimit, errno);
            return;
        }
    }
    NSLog(@"Quicksilver FD limits soft before=%llu after=%llu hard=%llu",
          (unsigned long long)previousSoftLimit,
          (unsigned long long)limits.rlim_cur,
          (unsigned long long)limits.rlim_max);
}

int main(int argc, const char *argv[]) {
#ifdef DEBUG
    if(DEBUG_MEMORY) {
        setenv("NSZombieEnabled", "YES", 1);
        setenv("NSDeallocateZombies", "YES", 1); // So leaks don't get mad.
        setenv("MallocStackLogging", "1", 1);
        setenv("MallocStackLoggingNoCompact", "1", 1);
        setenv("NSAutoreleaseFreedObjectCheckEnabled", "YES", 1);
    }
#endif
    @autoreleasepool {
        QSRaiseFileDescriptorLimit();
    }
	return NSApplicationMain(argc, argv);
}
