#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface NativeTensorRunner : NSObject
- (nullable instancetype)initWithModelPath:(NSString *)path error:(NSError **)error;
- (nullable NSDictionary<NSString *, NSData *> *)runWithInput:(NSData *)data shape:(NSArray<NSNumber *> *)shape error:(NSError **)error NS_SWIFT_NAME(run(input:shape:));
@end
NS_ASSUME_NONNULL_END
