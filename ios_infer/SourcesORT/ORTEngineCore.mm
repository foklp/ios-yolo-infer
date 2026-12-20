//
// ORTEngineCore.mm
// 用 ONNX Runtime C API 直接跑原版 320x320 fp32 ONNX。
// 优先启用 Core ML EP（头文件来自 NuGet xcframework 的 Headers/，不可用时退回 dlsym 探测），
// Core ML EP 建图失败或不可用时自动退回 CPU。
//

#import "ORTEngineCore.h"
#import "ORTHeader.h"
#include <dlfcn.h>
#include <stdlib.h>

@implementation ORTEngineResult
@end

@interface ORTEngineCore () {
    const OrtApi *_api;
    OrtEnv *_env;
    OrtSessionOptions *_options;
    OrtSession *_session;
    OrtMemoryInfo *_memoryInfo;
    OrtAllocator *_allocator;
    NSArray<NSString *> *_inputNames;
    NSArray<NSString *> *_outputNames;
    BOOL _usingCoreML;
}
@end

@implementation ORTEngineCore

@synthesize usingCoreML = _usingCoreML;

- (void)dealloc {
    if (_api && _session) { _api->ReleaseSession(_session); }
    if (_api && _options) { _api->ReleaseSessionOptions(_options); }
    if (_api && _memoryInfo) { _api->ReleaseMemoryInfo(_memoryInfo); }
    if (_api && _env) { _api->ReleaseEnv(_env); }
}

- (BOOL)setError:(NSError **)error message:(NSString *)message {
    if (error) {
        *error = [NSError errorWithDomain:@"ORTEngine"
                                     code:1
                                 userInfo:@{NSLocalizedDescriptionKey: message ?: @"ONNX Runtime 错误"}];
    }
    return NO;
}

- (BOOL)checkStatus:(OrtStatus *)status error:(NSError **)error {
    if (!status) { return YES; }
    NSString *message = @"ONNX Runtime 返回未知错误";
    if (_api) {
        const char *raw = _api->GetErrorMessage(status);
        if (raw) { message = [NSString stringWithUTF8String:raw]; }
        _api->ReleaseStatus(status);
    }
    return [self setError:error message:message];
}

- (BOOL)createSessionForModelPath:(NSString *)modelPath
                          tryCoreML:(BOOL)tryCoreML
                              error:(NSError **)error {
    OrtStatus *status = _api->CreateSessionOptions(&_options);
    if (![self checkStatus:status error:error]) { return NO; }

    _api->SetIntraOpNumThreads(_options, 2);
    _api->SetSessionGraphOptimizationLevel(_options, ORT_ENABLE_ALL);
    _usingCoreML = NO;

    if (tryCoreML) {
#ifdef ORT_HAS_COREML_HEADER
        OrtStatus *epStatus = OrtSessionOptionsAppendExecutionProvider_CoreML(_options, 0);
        if (epStatus) {
            const char *raw = _api->GetErrorMessage(epStatus);
            NSLog(@"[ORT] Core ML EP 启用失败，退回 CPU: %s", raw ? raw : "unknown");
            _api->ReleaseStatus(epStatus);
        } else {
            _usingCoreML = YES;
            NSLog(@"[ORT] 已启用 Core ML Execution Provider");
        }
#else
        // 头文件不在：探测该 ORT 构建是否带 Core ML EP
        typedef OrtStatus *(ORT_API_CALL *AppendCoreMLFn)(OrtSessionOptions *, uint32_t);
        AppendCoreMLFn appendCoreML =
            (AppendCoreMLFn)dlsym(RTLD_DEFAULT, "OrtSessionOptionsAppendExecutionProvider_CoreML");
        if (appendCoreML) {
            OrtStatus *epStatus = appendCoreML(_options, 0);
            if (epStatus) {
                const char *raw = _api->GetErrorMessage(epStatus);
                NSLog(@"[ORT] Core ML EP 启用失败，退回 CPU: %s", raw ? raw : "unknown");
                _api->ReleaseStatus(epStatus);
            } else {
                _usingCoreML = YES;
                NSLog(@"[ORT] 已启用 Core ML Execution Provider");
            }
        } else {
            NSLog(@"[ORT] 该 onnxruntime 构建不含 Core ML EP，使用 CPU");
        }
#endif
    }

    status = _api->CreateSession(_env, modelPath.fileSystemRepresentation, _options, &_session);
    if (status) {
        const char *raw = _api->GetErrorMessage(status);
        NSString *message = raw ? [NSString stringWithUTF8String:raw] : @"ONNX Runtime CreateSession 失败";
        _api->ReleaseStatus(status);
        NSLog(@"[ORT] CreateSession 失败 (tryCoreML=%d): %@", tryCoreML, message);
        if (_session) { _api->ReleaseSession(_session); _session = NULL; }
        if (_options) { _api->ReleaseSessionOptions(_options); _options = NULL; }
        _usingCoreML = NO;
        if (tryCoreML) {
            // Core ML EP 分区/构图失败时退回纯 CPU 再试一次
            return [self createSessionForModelPath:modelPath tryCoreML:NO error:error];
        }
        [self setError:error message:message];
        return NO;
    }
    return YES;
}

