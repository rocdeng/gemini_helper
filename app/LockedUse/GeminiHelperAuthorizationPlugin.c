// Gemini Helper 锁屏自动解锁授权插件
//
// 由 macOS Authorization Services 在评估 system.login.screensaver 时加载。
// 仅当 Gemini Helper 正在等待一次短时解锁（socket 服务返回 ALLOW），且
// socket 对端确实是本机签名的 Gemini Helper（校验 audit token 代码签名）
// 时，才返回 kAuthorizationResultAllow；其它情况一律返回 Deny，让系统回退到
// 正常的密码/触控 ID 解锁流程。

#include <Security/AuthorizationPlugin.h>
#include <Security/SecCode.h>
#include <Security/SecCertificate.h>
#include <Security/CMSDecoder.h>
#include <Security/SecPolicy.h>
#include <CommonCrypto/CommonDigest.h>
#include <libproc.h>
#include <sys/stat.h>
#include <mach/message.h>
#include <mach-o/loader.h>
#include <limits.h>
#include <stdint.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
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

static uint32_t readBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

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

static int certMatchesHelper(SecCertificateRef cert) {
    if (cert == NULL) return 0;
    CFDataRef der = SecCertificateCopyData(cert);
    if (der == NULL) return 0;
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(CFDataGetBytePtr(der), (CC_LONG)CFDataGetLength(der), digest);
    CFRelease(der);
    return digestMatchesHex(digest, sizeof(digest), HELPER_ROOT_SHA1);
}

static uint8_t *readWholeFile(const char *path, size_t *outLen) {
    *outLen = 0;
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        debugLog("open binary failed errno=%d path=%s", errno, path);
        return NULL;
    }
    struct stat sb;
    memset(&sb, 0, sizeof(sb));
    if (fstat(fd, &sb) != 0 || sb.st_size <= 0 || sb.st_size > (off_t)(256 * 1024 * 1024)) {
        debugLog("fstat binary failed errno=%d size=%lld", errno, (long long)sb.st_size);
        close(fd);
        return NULL;
    }
    size_t len = (size_t)sb.st_size;
    uint8_t *buf = (uint8_t *)malloc(len);
    if (!buf) { close(fd); return NULL; }
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, buf + got, len - got);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            debugLog("read binary failed errno=%d got=%zu", errno, got);
            free(buf);
            close(fd);
            return NULL;
        }
        got += (size_t)n;
    }
    close(fd);
    *outLen = len;
    return buf;
}

/// 判断 CodeDirectory 块的哈希是否与运行中对端（audit token 对应的代码对象）的 CDHash 一致。
static int hashMatchesCdHashes(const uint8_t *cd, size_t cdLen, CFTypeRef cdFull, CFTypeRef cdShort) {
    unsigned char sha1[CC_SHA1_DIGEST_LENGTH];
    unsigned char sha256[CC_SHA256_DIGEST_LENGTH];
    CC_SHA1(cd, (CC_LONG)cdLen, sha1);
    CC_SHA256(cd, (CC_LONG)cdLen, sha256);
    int matched = 0;
    if (cdFull && CFGetTypeID(cdFull) == CFDictionaryGetTypeID()) {
        CFDictionaryRef dict = (CFDictionaryRef)cdFull;
        CFIndex n = CFDictionaryGetCount(dict);
        if (n > 0 && n <= 8) {
            const void *keys[8];
            const void *vals[8];
            CFDictionaryGetKeysAndValues(dict, keys, vals);
            for (CFIndex i = 0; i < n; i++) {
                CFTypeRef v = vals[i];
                if (!v || CFGetTypeID(v) != CFDataGetTypeID()) continue;
                CFDataRef d = (CFDataRef)v;
                CFIndex len = CFDataGetLength(d);
                const uint8_t *p = CFDataGetBytePtr(d);
                if (len == 32 && memcmp(p, sha256, 32) == 0) matched = 1;
                if (len == 20 && memcmp(p, sha1, 20) == 0) matched = 1;
                if (len == 20 && memcmp(p, sha256, 20) == 0) matched = 1;
            }
        }
    }
    if (!matched && cdShort && CFGetTypeID(cdShort) == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)cdShort;
        CFIndex count = CFArrayGetCount(arr);
        for (CFIndex i = 0; i < count && i < 8 && !matched; i++) {
            CFTypeRef v = CFArrayGetValueAtIndex(arr, i);
            if (!v || CFGetTypeID(v) != CFDataGetTypeID()) continue;
            CFDataRef d = (CFDataRef)v;
            CFIndex len = CFDataGetLength(d);
            const uint8_t *p = CFDataGetBytePtr(d);
            if (len == 20 && (memcmp(p, sha1, 20) == 0 || memcmp(p, sha256, 20) == 0)) matched = 1;
            if (len == 32 && memcmp(p, sha256, 32) == 0) matched = 1;
        }
    }
    return matched;
}

