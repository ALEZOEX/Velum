#include <jni.h>
#include <stdlib.h>
#include <limits.h>
#include "_cgo_export.h"

static JavaVM *vm;
static jclass engine;
static jmethodID protect_method;
static jmethodID bind_probe_method;

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *machine, void *reserved) {
    JNIEnv *env;
    if ((*machine)->GetEnv(machine, (void **)&env, JNI_VERSION_1_6) != JNI_OK)
        return JNI_ERR;
    jclass local = (*env)->FindClass(env, "app/velum/VpnEngine");
    if (!local) return JNI_ERR;
    protect_method = (*env)->GetStaticMethodID(env, local, "protectSocket", "(I)Z");
    if (!protect_method) return JNI_ERR;
    bind_probe_method = (*env)->GetStaticMethodID(env, local, "bindProbeSocket", "(JI)Z");
    if (!bind_probe_method) return JNI_ERR;
    engine = (*env)->NewGlobalRef(env, local);
    if (!engine) return JNI_ERR;
    vm = machine;
    return JNI_VERSION_1_6;
}

// libbox dials from Go worker threads. Never save a thread-local JNIEnv.
static int socket_control(jlong id, int fd) {
    JNIEnv *env;
    jint result = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
    if (result == JNI_EDETACHED) {
        if ((*vm)->AttachCurrentThread(vm, &env, NULL) != JNI_OK) return 0;
    } else if (result != JNI_OK) return 0;
    jboolean ok = id > 0
        ? (*env)->CallStaticBooleanMethod(env, engine, bind_probe_method, id, fd)
        : (*env)->CallStaticBooleanMethod(env, engine, protect_method, fd);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        ok = JNI_FALSE;
    }
    if (result == JNI_EDETACHED) (*vm)->DetachCurrentThread(vm);
    return ok == JNI_TRUE;
}

int protect_socket(int fd) { return socket_control(0, fd); }
int bind_probe(long long id, int fd) { return id > 0 && socket_control(id, fd); }

JNIEXPORT void JNICALL Java_app_velum_VpnEngine_stopCheck(JNIEnv *env, jobject self, jlong id) {
    velumStopCheck(id);
}

JNIEXPORT jint JNICALL Java_app_velum_VpnEngine_checkActive(JNIEnv *env, jobject self, jlong id) {
    return velumCheckActive(id);
}

JNIEXPORT jint JNICALL Java_app_velum_VpnEngine_checkCandidate(
        JNIEnv *env, jobject self, jlong id, jbyteArray body, jstring ip, jstring name, jint index, jint mtu) {
    if (!body || !ip || !name || id <= 0) return 0;
    jsize n = (*env)->GetArrayLength(env, body);
    if (n <= 0 || n > (1 << 20)) return 0;
    // Never pin Java arrays or strings for the lifetime of a network request.
    char address[64], link[128];
    jsize a = (*env)->GetStringUTFLength(env, ip);
    jsize b = (*env)->GetStringUTFLength(env, name);
    if (a <= 0 || a >= sizeof(address) || b <= 0 || b >= sizeof(link)) return 0;
    (*env)->GetStringUTFRegion(env, ip, 0, (*env)->GetStringLength(env, ip), address);
    if ((*env)->ExceptionCheck(env)) return 0;
    (*env)->GetStringUTFRegion(env, name, 0, (*env)->GetStringLength(env, name), link);
    if ((*env)->ExceptionCheck(env)) return 0;
    address[a] = link[b] = 0;
    char *bytes = malloc((size_t)n);
    if (!bytes) return 0;
    (*env)->GetByteArrayRegion(env, body, 0, n, (jbyte *)bytes);
    int result = (*env)->ExceptionCheck(env) ? 0
        : velumCheckCandidate(id, bytes, n, address, link, index, mtu);
    free(bytes);
    return result;
}

JNIEXPORT jboolean JNICALL Java_app_velum_VpnEngine_setup(JNIEnv *env, jobject self, jstring directory) {
    const char *path = (*env)->GetStringUTFChars(env, directory, NULL);
    if (!path) return JNI_FALSE;
    int ok = velumSetup((char *)path);
    (*env)->ReleaseStringUTFChars(env, directory, path);
    return ok;
}

JNIEXPORT jstring JNICALL Java_app_velum_VpnEngine_geodata(JNIEnv *env, jobject self, jstring directory, jbyteArray body) {
    if (!directory || !body) return NULL;
    jsize n = (*env)->GetArrayLength(env, body);
    jbyte request[256];
    if (n < 2 || n > (jsize)sizeof(request)) return NULL;
    // Do not pin a Java byte array during the download.
    (*env)->GetByteArrayRegion(env, body, 0, n, request);
    if ((*env)->ExceptionCheck(env)) return NULL;
    const char *path = (*env)->GetStringUTFChars(env, directory, NULL);
    if (!path) return NULL;
    char *json = velumGeodata((char *)path, (char *)request, n);
    (*env)->ReleaseStringUTFChars(env, directory, path);
    if (!json) return NULL;
    jstring result = (*env)->NewStringUTF(env, json);
    free(json);
    return result;
}

