#import "CommandBridge.h"
#import <ios_system/ios_system.h>
#import <unistd.h>
#import <pthread.h>
#import <time.h>
#import <errno.h>
#import <sys/stat.h>
#import <dispatch/dispatch.h>
#import "PythonRuntimeBridge.h"

// The outer runtime lock permits only one host command invocation. Pipeline
// callbacks retain the owner while they wait for the dedicated Python worker
// or in-process Actell host bridge.
static CommandExecution *currentExecution;
static pthread_mutex_t pythonOwnerLock = PTHREAD_MUTEX_INITIALIZER;
// Exported by the pinned ios_system v3.0.6 binary. It consumes the name.
extern void ios_releasePythonLibraryName(char *name);
@interface CommandExecution (CooperativeEntries)
- (int)runPython:(int)argc arguments:(char **)argv;
- (int)runHostTool:(int)argc arguments:(char **)argv;
@end

__attribute__((visibility("default"))) int actell_python_main(int argc, char **argv) {
    int previousCancellation;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &previousCancellation);
    pthread_mutex_lock(&pythonOwnerLock);
    CommandExecution *owner = currentExecution;
    pthread_mutex_unlock(&pythonOwnerLock);
    int status = owner ? [owner runPython:argc arguments:argv] : 130;
    // Upstream's Python cleanup assumes its interpreter owns stdin and skips
    // fclose even for pipeline input. Our interpreter owns duplicated FDs.
    // Release its single interpreter slot explicitly, then select ordinary
    // command cleanup so upstream closes the original pipe it allocated.
    ios_releasePythonLibraryName(strdup("Python"));
    if (argc > 0 && argv[0][0]) argv[0][0] = 'a';
    // Pending pthread cancellation can only resume after Python releases all
    // command streams and objects, never while its worker is still executing.
    pthread_setcancelstate(previousCancellation, NULL);
    return status;
}

__attribute__((visibility("default"))) int actell_tool_main(int argc, char **argv) {
    int previousCancellation;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &previousCancellation);
    pthread_mutex_lock(&pythonOwnerLock);
    CommandExecution *owner = currentExecution;
    pthread_mutex_unlock(&pythonOwnerLock);
    int status = owner ? [owner runHostTool:argc arguments:argv] : 130;
    pthread_setcancelstate(previousCancellation, NULL);
    return status;
}

static const NSUInteger outputLimit = 65536;
static const NSUInteger hostInputLimit = 4 * 1024 * 1024;
static const char sessionKey[] = "actell-command-tools";
// The upstream runtime has process-global session state: serialize every caller,
// including callers that do not use the Swift actor.
static pthread_mutex_t runtimeLock = PTHREAD_MUTEX_INITIALIZER;

static void writeLineToStream(FILE *stream, NSString *text) {
    if (!stream || text.length == 0) return;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length > 0) {
        fwrite(data.bytes, 1, data.length, stream);
        const char *bytes = (const char *)data.bytes;
        if (bytes[data.length - 1] != '\n') {
            fputc('\n', stream);
        }
    }
    fflush(stream);
}