/// 用 CMS 签名验证 CodeDirectory（detached content），并确认签名证书是本机固定的 Helper 证书。
static int verifyCMSOverCodeDirectory(CFDataRef cms, CFDataRef cdBlob) {
    if (!cms || !cdBlob) return 0;
    CMSDecoderRef dec = NULL;
    OSStatus st = CMSDecoderCreate(&dec);
    if (st != errSecSuccess || !dec) {
        debugLog("CMSDecoderCreate st=%d", (int)st);
        return 0;
    }
    st = CMSDecoderSetDetachedContent(dec, cdBlob);
    if (st == errSecSuccess) {
        st = CMSDecoderUpdateMessage(dec, CFDataGetBytePtr(cms), (size_t)CFDataGetLength(cms));
    }
    if (st == errSecSuccess) {
        st = CMSDecoderFinalizeMessage(dec);
    }
    if (st != errSecSuccess) {
        debugLog("CMS decode failed st=%d", (int)st);
        CFRelease(dec);
        return 0;
    }
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    CMSSignerStatus status = kCMSSignerUnsigned;
    SecTrustRef trust = NULL;
    OSStatus certVerify = 0;
    st = CMSDecoderCopySignerStatus(dec, 0, policy, false, &status, &trust, &certVerify);
    if (trust) CFRelease(trust);
    if (policy) CFRelease(policy);
    debugLog("CMS signer status st=%d status=%d", (int)st, (int)status);
    int ok = (st == errSecSuccess && status == kCMSSignerValid);
    if (ok) {
        SecCertificateRef cert = NULL;
        if (CMSDecoderCopySignerCert(dec, 0, &cert) == errSecSuccess && cert) {
            ok = certMatchesHelper(cert);
            debugLog("CMS signer cert match=%d", ok);
            CFRelease(cert);
        } else {
            ok = 0;
            debugLog("CMS signer cert missing");
        }
    }
    CFRelease(dec);
    return ok;
}