JNIEXPORT jstring JNICALL Java_app_velum_VpnEngine_importGeodata(JNIEnv *env, jobject self, jstring directory, jbyteArray body) {
    if (!directory || !body) return NULL;
    jsize n = (*env)->GetArrayLength(env, body);
    const jsize max_request = (((2 << 20) + 2) / 3) * 4 + 128;
    if (n < 2 || n > max_request) return NULL;
    jsize chars = (*env)->GetStringLength(env, directory);
    if (chars < 1 || chars >= PATH_MAX) return NULL;
    jsize bytes = (*env)->GetStringUTFLength(env, directory);
    if (bytes >= PATH_MAX) return NULL;

    // Neither Java object needs to be pinned during validation and disk I/O.
    char *request = malloc((size_t)n + bytes + 1);
    if (!request) return NULL;
    char *path = request + n;
    char *json = NULL;
    (*env)->GetStringUTFRegion(env, directory, 0, chars, path);
    if ((*env)->ExceptionCheck(env)) goto done;
    path[bytes] = '\0';
    (*env)->GetByteArrayRegion(env, body, 0, n, (jbyte *)request);
    if (!(*env)->ExceptionCheck(env)) json = velumImportGeodata(path, request, n);
done:
    free(request);
    if (!json) return NULL;
    jstring result = (*env)->NewStringUTF(env, json);
    free(json);
    return result;
}

JNIEXPORT jstring JNICALL Java_app_velum_VpnEngine_wireGuardEndpoint(JNIEnv *env, jobject self, jbyteArray body) {
    jsize n = body ? (*env)->GetArrayLength(env, body) : 0;
    if (n <= 0 || n > (64 << 10)) return (*env)->NewStringUTF(env, "");
    jbyte *data = (*env)->GetByteArrayElements(env, body, NULL);
    if (!data) return NULL;
    char *authority = velumWireGuardEndpoint((char *)data, n);
    (*env)->ReleaseByteArrayElements(env, body, data, JNI_ABORT);
    jstring result = (*env)->NewStringUTF(env, authority);
    free(authority);
    return result;
}

JNIEXPORT jstring JNICALL Java_app_velum_VpnEngine_endpoint(JNIEnv *env, jobject self, jbyteArray body) {
    jsize n = (*env)->GetArrayLength(env, body);
    jbyte *data = (*env)->GetByteArrayElements(env, body, NULL);
    if (!data) return NULL;
    char *host = velumEndpoint((char *)data, n);
    (*env)->ReleaseByteArrayElements(env, body, data, JNI_ABORT);
    jstring result = (*env)->NewStringUTF(env, host);
    free(host);
    return result;
}

JNIEXPORT jboolean JNICALL Java_app_velum_VpnEngine_prepare(JNIEnv *env, jobject self, jbyteArray body, jstring ip, jstring name, jint index, jint mtu) {
    jsize n = (*env)->GetArrayLength(env, body);
    const char *address = (*env)->GetStringUTFChars(env, ip, NULL);
    if (!address) return JNI_FALSE;
    const char *link = (*env)->GetStringUTFChars(env, name, NULL);
    if (!link) {
        (*env)->ReleaseStringUTFChars(env, ip, address);
        return JNI_FALSE;
    }
    jbyte *data = (*env)->GetByteArrayElements(env, body, NULL);
    int ok = 0;
    if (data) {
        ok = velumPrepare((char *)data, n, (char *)address, (char *)link, index, mtu);
        (*env)->ReleaseByteArrayElements(env, body, data, JNI_ABORT);
    }
    (*env)->ReleaseStringUTFChars(env, name, link);
    (*env)->ReleaseStringUTFChars(env, ip, address);
    return ok;
}

JNIEXPORT void JNICALL Java_app_velum_VpnEngine_closeActive(JNIEnv *env, jobject self) {
    velumCloseActive();
}

JNIEXPORT jboolean JNICALL Java_app_velum_VpnEngine_start(JNIEnv *env, jobject self, jint fd) {
    return velumStart(fd);
}

JNIEXPORT jstring JNICALL Java_app_velum_VpnEngine_routes(JNIEnv *env, jobject self) {
    char *json = velumRoutes();
    if (!json) return NULL;
    jstring result = (*env)->NewStringUTF(env, json);
    free(json);
    return result;
}

JNIEXPORT void JNICALL Java_app_velum_VpnEngine_close(JNIEnv *env, jobject self, jboolean all) {
    velumClose(all);
}