static NSString *encodeHostErrorJSON(NSString *tool, NSString *code, NSString *outcomeKind, NSString *message) {
    NSDictionary *envelope = @{
        @"ok": @NO,
        @"tool": tool ?: @"",
        @"error": @{
            @"code": code ?: @"invalid_arguments",
            @"outcome_kind": outcomeKind ?: @"validation_failed",
            @"message": message ?: @"Invalid actell CLI arguments.",
            @"retryable": @NO
        }
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:envelope options:NSJSONWritingSortedKeys error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
                : @"{\"ok\":false,\"error\":{\"code\":\"invalid_arguments\",\"outcome_kind\":\"validation_failed\"}}";
}

static NSString * _Nullable readStreamBounded(FILE *stream, NSUInteger limit, BOOL *tooLarge) {
    if (tooLarge) *tooLarge = NO;
    if (!stream) return @"";
    NSMutableData *buffer = [NSMutableData data];
    char chunk[4096];
    while (YES) {
        size_t count = fread(chunk, 1, sizeof(chunk), stream);
        if (count > 0) {
            if (buffer.length + count > limit) {
                if (tooLarge) *tooLarge = YES;
                return nil;
            }
            [buffer appendBytes:chunk length:count];
        }
        if (count < sizeof(chunk)) {
            if (ferror(stream)) {
                clearerr(stream);
                if (errno == EINTR) continue;
                return nil;
            }
            break;
        }
    }
    return [[NSString alloc] initWithData:buffer encoding:NSUTF8StringEncoding];
}

@implementation CommandExecution {
    NSCondition *_stateLock;
    BOOL _cancelled;
    BOOL _active;
    BOOL _timedOut;
    NSUInteger _cooperativeActive;
    ActellCancellationToken *_cancellationToken;
    ActellHostInvoker _hostInvoker;
    NSArray<NSString *> *_availableHostTools;
}
+ (NSArray<NSString *> *)availableCommands {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"commandDictionary" ofType:@"plist"];
    NSDictionary *commands = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    return commands ? [commands.allKeys sortedArrayUsingSelector:@selector(compare:)] : @[];
}
- (instancetype)init {
    if ((self = [super init])) {
        _stateLock = [NSCondition new];
        _cancellationToken = [ActellCancellationToken new];
    }
    return self;
}
- (void)cancel {
    [_stateLock lock];
    _cancelled = YES;
    ActellCancellationToken *token = _cancellationToken;
    [_stateLock unlock];
    [token cancel];
}
- (int)runPython:(int)argc arguments:(char **)argv {
    [_stateLock lock];
    if (!_active || _cancelled || _timedOut) { [_stateLock unlock]; return 130; }
    _cooperativeActive++;
    ActellCancellationToken *token = _cancellationToken;
    ActellHostInvoker invoker = _hostInvoker;
    NSArray<NSString *> *tools = _availableHostTools;
    [_stateLock unlock];
    NSMutableArray<NSString *> *arguments = [NSMutableArray new];
    for (int i = 0; i < argc; i++) {
        NSString *value = [NSString stringWithUTF8String:argv[i]];
        if (!value) {
            [_stateLock lock]; _cooperativeActive--; [_stateLock broadcast]; [_stateLock unlock];
            return 2;
        }
        [arguments addObject:value];
    }
    int result = [[ActellPythonRuntime shared] runArguments:arguments
                                                      input:thread_stdin
                                                     output:thread_stdout
                                                      error:thread_stderr
                                                  directory:NSFileManager.defaultManager.currentDirectoryPath
                                               cancellation:token
                                                hostInvoker:invoker
                                         availableHostTools:tools];
    [_stateLock lock]; _cooperativeActive--; [_stateLock broadcast]; [_stateLock unlock];
    return result;
}
- (int)runHostTool:(int)argc arguments:(char **)argv {
    [_stateLock lock];
    if (!_active || _cancelled || _timedOut) { [_stateLock unlock]; return 130; }
    _cooperativeActive++;
    ActellCancellationToken *token = _cancellationToken;
    ActellHostInvoker invoker = _hostInvoker;
    NSArray<NSString *> *tools = _availableHostTools ?: @[];
    [_stateLock unlock];

    int status = 2;
    @autoreleasepool {
        NSMutableArray<NSString *> *arguments = [NSMutableArray new];
        BOOL validUTF8 = YES;
        for (int i = 0; i < argc; i++) {
            NSString *value = [NSString stringWithUTF8String:argv[i]];
            if (!value) { validUTF8 = NO; break; }
            [arguments addObject:value];
        }
        if (!validUTF8 || arguments.count < 2) {
            writeLineToStream(thread_stdout, encodeHostErrorJSON(@"", @"invalid_arguments", @"validation_failed",
                @"Usage: actell <tool> [<json> | - | --file <path>] | actell --list | actell --help"));
            status = 2;
        } else {
            NSString *first = arguments[1];
            if ([first isEqualToString:@"--help"] || [first isEqualToString:@"-h"]) {
                writeLineToStream(thread_stdout,
                    @"Usage: actell <tool> [<json> | - | --file <path>]\n"
                    @"       actell --list\n"
                    @"Invoke an authorized Actell host tool and print a JSON response envelope.");
                status = 0;
            } else if ([first isEqualToString:@"--list"] || [first isEqualToString:@"-l"]) {
                NSDictionary *envelope = @{ @"ok": @YES, @"tools": tools };
                NSData *data = [NSJSONSerialization dataWithJSONObject:envelope options:NSJSONWritingSortedKeys error:nil];
                NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{\"ok\":true,\"tools\":[]}";
                writeLineToStream(thread_stdout, json);
                status = 0;
            } else if (!invoker) {
                writeLineToStream(thread_stdout, encodeHostErrorJSON(first, @"bridge_unavailable", @"denied",
                    @"Host CLI bridge is not available in this context."));
                status = 3;
            } else {
                NSString *payload = nil;
                NSString *parseError = nil;
                if (arguments.count == 2) {
                    BOOL tooLarge = NO;
                    NSString *raw = readStreamBounded(thread_stdin, hostInputLimit, &tooLarge);
                    if (tooLarge) {
                        parseError = @"Host tool stdin payload exceeds 4 MiB limit.";
                    } else if (!raw) {
                        parseError = @"Host tool stdin payload must be valid UTF-8.";
                    } else {
                        NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        payload = trimmed.length > 0 ? trimmed : @"{}";
                    }
                } else if (arguments.count == 3) {
                    NSString *arg = arguments[2];
                    if ([arg isEqualToString:@"-"]) {
                        BOOL tooLarge = NO;
                        NSString *raw = readStreamBounded(thread_stdin, hostInputLimit, &tooLarge);
                        if (tooLarge) {
                            parseError = @"Host tool stdin payload exceeds 4 MiB limit.";
                        } else if (!raw) {
                            parseError = @"Host tool stdin payload must be valid UTF-8.";
                        } else {
                            NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                            payload = trimmed.length > 0 ? trimmed : @"{}";
                        }
                    } else {
                        payload = arg;
                    }
                } else if (arguments.count == 4 && [arguments[2] isEqualToString:@"--file"]) {
                    NSString *path = arguments[3];
                    NSError *readError = nil;
                    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:&readError];
                    unsigned long long size = [attributes fileSize];
                    if (readError || ![attributes.fileType isEqualToString:NSFileTypeRegular]) {
                        parseError = @"Payload file could not be opened as a regular file.";
                    } else if (size > hostInputLimit) {
                        parseError = @"Payload file exceeds 4 MiB limit.";
                    } else {
                        NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readError];
                        if (readError || !data) {
                            parseError = @"Payload file could not be read.";
                        } else {
                            payload = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                            if (!payload) parseError = @"Payload file must be valid UTF-8.";
                        }
                    }
                } else {
                    parseError = @"Expected a single JSON payload argument, '-', or '--file <path>'.";
                }

                if (parseError || !payload) {
                    writeLineToStream(thread_stdout, encodeHostErrorJSON(first, @"invalid_arguments", @"validation_failed", parseError));
                    status = 2;
                } else {
                    NSDictionary<NSString *, id> *response = invoker(first, payload, 0.0, token);
                    NSString *stdoutText = [response[@"stdout"] isKindOfClass:[NSString class]] ? response[@"stdout"] : @"";
                    NSString *stderrText = [response[@"stderr"] isKindOfClass:[NSString class]] ? response[@"stderr"] : @"";
                    writeLineToStream(thread_stdout, stdoutText);
                    writeLineToStream(thread_stderr, stderrText);
                    if (token.isCancelled || [response[@"cancelled"] boolValue]) {
                        status = 130;
                    } else {
                        status = [response[@"exitCode"] isKindOfClass:[NSNumber class]] ? [response[@"exitCode"] intValue] : 5;
                    }
                }
            }
        }
    }

    [_stateLock lock]; _cooperativeActive--; [_stateLock broadcast]; [_stateLock unlock];
    return status;
}
- (NSDictionary<NSString *, id> *)run:(NSString *)command directory:(NSURL *)directory timeout:(double)timeout {
    return [self run:command directory:directory timeout:timeout hostInvoker:nil availableHostTools:nil];
}
- (NSDictionary<NSString *, id> *)run:(NSString *)command
                            directory:(NSURL *)directory
                              timeout:(double)timeout
                          hostInvoker:(nullable ActellHostInvoker)hostInvoker
                   availableHostTools:(nullable NSArray<NSString *> *)availableHostTools {
    pthread_mutex_lock(&runtimeLock);
    [_stateLock lock];
    if (_cancelled) {
        [_stateLock unlock]; pthread_mutex_unlock(&runtimeLock);
        return @{ @"stdout": @"", @"stderr": @"", @"exitCode": @130, @"truncated": @NO, @"timedOut": @NO };
    }
    _hostInvoker = [hostInvoker copy];
    _availableHostTools = [availableHostTools copy];
    [_stateLock unlock];
    if (![[NSBundle mainBundle] pathForResource:@"commandDictionary" ofType:@"plist"]) {
        pthread_mutex_unlock(&runtimeLock);
        return @{ @"stdout": @"", @"stderr": @"Missing commandDictionary.plist in app resources", @"exitCode": @127, @"truncated": @NO, @"timedOut": @NO };
    }
    int outPipe[2] = {-1, -1}, errPipe[2] = {-1, -1};
    FILE *input = fopen("/dev/null", "r");
    if (!input || pipe(outPipe) != 0 || pipe(errPipe) != 0) {
        if (input) fclose(input);
        for (int i = 0; i < 2; i++) { if (outPipe[i] >= 0) close(outPipe[i]); if (errPipe[i] >= 0) close(errPipe[i]); }
        pthread_mutex_unlock(&runtimeLock);
        return @{ @"stdout": @"", @"stderr": @"Cannot create command streams", @"exitCode": @127, @"truncated": @NO, @"timedOut": @NO };
    }
    FILE *output = fdopen(outPipe[1], "w"), *error = fdopen(errPipe[1], "w");
    if (!output || !error) {
        fclose(input);
        if (output) fclose(output); else close(outPipe[1]);
        if (error) fclose(error); else close(errPipe[1]);
        close(outPipe[0]); close(errPipe[0]); pthread_mutex_unlock(&runtimeLock);
        return @{ @"stdout": @"", @"stderr": @"Cannot open command streams", @"exitCode": @127, @"truncated": @NO, @"timedOut": @NO };
    }
    NSMutableData *outData = [NSMutableData data], *errData = [NSMutableData data];
    __block BOOL outTruncated = NO, errTruncated = NO;
    dispatch_group_t readers = dispatch_group_create();
    void (^drain)(int, NSMutableData *, BOOL *) = ^(int fd, NSMutableData *data, BOOL *truncated) {
        char bytes[4096]; ssize_t count;
        while (YES) {
            count = read(fd, bytes, sizeof(bytes));
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) break;
            NSUInteger available = outputLimit - data.length;
            NSUInteger keep = MIN((NSUInteger)count, available);
            if (keep) [data appendBytes:bytes length:keep];
            if (keep < (NSUInteger)count) *truncated = YES;
        }
        close(fd);
    };
    int outRead = outPipe[0], errRead = errPipe[0];
    dispatch_group_async(readers, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ drain(outRead, outData, &outTruncated); });
    dispatch_group_async(readers, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ drain(errRead, errData, &errTruncated); });
    NSString *previousDirectory = [NSFileManager.defaultManager currentDirectoryPath];
    [_stateLock lock];
    ios_switchSession(sessionKey);
    ios_setContext(sessionKey); // Reusing this session then avoids upstream cwd switching.
    FILE *previousInput = thread_stdin, *previousOutput = thread_stdout, *previousError = thread_stderr;
    bool previousSideLoading = sideLoading, previousJoin = joinMainThread;
    void *previousContext = thread_context;
    thread_context = (void *)sessionKey;
    // Initialize only the generated registry; no optional module dictionaries are needed.
    sideLoading = false;
    (void)commandsAsArray();
    // ios_system otherwise tries to dispatch a second, unbundled Python
    // framework for concurrent pipeline interpreters.
    numPythonInterpreters = 1;
    sideLoading = true; joinMainThread = true;
    ios_setDirectoryURL(directory);
    // getcwd and Foundation can spell the same directory as /private/var
    // and /var. Compare filesystem identity, not normalized path strings.
    struct stat currentDirectoryInfo, targetDirectoryInfo;
    BOOL directoryReady = stat(".", &currentDirectoryInfo) == 0
        && stat(directory.fileSystemRepresentation, &targetDirectoryInfo) == 0
        && S_ISDIR(targetDirectoryInfo.st_mode)
        && currentDirectoryInfo.st_dev == targetDirectoryInfo.st_dev
        && currentDirectoryInfo.st_ino == targetDirectoryInfo.st_ino;
    ios_setStreams(input, output, error);
    thread_stdin = input; thread_stdout = output; thread_stderr = error;
    _active = YES;
    pthread_mutex_lock(&pythonOwnerLock); currentExecution = self; pthread_mutex_unlock(&pythonOwnerLock);
    [_stateLock unlock];
    __block BOOL timedOut = NO;
    uint64_t started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    dispatch_queue_t watchdogQueue = dispatch_queue_create("actell.command.watchdog", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, watchdogQueue);
    dispatch_source_set_timer(watchdog, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), 100 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(watchdog, ^{
        BOOL shouldCancelToken = NO;
        ActellCancellationToken *token = nil;
        [self->_stateLock lock];
        if (self->_active) {
            double elapsed = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - started) / 1e9;
            if (elapsed >= timeout) { timedOut = YES; self->_timedOut = YES; }
            if (self->_cancelled || timedOut) {
                shouldCancelToken = YES;
                token = self->_cancellationToken;
                // ios_system's currentSession is thread-local, including on the watchdog queue.
                if (self->_cooperativeActive == 0) {
                    ios_switchSession(sessionKey);
                    ios_kill();
                }
            }
        }
        [self->_stateLock unlock];
        if (shouldCancelToken) {
            [token cancel];
        }
    });
    dispatch_resume(watchdog);
    // A fresh library-local environment and aliases prevent cross-invocation leakage.
    extern char **environ;
    storeEnvironment(environ);
    NSString *caBundle = [[NSBundle mainBundle] pathForResource:@"curl-ca-bundle" ofType:@"pem"];
    BOOL injectedProcessCABundle = NO;
    if (caBundle && !ios_getenv("CURL_CA_BUNDLE")) {
        const char *caPath = caBundle.fileSystemRepresentation;
        ios_setenv("CURL_CA_BUNDLE", caPath, 1);
        // curl_ios's curl_getenv() calls libc getenv() rather than ios_getenv().
        // Mirror CURL_CA_BUNDLE into process environ only for this locked invocation.
        if (!getenv("CURL_CA_BUNDLE")) {
            setenv("CURL_CA_BUNDLE", caPath, 1);
            injectedProcessCABundle = YES;
        }
    }
    int status;
    if (directoryReady) {
        ios_system("unalias -a");
        status = ios_system(command.UTF8String);
    } else {
        fprintf(error, "Cannot enter command working directory\n");
        status = 1;
    }
    if (injectedProcessCABundle) {
        unsetenv("CURL_CA_BUNDLE");
    }
    [_stateLock lock];
    // Even if upstream returns early for a detached shell command, no Python
    // or host-bridge worker may outlive the owner of its streams, cwd and watchdog.
    while (_cooperativeActive) [_stateLock wait];
    _active = NO;
    _hostInvoker = nil;
    _availableHostTools = nil;
    [_stateLock unlock];
    pthread_mutex_lock(&pythonOwnerLock); currentExecution = nil; pthread_mutex_unlock(&pythonOwnerLock);
    dispatch_source_cancel(watchdog);
    dispatch_sync(watchdogQueue, ^{});
    storeEnvironment(environ);
    if (previousDirectory) [NSFileManager.defaultManager changeCurrentDirectoryPath:previousDirectory];
    fflush(output); fflush(error);
    ios_setStreams(NULL, NULL, NULL);
    thread_stdin = previousInput; thread_stdout = previousOutput; thread_stderr = previousError;
    thread_context = previousContext;
    sideLoading = previousSideLoading; joinMainThread = previousJoin;
    fclose(input); fclose(output); fclose(error);
    dispatch_group_wait(readers, DISPATCH_TIME_FOREVER);
    // Keep the one runtime session for reuse; upstream closeSession does not free its allocation.
    pthread_mutex_unlock(&runtimeLock);
    // Preserve bytes for Swift's lossy UTF-8 decoder. The capture limit can
    // split a multibyte scalar; never reinterpret the whole stream as Latin-1.
    return @{ @"stdout": outData, @"stderr": errData, @"exitCode": @(timedOut ? 124 : status),
              @"truncated": @(outTruncated || errTruncated), @"timedOut": @(timedOut) };
}
@end
