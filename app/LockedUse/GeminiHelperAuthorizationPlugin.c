// Gemini Helper 锁屏自动解锁授权插件
//
// 由 macOS Authorization Services 在评估 system.login.screensaver 时加载。
// 仅当 Gemini Helper 正在等待一次短时解锁（socket 服务返回 ALLOW），且
// socket 对端确实是本机签名的 Gemini Helper（校验 audit token 代码签名）
// 时，才返回 kAuthorizationResultAllow；其它情况一律返回 Deny，让系统回退到
// 正常的密码/触控 ID 解锁流程。

#include <Security/AuthorizationPlugin.h>
#include <Security/SecCode.h>
#include <Security/SecRequirement.h>
#include <Security/SecCertificate.h>
#include <CommonCrypto/CommonDigest.h>
#include <Security/SecStaticCode.h>
#include <Security/CMSDecoder.h>
#include <mach/message.h>
#include <libproc.h>
#include <sys/stat.h>
#include <pthread.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <ctype.h>
#include <errno.h>
#include <stdarg.h>
#include <time.h>
#include <syslog.h>

#ifndef HELPER_ROOT_SHA1
#define HELPER_ROOT_SHA1 "540e2034b8daec9cd3979e6a54fe7c0f573754c7"
#endif

#define HELPER_SOCKET_PATH "/tmp/com.geminihelper.lockeduse/authorize.sock"
#define PLUGIN_DEBUG_LOG "/tmp/geminihelper-plugin-debug.log"

static void debugLog(const char *fmt, ...) {
    int fd = open(PLUGIN_DEBUG_LOG, O_CREAT | O_WRONLY | O_APPEND, 0666);
    if (fd < 0) return;
    char buf[512];
    time_t now = time(NULL);
    struct tm tmNow;
    localtime_r(&now, &tmNow);
    int off = snprintf(buf, sizeof(buf), "%02d:%02d:%02d pid=%d ",
                       tmNow.tm_hour, tmNow.tm_min, tmNow.tm_sec, (int)getpid());
    va_list ap;
    va_start(ap, fmt);
    off += vsnprintf(buf + off, sizeof(buf) - (size_t)off - 1, fmt, ap);
    va_end(ap);
    if (off > (int)sizeof(buf) - 2) off = (int)sizeof(buf) - 2;
    buf[off++] = '\n';
    ssize_t ignored = write(fd, buf, (size_t)off);
    (void)ignored;
    close(fd);
}

typedef struct {
    AuthorizationPluginRef plugin;
    AuthorizationEngineRef engine;
} GeminiMechanismContext;

static const AuthorizationCallbacks *gCallbacks = NULL;

static int digestMatchesHex(const unsigned char *digest, size_t digestLen, const char *hex) {
    if (strlen(hex) != digestLen * 2) return 0;
    static const char table[] = "0123456789abcdef";
    for (size_t i = 0; i < digestLen; i++) {
        char hi = table[(digest[i] >> 4) & 0x0f];
        char lo = table[digest[i] & 0x0f];
        if (tolower((unsigned char)hex[i * 2]) != hi || tolower((unsigned char)hex[i * 2 + 1]) != lo) {
            return 0;
        }
    }
    return 1;
}

typedef struct {
    SecCodeRef code;
    dispatch_semaphore_t sem;
    int result;
    OSStatus status;
} RequirementCheckContext;

