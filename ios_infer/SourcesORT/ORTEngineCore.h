//
// ORTEngineCore.h
// 只在启用 ONNX Runtime 的构建里编入（project-ort.yml + NuGet xcframework）。
// 纯 Foundation 接口，Swift 侧通过 Bridging Header 使用。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ORTEngineResult : NSObject
/// 每个输出张量的原始 float32 数据
@property (nonatomic, copy) NSArray<NSData *> *tensors;
/// 每个输出张量的维度
@property (nonatomic, copy) NSArray<NSArray<NSNumber *> *> *shapes;
@end

@interface ORTEngineCore : NSObject

/// 是否成功挂上 Core ML Execution Provider
@property (nonatomic, readonly) BOOL usingCoreML;

- (nullable instancetype)initWithModelPath:(NSString *)modelPath
                                  useCoreML:(BOOL)useCoreML
                                     error:(NSError **)error;

- (nullable ORTEngineResult *)runWithInput:(NSData *)input
                                     shape:(NSArray<NSNumber *> *)shape
                                     error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
