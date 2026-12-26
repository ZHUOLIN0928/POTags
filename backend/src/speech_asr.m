#import <Foundation/Foundation.h>
#import <Speech/Speech.h>
#import <dispatch/dispatch.h>
#import <os/lock.h>
#import <math.h>
#import <string.h>

// 授权状态编码：0=not_determined, 1=denied, 2=restricted, 3=authorized
int32_t potags_speech_auth_status(void) {
    @autoreleasepool {
        switch ([SFSpeechRecognizer authorizationStatus]) {
            case SFSpeechRecognizerAuthorizationStatusNotDetermined: return 0;
            case SFSpeechRecognizerAuthorizationStatusDenied: return 1;
            case SFSpeechRecognizerAuthorizationStatusRestricted: return 2;
            case SFSpeechRecognizerAuthorizationStatusAuthorized: return 3;
            default: return 0;
        }
    }
}

// 探测指定 locale（如 "zh-CN" / "en-US"）是否支持纯本地离线识别（无需联网、零额外权重）。
bool potags_speech_on_device_ready(const char *locale_id) {
    @autoreleasepool {
        if (!locale_id || locale_id[0] == '\0') return false;
        NSString *lid = [NSString stringWithUTF8String:locale_id];
        if (!lid) return false;
        SFSpeechRecognizer *rec = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:lid]];
        return rec != nil && rec.isAvailable && rec.supportsOnDeviceRecognition;
    }
}

// 仅在系统已授权（auth == Authorized）时调用 Apple Speech 本地离线识别，返回 JSON 字节数：
// {"locale":"zh-CN","full_text":"...","words":[{"start_ms":100,"end_ms":520,"text":"你好","confidence":0.94}]}
// 返回值：>0 为写入的 JSON 长度；0 表示无有效人声文本；-1 未授权；-2 离线引擎不可用；-3 识别异常；-4 超时；-5 缓冲不足。
int64_t potags_speech_transcribe_file_json(
    const char *path,
    const char *locale_id,
    uint32_t timeout_sec,
    char *out_buf,
    size_t out_cap
) {
    @autoreleasepool {
        if (!path || !locale_id || !out_buf || out_cap < 64) return -3;
        if ([SFSpeechRecognizer authorizationStatus] != SFSpeechRecognizerAuthorizationStatusAuthorized) {
            return -1;
        }
        NSString *lid = [NSString stringWithUTF8String:locale_id];
        if (!lid) return -3;
        SFSpeechRecognizer *rec = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:lid]];
        if (!rec || !rec.isAvailable || !rec.supportsOnDeviceRecognition) {
            return -2;
        }

        NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
        if (!url) return -3;

        SFSpeechURLRecognitionRequest *req = [[SFSpeechURLRecognitionRequest alloc] initWithURL:url];
        req.requiresOnDeviceRecognition = YES;
        req.shouldReportPartialResults = NO;
        if (@available(macOS 13.0, *)) {
            req.addsPunctuation = YES;
        }

        __block os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
        __block SFSpeechRecognitionResult *finalResult = nil;
        __block NSError *finalError = nil;
        __block BOOL finished = NO;
        __block BOOL timedOut = NO;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);

        SFSpeechRecognitionTask *task = [rec recognitionTaskWithRequest:req
                                                          resultHandler:^(SFSpeechRecognitionResult * _Nullable result, NSError * _Nullable error) {
            BOOL shouldSignal = NO;
            os_unfair_lock_lock(&lock);
            if (!timedOut && !finished) {
                if (result && result.isFinal) {
                    finalResult = result;
                    finished = YES;
                    shouldSignal = YES;
                } else if (error) {
                    finalError = error;
                    finished = YES;
                    shouldSignal = YES;
                }
            }
            os_unfair_lock_unlock(&lock);
            if (shouldSignal) dispatch_semaphore_signal(sem);
        }];
        if (!task) return -3;

        uint32_t wait_s = timeout_sec > 0 ? timeout_sec : 30;
        long timed_out = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)wait_s * NSEC_PER_SEC));
        if (timed_out != 0) {
            os_unfair_lock_lock(&lock);
            timedOut = YES;
            os_unfair_lock_unlock(&lock);
            [task cancel];
            return -4;
        }
        os_unfair_lock_lock(&lock);
        SFSpeechRecognitionResult *resCopy = finalResult;
        NSError *errCopy = finalError;
        os_unfair_lock_unlock(&lock);
        if (errCopy) {
            return -3;
        }
        if (!resCopy) {
            return 0;
        }

        SFTranscription *trans = resCopy.bestTranscription;
        NSString *fullText = trans.formattedString ?: @"";
        if (fullText.length == 0) return 0;

        NSMutableArray *words = [NSMutableArray arrayWithCapacity:trans.segments.count];
        for (SFTranscriptionSegment *seg in trans.segments) {
            uint64_t startMs = (uint64_t)llround(fmax(0.0, seg.timestamp) * 1000.0);
            uint64_t durMs = (uint64_t)llround(fmax(0.0, seg.duration) * 1000.0);
            [words addObject:@{
                @"start_ms": @(startMs),
                @"end_ms": @(startMs + durMs),
                @"text": seg.substring ?: @"",
                @"confidence": @((double)seg.confidence),
            }];
        }

        NSDictionary *payload = @{
            @"locale": lid,
            @"full_text": fullText,
            @"words": words,
        };
        NSError *jsonErr = nil;
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&jsonErr];
        if (jsonErr || !jsonData) {
            return -3;
        }
        if (jsonData.length >= out_cap) {
            return -5;
        }
        memcpy(out_buf, jsonData.bytes, jsonData.length);
        out_buf[jsonData.length] = '\0';
        return (int64_t)jsonData.length;
    }
}