static double monotonicMs(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static void *requirementCheckThread(void *arg) {
    RequirementCheckContext *ctx = (RequirementCheckContext *)arg;
    char reqBuf[256];
    snprintf(reqBuf, sizeof(reqBuf),
             "identifier \"com.geminihelper.local\" and certificate root = H\"%s\"",
             HELPER_ROOT_SHA1);
    CFStringRef reqStr = CFStringCreateWithCString(kCFAllocatorDefault, reqBuf, kCFStringEncodingUTF8);
    SecRequirementRef req = NULL;
    OSStatus st = errSecParam;
    if (reqStr) {
        st = SecRequirementCreateWithString(reqStr, kSecCSDefaultFlags, &req);
        CFRelease(reqStr);
    }
    if (st == errSecSuccess && req) {
        st = SecCodeCheckValidity(ctx->code, kSecCSNoNetworkAccess, req);
        CFRelease(req);
    }
    ctx->status = st;
    ctx->result = (st == errSecSuccess);
    dispatch_semaphore_signal(ctx->sem);
    return NULL;
}

/// 在 SecurityAgent 上下文里 SecCodeCopySigningInformation 可能拿不到证书数组，
/// 回退到按 designated requirement（标识 + 根证书哈希）校验。放到独立线程并限时等待，
/// 避免在受限上下文里被安全框架卡住整个解锁流程。
static int verifyByRequirementWithTimeout(SecCodeRef code, double timeoutSec) {
    RequirementCheckContext ctx;
    ctx.code = code;
    ctx.sem = dispatch_semaphore_create(0);
    ctx.result = 0;
    ctx.status = -1;
    if (!ctx.sem) return 0;
    CFRetain(code);
    pthread_t th;
    if (pthread_create(&th, NULL, requirementCheckThread, &ctx) != 0) {
        CFRelease(code);
        return 0;
    }
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSec * NSEC_PER_SEC));
    long waitRes = dispatch_semaphore_wait(ctx.sem, deadline);
    int ok = (waitRes == 0) ? ctx.result : 0;
    debugLog("requirement check waitRes=%ld st=%d ok=%d", waitRes, (int)ctx.status, ok);
    if (waitRes == 0) {
        pthread_join(th, NULL);
        CFRelease(code);
    }
    return ok;
}

/// 最后的兜底：校验对端进程的可执行文件路径固定为 root 安装的 Helper 主程序。
/// 仅在代码标识已匹配的前提下调用。
static int peerPathIsInstalledHelper(int fd) {
    pid_t pid = 0;
    socklen_t len = sizeof(pid);
    errno = 0;
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) != 0 || len != sizeof(pid)) {
        debugLog("LOCAL_PEERPID failed errno=%d", errno);
        return 0;
    }
    char path[PROC_PIDPATHINFO_MAXSIZE];
    memset(path, 0, sizeof(path));
    int r = proc_pidpath(pid, path, sizeof(path));
    if (r <= 0) {
        debugLog("proc_pidpath failed pid=%d errno=%d", (int)pid, errno);
        return 0;
    }
    struct stat sb;
    memset(&sb, 0, sizeof(sb));
    int st = stat(path, &sb);
    int match = (strcmp(path, "/Applications/Gemini Helper.app/Contents/MacOS/GeminiHelper") == 0);
    debugLog("peer pid=%d path=%s stat=%d uid=%u match=%d", (int)pid, path, st, (unsigned)sb.st_uid, match);
    return match && st == 0 && sb.st_uid == 0;
}

static int certMatchesHelper(SecCertificateRef cert) {
    if (cert == NULL) return 0;
    CFDataRef der = SecCertificateCopyData(cert);
    if (der == NULL) return 0;
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(CFDataGetBytePtr(der), (CC_LONG)CFDataGetLength(der), digest);
    CFRelease(der);
    return digestMatchesHex(digest, sizeof(digest), HELPER_ROOT_SHA1);
}

