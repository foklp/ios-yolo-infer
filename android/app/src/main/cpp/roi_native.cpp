#include <jni.h>
#include <cstdint>
#include <cstring>

namespace {
constexpr int kSide = 320;

inline void convertPixel(const uint8_t *src, uint8_t *&dst, jint format) {
    const uint8_t r = src[0];
    const uint8_t g = src[1];
    const uint8_t b = src[2];
    if (format == 2) {
        *dst++ = r;
        *dst++ = g;
        *dst++ = b;
    } else if (format == 4) {
        const uint16_t pixel = static_cast<uint16_t>(
            ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
        *dst++ = static_cast<uint8_t>(pixel & 0xff);
        *dst++ = static_cast<uint8_t>(pixel >> 8);
    } else {
        *dst++ = r;
        *dst++ = g;
        *dst++ = b;
        *dst++ = src[3];
    }
}
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_example_yolo_infer_NativeRoi_crop320(
    JNIEnv *env,
    jobject,
    jobject sourceBuffer,
    jint baseOffset,
    jint imageWidth,
    jint imageHeight,
    jint rowStride,
    jint pixelStride,
    jint roiLeft,
    jint roiTop,
    jbyteArray destination,
    jint format
) {
    if (sourceBuffer == nullptr || destination == nullptr) return JNI_FALSE;
    if (roiLeft < 0 || roiTop < 0 || roiLeft + kSide > imageWidth ||
        roiTop + kSide > imageHeight || rowStride <= 0 || pixelStride <= 0) {
        return JNI_FALSE;
    }

    const size_t bytesPerPixel = format == 2 ? 3u : (format == 4 ? 2u : 4u);
    const size_t required = kSide * kSide * bytesPerPixel;
    if (static_cast<size_t>(env->GetArrayLength(destination)) < required) return JNI_FALSE;

    auto *source = static_cast<uint8_t *>(env->GetDirectBufferAddress(sourceBuffer));
    if (source == nullptr) return JNI_FALSE;
    const jlong capacity = env->GetDirectBufferCapacity(sourceBuffer);
    const int64_t lastSource = static_cast<int64_t>(baseOffset) +
        static_cast<int64_t>(roiTop + kSide - 1) * rowStride +
        static_cast<int64_t>(roiLeft + kSide - 1) * pixelStride + 4;
    if (baseOffset < 0 || lastSource > capacity) return JNI_FALSE;
    source += baseOffset;

    auto *dst = static_cast<uint8_t *>(
        env->GetPrimitiveArrayCritical(destination, nullptr));
    if (dst == nullptr) return JNI_FALSE;

    for (int row = 0; row < kSide; ++row) {
        const uint8_t *srcRow = source +
            static_cast<size_t>(roiTop + row) * rowStride +
            static_cast<size_t>(roiLeft) * pixelStride;
        uint8_t *dstRow = dst + static_cast<size_t>(row) * kSide * bytesPerPixel;
        if (format == 0 && pixelStride == 4) {
            // RGBA 目标与屏幕源同格式：每行仅一次必要拷贝。
            std::memcpy(dstRow, srcRow, kSide * 4);
        } else {
            uint8_t *out = dstRow;
            const uint8_t *in = srcRow;
            for (int col = 0; col < kSide; ++col) {
                convertPixel(in, out, format);
                in += pixelStride;
            }
        }
    }

    env->ReleasePrimitiveArrayCritical(destination, dst, 0);
    return JNI_TRUE;
}
