//
// ORTHeader.h
// onnxruntime-c 的 C API 头文件在不同分发形态下路径不同，这里做兼容。
//

#ifndef ORT_HEADER_H
#define ORT_HEADER_H

#if __has_include(<onnxruntime_c_api.h>)
#include <onnxruntime_c_api.h>
#elif __has_include(<onnxruntime/onnxruntime_c_api.h>)
#include <onnxruntime/onnxruntime_c_api.h>
#elif __has_include(<onnxruntime_c/onnxruntime_c_api.h>)
#include <onnxruntime_c/onnxruntime_c_api.h>
#else
#error "找不到 onnxruntime_c_api.h：请确认已把 ONNX Runtime xcframework 头文件加入 HEADER_SEARCH_PATHS（见 project-ort.yml / ios-build.yml）"
#endif

// Core ML EP 的头文件同样存在多种路径；有就用编译期链接，没有就运行时 dlsym 探测
#if __has_include(<coreml_provider_factory.h>)
#include <coreml_provider_factory.h>
#define ORT_HAS_COREML_HEADER 1
#elif __has_include(<onnxruntime/coreml_provider_factory.h>)
#include <onnxruntime/coreml_provider_factory.h>
#define ORT_HAS_COREML_HEADER 1
#endif

#endif /* ORT_HEADER_H */
