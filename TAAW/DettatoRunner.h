#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface DettatoRunner : NSObject
@property(nonatomic, readonly) NSString *backend;
- (nullable instancetype)initWithModelPath:(NSString *)path error:(NSError **)error;
- (nullable NSData *)runWindow:(NSData *)pcm error:(NSError **)error;
+ (BOOL)hasEvidenceBudget;
- (nullable NSData *)hiddenWithPCM:(NSData *)pcm spans:(NSData *)spans weights:(NSData *)weights error:(NSError **)error NS_SWIFT_NAME(hidden(pcm:spans:weights:));
- (nullable NSData *)repairWithInputs:(NSArray<NSData *> *)data noteCount:(NSInteger)noteCount error:(NSError **)error NS_SWIFT_NAME(repair(inputs:noteCount:));

@end
NS_ASSUME_NONNULL_END
