// 驱动自测：dlopen 构建好的 bundle，不安装进系统，直接调用接口检查属性与回环 IO。
#include <CoreAudio/AudioServerPlugIn.h>
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(cond, msg) do { if (!(cond)) { printf("FAIL: %s\n", msg); return 1; } } while (0)

int main(int argc, char **argv) {
    if (argc < 2) { printf("用法: test_driver <MacRemoteAudio 可执行文件>\n"); return 2; }
    void *lib = dlopen(argv[1], RTLD_NOW);
    CHECK(lib, dlerror());
    void *(*create)(CFAllocatorRef, CFUUIDRef) = dlsym(lib, "MacRemoteAudio_Create");
    CHECK(create, "找不到工厂函数");
    AudioServerPlugInDriverRef drv = create(NULL, kAudioServerPlugInTypeUUID);
    CHECK(drv, "工厂未返回驱动");
    CHECK(create(NULL, kAudioServerPlugInDriverInterfaceUUID) == NULL, "错误类型应返回 NULL");
    void *iface = NULL;
    CHECK((*drv)->QueryInterface(drv, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &iface) == 0 && iface == drv, "QueryInterface");
    CHECK((*drv)->Initialize(drv, NULL) == 0, "Initialize");

    UInt32 size = 0;
    AudioObjectPropertyAddress a = { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectID dev = 0;
    CHECK((*drv)->GetPropertyData(drv, kAudioObjectPlugInObject, 0, &a, 0, NULL, sizeof(dev), &size, &dev) == 0 && dev == 2, "设备列表");

    CFStringRef name = NULL;
    a.mSelector = kAudioObjectPropertyName;
    CHECK((*drv)->GetPropertyData(drv, dev, 0, &a, 0, NULL, sizeof(name), &size, &name) == 0 && name, "设备名");
    char buf[128];
    CFStringGetCString(name, buf, sizeof(buf), kCFStringEncodingUTF8);
    printf("device name=%s\n", buf);
    CFRelease(name);

    CFStringRef uid = CFSTR("MacRemoteAudio_UID");
    AudioObjectID found = 0;
    a.mSelector = kAudioPlugInPropertyTranslateUIDToDevice;
    CHECK((*drv)->GetPropertyData(drv, kAudioObjectPlugInObject, 0, &a, sizeof(uid), &uid, sizeof(found), &size, &found) == 0 && found == 2, "UID 转设备");

    AudioObjectID streams[4];
    a.mSelector = kAudioDevicePropertyStreams;
    a.mScope = kAudioObjectPropertyScopeGlobal;
    CHECK((*drv)->GetPropertyDataSize(drv, dev, 0, &a, 0, NULL, &size) == 0 && size == 2 * sizeof(AudioObjectID), "全局流数量");
    a.mScope = kAudioObjectPropertyScopeInput;
    CHECK((*drv)->GetPropertyData(drv, dev, 0, &a, 0, NULL, sizeof(streams), &size, streams) == 0 && size == 4 && streams[0] == 3, "输入流");
    a.mScope = kAudioObjectPropertyScopeOutput;
    CHECK((*drv)->GetPropertyData(drv, dev, 0, &a, 0, NULL, sizeof(streams), &size, streams) == 0 && size == 4 && streams[0] == 4, "输出流");

    UInt32 can = 9;
    a.mSelector = kAudioDevicePropertyDeviceCanBeDefaultDevice;
    a.mScope = kAudioObjectPropertyScopeOutput;
    (*drv)->GetPropertyData(drv, dev, 0, &a, 0, NULL, sizeof(can), &size, &can);
    CHECK(can == 0, "不应成为默认输出");
    a.mScope = kAudioObjectPropertyScopeInput;
    (*drv)->GetPropertyData(drv, dev, 0, &a, 0, NULL, sizeof(can), &size, &can);
    CHECK(can == 1, "可作为默认输入");

    AudioStreamBasicDescription fmt;
    a.mSelector = kAudioStreamPropertyVirtualFormat;
    a.mScope = kAudioObjectPropertyScopeGlobal;
    CHECK((*drv)->GetPropertyData(drv, 3, 0, &a, 0, NULL, sizeof(fmt), &size, &fmt) == 0 && fmt.mSampleRate == 48000 && fmt.mChannelsPerFrame == 1, "流格式");
    a.mSelector = 0x7A7A7A7A;
    CHECK(!(*drv)->HasProperty(drv, dev, 0, &a), "未知属性应不存在");
    char tiny[1];
    a.mSelector = kAudioDevicePropertyNominalSampleRate;
    CHECK((*drv)->GetPropertyData(drv, dev, 0, &a, 0, NULL, 1, &size, tiny) == kAudioHardwareBadPropertySizeError, "缓冲区过小应报错");

    // 回环：在采样时间 1000 写 512 帧正弦波，同一时间读出应一致，再读一次应为静音。
    CHECK((*drv)->StartIO(drv, dev, 1) == 0, "StartIO");
    Float64 st; UInt64 ht, seed;
    CHECK((*drv)->GetZeroTimeStamp(drv, dev, 1, &st, &ht, &seed) == 0, "零时间戳");
    // 启停之后时间线必须连续：再次 StartIO 不能让采样时间倒退。
    (*drv)->StopIO(drv, dev, 1);
    usleep(400000);
    (*drv)->StartIO(drv, dev, 1);
    Float64 st2; UInt64 ht2;
    (*drv)->GetZeroTimeStamp(drv, dev, 1, &st2, &ht2, &seed);
    CHECK(st2 >= st && ht2 >= ht, "重新启动后时间线倒退");
    CHECK(st2 > st, "经过一个周期后零时间戳应前进");
    AudioServerPlugInIOCycleInfo cycle = {0};
    cycle.mOutputTime.mSampleTime = 70000;   // 跨过环形缓冲末尾
    cycle.mInputTime.mSampleTime = 70000;
    Float32 out[512], in[512];
    for (int i = 0; i < 512; i++) out[i] = sinf(i * 0.1f);
    CHECK((*drv)->DoIOOperation(drv, dev, 4, 1, kAudioServerPlugInIOOperationWriteMix, 512, &cycle, out, NULL) == 0, "写");
    CHECK((*drv)->DoIOOperation(drv, dev, 3, 1, kAudioServerPlugInIOOperationReadInput, 512, &cycle, in, NULL) == 0, "读");
    for (int i = 0; i < 512; i++) CHECK(in[i] == out[i], "回环数据不一致");
    (*drv)->DoIOOperation(drv, dev, 3, 1, kAudioServerPlugInIOOperationReadInput, 512, &cycle, in, NULL);
    for (int i = 0; i < 512; i++) CHECK(in[i] == 0, "读后应清零");
    CHECK((*drv)->StopIO(drv, dev, 1) == 0, "StopIO");
    printf("driver-test ok\n");
    return 0;
}