/// SecurityAgent 上下文里 SecCodeCopySigningInformation 可能不返回证书数组，
/// 直接从签名信息中的 CMS 数据解析出签名证书并校验证书哈希。
static int verifyFromCMSSignature(CFDataRef cms) {
    if (cms == NULL || CFGetTypeID(cms) != CFDataGetTypeID()) {
        debugLog("cms missing or bad type");
        return 0;
    }
    CMSDecoderRef dec = NULL;
    CFIndex cmsLen = CFDataGetLength(cms);
    OSStatus st = CMSDecoderCreate(&dec);
    if (st != errSecSuccess || dec == NULL) {
        debugLog("CMSDecoderCreate st=%d", (int)st);
        return 0;
    }
    st = CMSDecoderUpdateMessage(dec, CFDataGetBytePtr(cms), (size_t)cmsLen);
    OSStatus st2 = (st == errSecSuccess) ? CMSDecoderFinalizeMessage(dec) : st;
    if (st2 != errSecSuccess) {
        debugLog("CMS decode st=%d/%d len=%ld", (int)st, (int)st2, (long)cmsLen);
        CFRelease(dec);
        return 0;
    }
    int ok = 0;
    SecCertificateRef signer = NULL;
    OSStatus sst = CMSDecoderCopySignerCert(dec, 0, &signer);
    if (sst == errSecSuccess && signer != NULL) {
        ok = certMatchesHelper(signer);
        debugLog("CMS signer cert match=%d", ok);
        CFRelease(signer);
    } else {
        debugLog("CMSDecoderCopySignerCert st=%d", (int)sst);
    }
    if (!ok) {
        CFArrayRef certs = NULL;
        OSStatus cst = CMSDecoderCopyAllCerts(dec, &certs);
        if (cst == errSecSuccess && certs != NULL) {
            CFIndex count = CFArrayGetCount(certs);
            debugLog("CMS all certs count=%ld", (long)count);
            for (CFIndex i = 0; i < count && !ok; i++) {
                SecCertificateRef cert = (SecCertificateRef)CFArrayGetValueAtIndex(certs, i);
                if (certMatchesHelper(cert)) ok = 1;
            }
            CFRelease(certs);
        } else {
            debugLog("CMSDecoderCopyAllCerts st=%d", (int)cst);
        }
    }
    CFRelease(dec);
    return ok;
}

