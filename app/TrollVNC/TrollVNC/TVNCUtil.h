/*
 This file is part of TrollVNC
 Copyright (c) 2025 82Flex <82flex@gmail.com> and contributors

 This program is free software; you can redistribute it and/or modify
 it under the terms of the GNU General Public License version 2
 as published by the Free Software Foundation.

 This program is distributed in the hope that it will be useful,
 but WITHOUT ANY WARRANTY; without even the implied warranty of
 MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 GNU General Public License for more details.

 You should have received a copy of the GNU General Public License
 along with this program. If not, see <https://www.gnu.org/licenses/>.
*/

#import <Foundation/Foundation.h>
#import <errno.h>
#import <signal.h>
#import <string.h>
#import <sys/sysctl.h>
#import <unistd.h>

#define TVNC_NOTIFY_PREFS_CHANGED "com.82flex.trollvnc.prefs-changed"

// Minimal process enumeration to restart VNC service
NS_INLINE void TVNCEnumerateProcesses(void (^enumerator)(pid_t pid, NSString *executablePath, BOOL *stop)) {
    static int kMaximumArgumentSize = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        size_t valSize = sizeof(kMaximumArgumentSize);
        if (sysctl((int[]){CTL_KERN, KERN_ARGMAX}, 2, &kMaximumArgumentSize, &valSize, NULL, 0) < 0) {
            kMaximumArgumentSize = 4096;
        }
    });

    size_t procInfoLength = 0;
    if (sysctl((int[]){CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0}, 4, NULL, &procInfoLength, NULL, 0) < 0) {
        return;
    }

    struct kinfo_proc *procInfo = (struct kinfo_proc *)calloc(1, procInfoLength + 1);
    if (!procInfo)
        return;
    if (sysctl((int[]){CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0}, 4, procInfo, &procInfoLength, NULL, 0) < 0) {
        free(procInfo);
        return;
    }

    char *argBuffer = (char *)calloc(1, (size_t)kMaximumArgumentSize + 1);
    if (!argBuffer) {
        free(procInfo);
        return;
    }

    int procInfoCnt = (int)(procInfoLength / sizeof(struct kinfo_proc));
    for (int i = 0; i < procInfoCnt; i++) {
        pid_t pid = procInfo[i].kp_proc.p_pid;
        if (pid <= 1)
            continue;

        size_t argSize = (size_t)kMaximumArgumentSize;
        if (sysctl((int[]){CTL_KERN, KERN_PROCARGS2, pid, 0}, 4, NULL, &argSize, NULL, 0) < 0)
            continue;
        memset(argBuffer, 0, argSize + 1);
        if (sysctl((int[]){CTL_KERN, KERN_PROCARGS2, pid, 0}, 4, argBuffer, &argSize, NULL, 0) < 0)
            continue;

        BOOL stop = NO;
        @autoreleasepool {
            NSString *exePath = [NSString stringWithUTF8String:(argBuffer + sizeof(int))] ?: @"";
            enumerator(pid, exePath, &stop);
        }
        if (stop)
            break;
    }

    free(argBuffer);
    free(procInfo);
}

// [apple-mode] Verified restart: the server reads prefs only at
// process start, so a silently missed kill leaves stale settings
// (including the auto-unlock passcode) in memory indefinitely.
// Synchronize prefs first, check kill() results, then poll for a
// respawned pid and report the outcome instead of assuming success.
NS_INLINE NSArray<NSNumber *> *TVNCFindVNCServicePIDs(void) {
    NSMutableArray<NSNumber *> *pids = [NSMutableArray array];
    TVNCEnumerateProcesses(^(pid_t pid, NSString *executablePath, BOOL *stop) {
        if ([executablePath.lastPathComponent isEqualToString:@"trollvncserver"])
            [pids addObject:@(pid)];
    });
    return pids;
}

typedef void (^TVNCRestartCompletion)(BOOL success, NSString *message);