/// 从磁盘上的 Mach-O 中提取 CodeDirectory 块，匹配运行中对端的 CDHash，
/// 然后用 CMS 对 detached CodeDirectory 验签。
static int verifyBinarySignature(const char *path, CFDataRef cms, CFTypeRef cdFull, CFTypeRef cdShort) {
    size_t len = 0;
    uint8_t *buf = readWholeFile(path, &len);
    if (!buf) return 0;
    int ok = 0;
    int foundCD = 0;
    if (len < sizeof(struct mach_header_64)) {
        debugLog("binary too small len=%zu", len);
        free(buf);
        return 0;
    }
    const struct mach_header_64 *mh = (const struct mach_header_64 *)buf;
    if (mh->magic != MH_MAGIC_64) {
        debugLog("unsupported mach magic=%x", mh->magic);
        free(buf);
        return 0;
    }
    size_t off = sizeof(struct mach_header_64);
    uint32_t dataoff = 0;
    uint32_t datasize = 0;
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (off + sizeof(struct load_command) > len) break;
        const struct load_command *lc = (const struct load_command *)(buf + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > len) break;
        if (lc->cmd == LC_CODE_SIGNATURE && lc->cmdsize >= sizeof(struct linkedit_data_command)) {
            const struct linkedit_data_command *ld = (const struct linkedit_data_command *)(buf + off);
            dataoff = ld->dataoff;
            datasize = ld->datasize;
        }
        off += lc->cmdsize;
    }
    if (dataoff == 0 || datasize < 12 || (size_t)dataoff + (size_t)datasize > len) {
        debugLog("LC_CODE_SIGNATURE invalid off=%u size=%u", dataoff, datasize);
        free(buf);
        return 0;
    }
    const uint8_t *sb = buf + dataoff;
    if (readBE32(sb) != 0xfade0cc0) {
        debugLog("superblob magic mismatch %x", readBE32(sb));
        free(buf);
        return 0;
    }
    uint32_t count = readBE32(sb + 8);
    for (uint32_t i = 0; i < count; i++) {
        size_t idx = 12 + (size_t)i * 8;
        if (idx + 8 > datasize) break;
        uint32_t slotType = readBE32(sb + idx);
        uint32_t blobOff = readBE32(sb + idx + 4);
        if (slotType > 4) continue;
        if ((size_t)blobOff + 8 > datasize) continue;
        const uint8_t *blob = sb + blobOff;
        if (readBE32(blob) != 0xfade0c02) continue;
        uint32_t blobLen = readBE32(blob + 4);
        if (blobLen < 8 || (size_t)blobOff + (size_t)blobLen > datasize) continue;
        foundCD = 1;
        if (!hashMatchesCdHashes(blob, blobLen, cdFull, cdShort)) continue;
        CFDataRef cdData = CFDataCreate(kCFAllocatorDefault, blob, (CFIndex)blobLen);
        if (!cdData) continue;
        int v = verifyCMSOverCodeDirectory(cms, cdData);
        CFRelease(cdData);
        if (v) { ok = 1; break; }
    }
    debugLog("code directory found=%d verified=%d", foundCD, ok);
    free(buf);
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

    CFDictionaryRef info = NULL;
    st = SecCodeCopySigningInformation((SecStaticCodeRef)code, kSecCSSigningInformation, &info);
    CFRelease(code);
    if (st != errSecSuccess || info == NULL) {
        debugLog("SecCodeCopySigningInformation st=%d", (int)st);
        return 0;
    }

    int idOK = 0;
    CFTypeRef idValue = CFDictionaryGetValue(info, kSecCodeInfoIdentifier);
    if (idValue != NULL && CFGetTypeID(idValue) == CFStringGetTypeID()) {
        idOK = CFEqual((CFStringRef)idValue, CFSTR("com.geminihelper.local"));
    }
    CFDataRef cms = NULL;
    CFTypeRef cmsValue = CFDictionaryGetValue(info, kSecCodeInfoCMS);
    if (cmsValue != NULL && CFGetTypeID(cmsValue) == CFDataGetTypeID()) {
        cms = (CFDataRef)cmsValue;
    }
    CFTypeRef cdFull = CFDictionaryGetValue(info, CFSTR("cdhashes-full"));
    CFTypeRef cdShort = CFDictionaryGetValue(info, CFSTR("cdhashes"));

    char path[PATH_MAX];
    memset(path, 0, sizeof(path));
    CFTypeRef mainExec = CFDictionaryGetValue(info, CFSTR("main-executable"));
    if (mainExec != NULL && CFGetTypeID(mainExec) == CFURLGetTypeID()) {
        CFStringRef pathStr = CFURLCopyFileSystemPath((CFURLRef)mainExec, kCFURLPOSIXPathStyle);
        if (pathStr != NULL) {
            CFStringGetFileSystemRepresentation(pathStr, path, (CFIndex)sizeof(path));
            CFRelease(pathStr);
        }
    }
    if (path[0] == '\0') {
        pid_t pid = 0;
        socklen_t pidLen = sizeof(pid);
        if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLen) == 0 && pid > 0) {
            if (proc_pidpath(pid, path, sizeof(path)) <= 0) path[0] = '\0';
        }
    }
    debugLog("peer idOK=%d cms=%p cdFull=%p cdShort=%p path=%s",
             idOK, (void *)cms, (void *)cdFull, (void *)cdShort, path[0] ? path : "(none)");

    int ok = 0;
    if (idOK && cms != NULL && path[0] != '\0' && (cdFull != NULL || cdShort != NULL)) {
        ok = verifyBinarySignature(path, cms, cdFull, cdShort);
    }
    debugLog("peer signature check ok=%d", ok);
    CFRelease(info);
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