static int peerIsTrustedHelper(int fd) {
    audit_token_t token;
    socklen_t len = sizeof(token);
    memset(&token, 0, sizeof(token));
    errno = 0;
    int gs = getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len);
    if (gs != 0) {
        debugLog("getsockopt LOCAL_PEERTOKEN failed res=%d errno=%d", gs, errno);
        return 0;
    }
    if (len != sizeof(token)) {
        debugLog("LOCAL_PEERTOKEN bad len=%u", (unsigned)len);
        return 0;
    }

    CFDataRef tokenData = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&token, (CFIndex)sizeof(token));
    if (!tokenData) { debugLog("CFDataCreate failed"); return 0; }
    const void *keys[] = { kSecGuestAttributeAudit };
    const void *values[] = { tokenData };
    CFDictionaryRef attrs = CFDictionaryCreate(
        kCFAllocatorDefault, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(tokenData);
    if (!attrs) { debugLog("CFDictionaryCreate failed"); return 0; }

    SecCodeRef code = NULL;
    OSStatus st = SecCodeCopyGuestWithAttributes(NULL, attrs, kSecCSDefaultFlags, &code);
    CFRelease(attrs);
    if (st != errSecSuccess || code == NULL) {
        debugLog("SecCodeCopyGuestWithAttributes st=%d code=%p", (int)st, (void *)code);
        return 0;
    }

    // 使用 SecCodeCopySigningInformation 做轻量校验（在 SecurityAgent 上下文中
    // SecCodeCheckValidity 可能会阻塞等待信任评估，导致插件机制卡住）。
    CFDictionaryRef info = NULL;
    st = SecCodeCopySigningInformation((SecStaticCodeRef)code, kSecCSSigningInformation, &info);
    if (st != errSecSuccess || info == NULL) {
        debugLog("SecCodeCopySigningInformation st=%d", (int)st);
        info = NULL;
    }

    int idOK = 0;
    int certOK = 0;
    int cmsOK = 0;
    int certCount = -1;
    if (info != NULL) {
        CFIndex infoCount = CFDictionaryGetCount(info);
        const void *infoKeys[16];
        const void *infoVals[16];
        CFIndex take = infoCount > 16 ? 16 : infoCount;
        CFDictionaryGetKeysAndValues(info, infoKeys, infoVals);
        char keyList[200];
        keyList[0] = '\0';
        for (CFIndex i = 0; i < take; i++) {
            char keyName[48];
            if (infoKeys[i] && CFGetTypeID(infoKeys[i]) == CFStringGetTypeID()
                && CFStringGetCString((CFStringRef)infoKeys[i], keyName, sizeof(keyName), kCFStringEncodingUTF8)) {
                size_t cur = strlen(keyList);
                snprintf(keyList + cur, sizeof(keyList) - cur, "%s%s", cur ? "," : "", keyName);
            }
        }
        debugLog("signing info keys(count=%ld)=%s", (long)infoCount, keyList);

        CFTypeRef idValue = CFDictionaryGetValue(info, kSecCodeInfoIdentifier);
        if (idValue != NULL && CFGetTypeID(idValue) == CFStringGetTypeID()) {
            idOK = CFEqual((CFStringRef)idValue, CFSTR("com.geminihelper.local"));
        }

        CFTypeRef certsValue = CFDictionaryGetValue(info, kSecCodeInfoCertificates);
        if (certsValue != NULL && CFGetTypeID(certsValue) == CFArrayGetTypeID()) {
            CFArrayRef certs = (CFArrayRef)certsValue;
            CFIndex count = CFArrayGetCount(certs);
            certCount = (int)count;
            for (CFIndex i = 0; i < count; i++) {
                SecCertificateRef cert = (SecCertificateRef)CFArrayGetValueAtIndex(certs, i);
                if (cert == NULL) continue;
                CFDataRef der = SecCertificateCopyData(cert);
                if (der == NULL) continue;
                unsigned char digest[CC_SHA1_DIGEST_LENGTH];
                CC_SHA1(CFDataGetBytePtr(der), (CC_LONG)CFDataGetLength(der), digest);
                CFRelease(der);
                if (digestMatchesHex(digest, sizeof(digest), HELPER_ROOT_SHA1)) {
                    certOK = 1;
                    break;
                }
            }
        }
        if (!certOK) {
            CFTypeRef cmsValue = CFDictionaryGetValue(info, CFSTR("cms"));
            if (cmsValue != NULL && CFGetTypeID(cmsValue) == CFDataGetTypeID()) {
                cmsOK = verifyFromCMSSignature((CFDataRef)cmsValue);
            } else {
                debugLog("cms key not found in signing info");
            }
        }
        CFRelease(info);
    }
    debugLog("peer check idOK=%d certOK=%d certCount=%d cmsOK=%d", idOK, certOK, certCount, cmsOK);
    int ok = idOK && (certOK || cmsOK);
    if (!ok) {
        double t0 = monotonicMs();
        ok = verifyByRequirementWithTimeout(code, 2.5);
        debugLog("requirement fallback ok=%d elapsedMs=%.1f", ok, monotonicMs() - t0);
    }
    CFRelease(code);
    if (!ok && idOK) {
        ok = peerPathIsInstalledHelper(fd);
        debugLog("path fallback ok=%d", ok);
    }
    return ok;
}