// [apple-mode] bundle localizes the completion messages (Localizable
// table); pass nil to fall back to the main bundle (log-only callers).
NS_INLINE void TVNCRestartVNCServiceVerified(NSBundle *bundle, TVNCRestartCompletion completion) {
    if (!bundle)
        bundle = [NSBundle mainBundle];
    CFPreferencesAppSynchronize(CFSTR("com.82flex.trollvnc"));
    NSArray<NSNumber *> *before = TVNCFindVNCServicePIDs();
    NSLog(@"[TrollVNC] restart: prefs synchronized, trollvncserver pids before=%@", before);
    if (before.count == 0) {
        if (completion)
            completion(NO, NSLocalizedStringFromTableInBundle(
                               @"trollvncserver process not found; nothing was restarted, so the new "
                               @"settings have not been applied.",
                               @"Localizable", bundle, nil));
        return;
    }
    NSMutableArray<NSString *> *killErrors = [NSMutableArray array];
    BOOL anyKilled = NO;
    for (NSNumber *pidNumber in before) {
        pid_t pid = pidNumber.intValue;
        if (kill(pid, SIGTERM) == 0) {
            anyKilled = YES;
            NSLog(@"[TrollVNC] restart: sent SIGTERM to trollvncserver pid %d", pid);
        } else {
            [killErrors addObject:[NSString stringWithFormat:@"pid %d: %s", pid, strerror(errno)]];
            NSLog(@"[TrollVNC] restart: kill(%d, SIGTERM) failed: %s", pid, strerror(errno));
        }
    }
    if (!anyKilled) {
        if (completion)
            completion(NO, [NSString stringWithFormat:NSLocalizedStringFromTableInBundle(
                                                           @"Could not stop trollvncserver (%@). The new settings "
                                                           @"have not been applied.",
                                                           @"Localizable", bundle, nil),
                                                       [killErrors componentsJoinedByString:@", "]]);
        return;
    }
#ifdef THEBOOTSTRAP
    [UIApplication.sharedApplication setApplicationIconBadgeNumber:0];
#endif
    NSSet<NSNumber *> *beforeSet = [NSSet setWithArray:before];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15.0];
        NSNumber *newPid = nil;
        while ([deadline timeIntervalSinceNow] > 0) {
            for (NSNumber *pid in TVNCFindVNCServicePIDs()) {
                if (![beforeSet containsObject:pid]) {
                    newPid = pid;
                    break;
                }
            }
            if (newPid)
                break;
            usleep(250 * 1000);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (newPid) {
                NSLog(@"[TrollVNC] restart: verified respawn %@ -> %@", before, newPid);
                if (completion)
                    completion(YES, [NSString stringWithFormat:NSLocalizedStringFromTableInBundle(
                                                                   @"VNC service restarted (pid %@ → %@). New settings "
                                                                   @"are now in effect.",
                                                                   @"Localizable", bundle, nil),
                                                                [before componentsJoinedByString:@", "], newPid]);
            } else {
                NSArray<NSNumber *> *after = TVNCFindVNCServicePIDs();
                BOOL oldAlive = NO;
                for (NSNumber *pid in after)
                    if ([beforeSet containsObject:pid])
                        oldAlive = YES;
                NSLog(@"[TrollVNC] restart: no respawn within 15s, pids after=%@", after);
                if (completion)
                    completion(NO, oldAlive ? NSLocalizedStringFromTableInBundle(
                                                  @"Sent SIGTERM but trollvncserver is still running after 15 "
                                                  @"seconds; the new settings may not have been applied.",
                                                  @"Localizable", bundle, nil)
                                            : NSLocalizedStringFromTableInBundle(
                                                  @"trollvncserver exited but no new process appeared within 15 "
                                                  @"seconds; check that the service is enabled.",
                                                  @"Localizable", bundle, nil));
            }
        });
    });
}

// Compatibility wrapper (Control Center module): verified restart,
// outcome logged; the settings app uses the completion variant to
// show a result alert.
NS_INLINE void TVNCRestartVNCService(void) {
    TVNCRestartVNCServiceVerified(nil, ^(BOOL success, NSString *message) {
        NSLog(@"[TrollVNC] restart %@: %@", success ? @"succeeded" : @"FAILED", message);
    });
}
