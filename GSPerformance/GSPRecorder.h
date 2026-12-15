/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPRecorder.h - launching a target with the recording agent, or
   attaching to a running process through the privileged helper.  */

#import <Foundation/Foundation.h>

@class GSPRecorder;

@interface GSPRecordingOptions : NSObject
@property (nonatomic, copy) NSString *templateName;
@property (nonatomic, copy) NSArray *instrumentIdentifiers;
@property (nonatomic, copy) NSString *executablePath;
@property (nonatomic, copy) NSArray *arguments;
@property (nonatomic, copy) NSDictionary *environment;  /* added to the target's */
@property (nonatomic, copy) NSString *workingDirectory;
@property (nonatomic) BOOL overwriteExistingTrace; /* requires marked trace bundle */
@property (nonatomic, copy) NSString *outputPath;       /* .gstrace bundle */
@property (nonatomic) NSTimeInterval timeLimit;         /* 0 = until exit/stop */
/* Linux launch only. Graceful stop thresholds, not hard quotas. Byte sizes
   count regular files in the bundle. Explicit minimumFreeBytes=0 disables
   the floor only when automaticMinimumFreeSpace is NO. */
@property (nonatomic) uint64_t maximumTraceBytes;         /* 0 = no size cap */
@property (nonatomic) BOOL automaticMinimumFreeSpace;     /* default YES */
@property (nonatomic) uint64_t minimumFreeBytes;
@property (nonatomic) unsigned sampleIntervalMicroseconds;
@property (nonatomic) unsigned leakIntervalSeconds;
@property (nonatomic) BOOL followChildren;
/* Write the target's stdout/stderr to <bundle>/output.txt instead of
   inheriting the recorder's (the app does this). */
@property (nonatomic) BOOL captureOutput;
#if defined(__linux__)
/* CLI direct launch: keep at most 16 KiB of stderr in memory, teeing it live.
   It is never saved in the trace; independent of captureOutput. */
@property (nonatomic) BOOL captureStderrDiagnostics;
/* GUI launch: let Foundation own child collection in a process that also uses
   NSTask. Default NO preserves CLI posix_spawn/session/full wait status. The
   task path uses gsp-launch, a separate session and wait-compatible status. */
@property (nonatomic) BOOL useTaskLauncher;
#endif
/* Set by `record --repeat`: Info.plist then also records the run-set
   identifier, this run's 1-based index, the working directory and the
   environment additions, so a reader can check every run of a set was
   launched the same way. */
@property (nonatomic, copy) NSString *runSetIdentifier;
@property (nonatomic) NSUInteger runSetIndex;
@property (nonatomic) int attachPID;                    /* System Time Profiler */
@property (nonatomic) unsigned perfFrequency;           /* Hz, attach only */
@end

@protocol GSPRecorderDelegate <NSObject>
@optional
- (void) recorderDidStart: (GSPRecorder *)recorder;
- (void) recorder: (GSPRecorder *)recorder didFinishWithError: (NSError *)error;
/* Non-fatal notice, after didFinishWithError:nil has delivered the recording. */
- (void) recorder: (GSPRecorder *)recorder didFinishWithNotice: (NSString *)notice;
@end

@interface GSPRecorder : NSObject

- (instancetype) initWithOptions: (GSPRecordingOptions *)options;

@property (nonatomic, readonly) GSPRecordingOptions *options;
@property (nonatomic, weak) id<GSPRecorderDelegate> delegate;
@property (nonatomic, readonly) int pid;
/* Stays true through final metadata publication (or its recorded write error). */
@property (nonatomic, readonly) BOOL isRecording;
@property (nonatomic, readonly) NSDate *startDate;
@property (nonatomic, readonly) int exitStatus;    /* wait-compatible status, -1 unknown */
/* Linux launch outcome; nil for attach and other platforms. With
   useTaskLauncher, NSTask exposes exit vs signal but not the kernel core bit.
   exitStatus retains WIFEXITED/WIFSIGNALED/WEXITSTATUS/WTERMSIG compatibility;
   Info.plist records ExitStatusSource/ExitStatusCoreDumpKnown explicitly. */
@property (nonatomic, readonly, copy) NSString *stopReason;
/* Separate cause of stopping and capture validity; Linux launch only. */
@property (nonatomic, readonly, copy) NSString *stopTrigger;
@property (nonatomic, readonly) uint64_t effectiveMinimumFreeBytes;
@property (nonatomic, readonly, strong) NSError *recordingError;
@property (nonatomic, readonly, copy) NSString *tracePath;

/* Updated before completion notification; header-bearing stream observed. */
@property (nonatomic, readonly) BOOL hasRecordedProcess;
#if defined(__linux__)
@property (nonatomic, readonly, copy) NSString *stderrTail; /* last 20 lines, <=16 KiB */
#endif
- (BOOL) start: (NSError **)error;
/* Ask the agent to finish, then end the target.  Returns at once;
   completion is reported to the delegate (and -waitUntilFinished). */
- (void) stop;
- (void) waitUntilFinished;
/* Ask for an immediate leak snapshot (Leaks "Check for Leaks Now"). */
- (void) requestLeakCheck;
- (void) addMark;

/* Locates libgsperf-agent.so (next to libGSPerformance, in the GNUstep
   library directories, or $GSP_AGENT_PATH). */
+ (NSString *) agentLibraryPath;
/* Path of the installed privileged helper, nil if not installed. */
+ (NSString *) installedHelperPath;
+ (NSString *) helperInstallLocation;   /* /usr/local/libexec/gstrace-helper */
/* The helper shipped next to gstrace / inside the app (not root-owned). */
+ (NSString *) bundledHelperPath;
/* Copies the helper and its polkit policy into a fresh private directory
   (mkdtemp, mode 0700) for `pkexec <dir>/gstrace-helper install --source
   <dir>`; nil with an error if anything fails.  Remove it afterwards. */
+ (NSString *) stageHelperForInstall: (NSError **)error;
/* kernel.perf_event_paranoid, or 3 if unreadable. */
+ (int) perfEventParanoid;
/* YES when attaching can run without pkexec (paranoid <= 2). */
+ (BOOL) canAttachWithoutPrivileges;
/* Explains why launching `path` with the agent cannot work (setuid and
   setcap binaries ignore LD_PRELOAD), or nil. */
+ (NSString *) preloadProblemForExecutable: (NSString *)path;
/* The environment a target gets: the recorder's own, minus anything an
   AppImage runtime injected, plus `additions`. */
+ (NSDictionary *) targetEnvironmentWithAdditions: (NSDictionary *)additions;
+ (NSDictionary *) targetEnvironmentFrom: (NSDictionary *)environment
                               additions: (NSDictionary *)additions;
+ (NSString *) defaultTracePathForExecutable: (NSString *)path
                                    template: (NSString *)templateName;

@end

extern NSString * const GSPRecorderErrorDomain;