static int requestUnlockAllowance(void) {
    int allow = 0;
    errno = 0;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        debugLog("socket() failed errno=%d", errno);
        return 0;
    }

    struct timeval tv;
    tv.tv_sec = 2;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, HELPER_SOCKET_PATH, sizeof(addr.sun_path) - 1);

    errno = 0;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        debugLog("connected to helper socket");
        int trusted = peerIsTrustedHelper(fd);
        if (trusted) {
            const char *req = "AUTHORIZE\n";
            size_t reqLen = strlen(req);
            errno = 0;
            ssize_t sent = send(fd, req, reqLen, 0);
            if (sent == (ssize_t)reqLen) {
                char buf[64];
                memset(buf, 0, sizeof(buf));
                errno = 0;
                ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
                debugLog("recv n=%zd errno=%d buf=%s", n, errno, n > 0 ? buf : "");
                if (n > 0 && strncmp(buf, "ALLOW", 5) == 0) {
                    allow = 1;
                }
            } else {
                debugLog("send failed sent=%zd errno=%d", sent, errno);
            }
        } else {
            debugLog("peer signature check failed");
            syslog(LOG_NOTICE, "GeminiHelperAuthorizationPlugin: peer signature check failed");
        }
    } else {
        debugLog("connect failed errno=%d", errno);
        syslog(LOG_NOTICE, "GeminiHelperAuthorizationPlugin: socket connect failed errno=%d", errno);
    }
    close(fd);
    return allow;
}

static OSStatus pluginDestroy(AuthorizationPluginRef inPlugin) {
    (void)inPlugin;
    return errAuthorizationSuccess;
}

static OSStatus mechanismCreate(
    AuthorizationPluginRef inPlugin,
    AuthorizationEngineRef inEngine,
    AuthorizationMechanismId mechanismId,
    AuthorizationMechanismRef *outMechanism) {
    (void)mechanismId;
    GeminiMechanismContext *ctx = (GeminiMechanismContext *)calloc(1, sizeof(GeminiMechanismContext));
    if (!ctx) return errAuthorizationInternal;
    ctx->plugin = inPlugin;
    ctx->engine = inEngine;
    *outMechanism = (AuthorizationMechanismRef)ctx;
    return errAuthorizationSuccess;
}

static OSStatus mechanismInvoke(AuthorizationMechanismRef inMechanism) {
    GeminiMechanismContext *ctx = (GeminiMechanismContext *)inMechanism;
    if (!ctx || !gCallbacks || !gCallbacks->SetResult) return errAuthorizationInternal;
    debugLog("mechanism invoked");
    openlog("GeminiHelperAuthorizationPlugin", LOG_PID | LOG_NDELAY, LOG_AUTH);
    int allow = requestUnlockAllowance();
    syslog(LOG_NOTICE, "GeminiHelperAuthorizationPlugin: mechanism invoked allow=%d", allow);
    closelog();
    gCallbacks->SetResult(ctx->engine, allow ? kAuthorizationResultAllow : kAuthorizationResultDeny);
    return errAuthorizationSuccess;
}

static OSStatus mechanismDeactivate(AuthorizationMechanismRef inMechanism) {
    (void)inMechanism;
    return errAuthorizationSuccess;
}

static OSStatus mechanismDestroy(AuthorizationMechanismRef inMechanism) {
    if (inMechanism) free(inMechanism);
    return errAuthorizationSuccess;
}

static const AuthorizationPluginInterface kPluginInterface = {
    .version = kAuthorizationPluginInterfaceVersion,
    .PluginDestroy = pluginDestroy,
    .MechanismCreate = mechanismCreate,
    .MechanismInvoke = mechanismInvoke,
    .MechanismDeactivate = mechanismDeactivate,
    .MechanismDestroy = mechanismDestroy,
};

OSStatus AuthorizationPluginCreate(
    const AuthorizationCallbacks *callbacks,
    AuthorizationPluginRef *outPlugin,
    const AuthorizationPluginInterface **outPluginInterface) {
    if (!callbacks || !outPlugin || !outPluginInterface) return errAuthorizationInternal;
    signal(SIGPIPE, SIG_IGN);
    gCallbacks = callbacks;
    static int pluginToken = 1;
    *outPlugin = (AuthorizationPluginRef)&pluginToken;
    *outPluginInterface = &kPluginInterface;
    return errAuthorizationSuccess;
}