- (nullable instancetype)initWithModelPath:(NSString *)modelPath
                                  useCoreML:(BOOL)useCoreML
                                     error:(NSError **)error {
    self = [super init];
    if (!self) { return nil; }

    _api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (!_api) {
        [self setError:error message:@"ONNX Runtime API 版本不匹配，请检查 NuGet 版本与头文件是否一致"];
        return nil;
    }

    OrtStatus *status = _api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "yolo-ios", &_env);
    if (![self checkStatus:status error:error]) { return nil; }

    if (![self createSessionForModelPath:modelPath tryCoreML:useCoreML error:error]) {
        return nil;
    }

    // 1.31+：GetAllocatorWithDefaultOptions 改为 out 参数并返回 OrtStatus*
    OrtAllocator *allocator = NULL;
    status = _api->GetAllocatorWithDefaultOptions(&allocator);
    if (![self checkStatus:status error:error]) { return nil; }
    _allocator = allocator;

    size_t inputCount = 0;
    status = _api->SessionGetInputCount(_session, &inputCount);
    if (![self checkStatus:status error:error]) { return nil; }

    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithCapacity:inputCount];
    for (size_t i = 0; i < inputCount; i++) {
        char *name = NULL;
        if (_api->SessionGetInputName(_session, i, _allocator, &name) == NULL && name) {
            [inputs addObject:[NSString stringWithUTF8String:name]];
            _allocator->Free(_allocator, name);
        }
    }
    _inputNames = [inputs copy];

    size_t outputCount = 0;
    status = _api->SessionGetOutputCount(_session, &outputCount);
    if (![self checkStatus:status error:error]) { return nil; }

    NSMutableArray<NSString *> *outputs = [NSMutableArray arrayWithCapacity:outputCount];
    for (size_t i = 0; i < outputCount; i++) {
        char *name = NULL;
        if (_api->SessionGetOutputName(_session, i, _allocator, &name) == NULL && name) {
            [outputs addObject:[NSString stringWithUTF8String:name]];
            _allocator->Free(_allocator, name);
        }
    }
    _outputNames = [outputs copy];

    status = _api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &_memoryInfo);
    if (![self checkStatus:status error:error]) { return nil; }

    if (_inputNames.count == 0 || _outputNames.count == 0) {
        [self setError:error message:@"模型没有输入/输出"];
        return nil;
    }
    return self;
}

- (nullable ORTEngineResult *)runWithInput:(NSData *)input
                                     shape:(NSArray<NSNumber *> *)shape
                                     error:(NSError **)error {
    if (!_session || !_memoryInfo) {
        [self setError:error message:@"ONNX Runtime 会话未就绪"];
        return nil;
    }

    NSMutableData *inputBuffer = [input mutableCopy];
    if (!inputBuffer) {
        [self setError:error message:@"输入数据为空"];
        return nil;
    }

    int64_t dims[4] = {1, 3, 320, 320};
    size_t dimCount = MIN(shape.count, (NSUInteger)4);
    for (size_t i = 0; i < dimCount; i++) {
        dims[i] = shape[i].longLongValue;
    }

    OrtValue *inputTensor = NULL;
    OrtStatus *status = _api->CreateTensorWithDataAsOrtValue(
        _memoryInfo,
        inputBuffer.mutableBytes,
        inputBuffer.length,
        dims,
        dimCount,
        ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
        &inputTensor
    );
    if (![self checkStatus:status error:error]) { return nil; }

    NSUInteger outCount = _outputNames.count;
    const char **outputNames = (const char **)calloc(outCount, sizeof(char *));
    OrtValue **outputs = (OrtValue **)calloc(outCount, sizeof(OrtValue *));
    for (NSUInteger i = 0; i < outCount; i++) {
        outputNames[i] = _outputNames[i].UTF8String;
    }
    const char *inputName = _inputNames.firstObject.UTF8String;

    status = _api->Run(_session, NULL, &inputName, &inputTensor, 1, outputNames, outCount, outputs);
    _api->ReleaseValue(inputTensor);

    if (![self checkStatus:status error:error]) {
        free(outputNames);
        free(outputs);
        return nil;
    }

    NSMutableArray<NSData *> *tensors = [NSMutableArray arrayWithCapacity:outCount];
    NSMutableArray<NSArray<NSNumber *> *> *shapes = [NSMutableArray arrayWithCapacity:outCount];

    for (NSUInteger i = 0; i < outCount; i++) {
        if (!outputs[i]) { continue; }

        OrtTensorTypeAndShapeInfo *info = NULL;
        if (_api->GetTensorTypeAndShape(outputs[i], &info) != NULL) {
            _api->ReleaseValue(outputs[i]);
            continue;
        }

        ONNXTensorElementDataType type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
        _api->GetTensorElementType(info, &type);

        size_t rank = 0;
        _api->GetDimensionsCount(info, &rank);
        int64_t *outDims = (int64_t *)calloc(rank, sizeof(int64_t));
        _api->GetDimensions(info, outDims, rank);

        size_t elementCount = 0;
        _api->GetTensorShapeElementCount(info, &elementCount);

        NSMutableArray<NSNumber *> *dimNumbers = [NSMutableArray arrayWithCapacity:rank];
        for (size_t d = 0; d < rank; d++) {
            [dimNumbers addObject:@(outDims[d])];
        }
        free(outDims);

        if (type == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
            void *raw = NULL;
            if (_api->GetTensorMutableData(outputs[i], &raw) == NULL && raw) {
                [tensors addObject:[NSData dataWithBytes:raw length:elementCount * sizeof(float)]];
                [shapes addObject:dimNumbers];
            }
        } else {
            NSLog(@"[ORT] 输出 %lu 类型不是 float32，已跳过", (unsigned long)i);
        }

        _api->ReleaseTensorTypeAndShapeInfo(info);
        _api->ReleaseValue(outputs[i]);
    }

    free(outputNames);
    free(outputs);

    if (tensors.count == 0) {
        [self setError:error message:@"ONNX Runtime 没有 float32 输出"];
        return nil;
    }

    ORTEngineResult *result = [[ORTEngineResult alloc] init];
    result.tensors = tensors;
    result.shapes = shapes;
    return result;
}

@end
