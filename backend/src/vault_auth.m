#import <Foundation/Foundation.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <dispatch/dispatch.h>

// 探测本机生物识别能力（0=none, 1=touch_id, 2=face_id, 3=optic_id），绝不弹窗阻塞。
int32_t potags_biometric_type(void) {
    @autoreleasepool {
        LAContext *ctx = [[LAContext alloc] init];
        NSError *err = nil;
        if (![ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&err]) {
            return 0;
        }
        switch (ctx.biometryType) {
            case LABiometryTypeTouchID: return 1;
            case LABiometryTypeFaceID: return 2;
            default:
                if (@available(macOS 15.0, *)) {
                    if (ctx.biometryType == LABiometryTypeOpticID) return 3;
                }
                return 0;
        }
    }
}

// 显式调用系统 Touch ID / 生物识别验证（仅在 GUI 前台用户主动请求 Touch ID 解锁时调用）。
bool potags_biometric_verify(const char *reason_utf8, uint32_t timeout_sec) {
    @autoreleasepool {
        LAContext *ctx = [[LAContext alloc] init];
        NSError *err = nil;
        if (![ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&err]) {
            return false;
        }
        NSString *reason = (reason_utf8 && reason_utf8[0] != '\0')
            ? [NSString stringWithUTF8String:reason_utf8]
            : nil;
        if (!reason || reason.length == 0) {
            reason = @"解锁 POTags 私密保险箱";
        }
        __block BOOL ok = NO;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [ctx evaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
            localizedReason:reason
                      reply:^(BOOL success, NSError * _Nullable error) {
            (void)error;
            ok = success;
            dispatch_semaphore_signal(sem);
        }];
        uint32_t wait_s = timeout_sec > 0 ? timeout_sec : 30;
        long timed_out = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)wait_s * NSEC_PER_SEC));
        if (timed_out != 0) {
            [ctx invalidate];
            return false;
        }
        return ok;
    }
}
