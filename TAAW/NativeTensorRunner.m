#import "NativeTensorRunner.h"
#import <onnxruntime/onnxruntime_c_api.h>
@interface NativeTensorRunner () {
 const OrtApi *_api; OrtEnv *_env; OrtSession *_session; OrtMemoryInfo *_memory;
}
@end
@implementation NativeTensorRunner
- (BOOL)check:(OrtStatus *)s error:(NSError **)error {
 if (!s) return YES;
 if(error)*error=[NSError errorWithDomain:@"Midiverse.NativeInference" code:_api->GetErrorCode(s) userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithUTF8String:_api->GetErrorMessage(s)]}];
 _api->ReleaseStatus(s);return NO;
}
- (instancetype)initWithModelPath:(NSString *)path error:(NSError **)error {
 self=[super init]; if(!self)return nil;
 _api=OrtGetApiBase()->GetApi(ORT_API_VERSION);if(!_api)return nil;
 if(![self check:_api->CreateEnv(ORT_LOGGING_LEVEL_WARNING,"MidiverseNative",&_env) error:error])return nil;
 OrtSessionOptions *o=NULL;
 if(![self check:_api->CreateSessionOptions(&o) error:error])return nil;
 BOOL ok=[self check:_api->SetIntraOpNumThreads(o,2) error:error] && [self check:_api->SetInterOpNumThreads(o,1) error:error] &&
 [self check:_api->SetSessionExecutionMode(o,ORT_SEQUENTIAL) error:error] &&
 [self check:_api->SetSessionGraphOptimizationLevel(o,ORT_ENABLE_BASIC) error:error] &&
 [self check:_api->DisableCpuMemArena(o) error:error] && [self check:_api->DisableMemPattern(o) error:error] &&
 [self check:_api->AddSessionConfigEntry(o,"session.disable_prepacking","1") error:error] &&
 [self check:_api->AddSessionConfigEntry(o,"session.intra_op.allow_spinning","0") error:error];
 if(ok)ok=[self check:_api->CreateSession(_env,path.fileSystemRepresentation,o,&_session) error:error];
 _api->ReleaseSessionOptions(o);
 if(!ok||![self check:_api->CreateCpuMemoryInfo(OrtDeviceAllocator,OrtMemTypeDefault,&_memory) error:error])return nil;
 return self;
}
- (NSDictionary<NSString *,NSData *> *)runWithInput:(NSData *)data shape:(NSArray<NSNumber *> *)shape error:(NSError **)error {
 @autoreleasepool {
  size_t n=0,inCount=0,rank=shape.count,prod=1;int64_t dims[8]={0};
  if(rank==0||rank>8)return nil;
  for(size_t i=0;i<rank;i++){dims[i]=shape[i].longLongValue;if(dims[i]<=0||prod>SIZE_MAX/(size_t)dims[i])return nil;prod*=dims[i];}
  if(prod!=data.length/sizeof(float))return nil;
  OrtAllocator *allocator=NULL;char *inName=NULL;char **outNames=NULL;OrtValue *input=NULL,**outputs=NULL;OrtTensorTypeAndShapeInfo *info=NULL;
  NSMutableDictionary *result=nil;
  if(![self check:_api->GetAllocatorWithDefaultOptions(&allocator) error:error] ||
     ![self check:_api->SessionGetInputCount(_session,&inCount) error:error] || inCount!=1 ||
     ![self check:_api->SessionGetOutputCount(_session,&n) error:error] || n==0 ||
     ![self check:_api->SessionGetInputName(_session,0,allocator,&inName) error:error])goto done;
  outNames=calloc(n,sizeof(char *));outputs=calloc(n,sizeof(OrtValue *));if(!outNames||!outputs)goto done;
  for(size_t i=0;i<n;i++)if(![self check:_api->SessionGetOutputName(_session,i,allocator,&outNames[i]) error:error])goto done;
  if(![self check:_api->CreateTensorWithDataAsOrtValue(_memory,(void*)data.bytes,data.length,dims,rank,ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,&input) error:error])goto done;
  const char *ins[]={inName};const OrtValue *values[]={input};
  if(![self check:_api->Run(_session,NULL,ins,values,1,(const char * const *)outNames,n,outputs) error:error])goto done;
  result=[NSMutableDictionary dictionaryWithCapacity:n];
  for(size_t i=0;i<n;i++){size_t count=0;void *ptr=NULL;ONNXTensorElementDataType type=ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
   if(![self check:_api->GetTensorTypeAndShape(outputs[i],&info) error:error] ||
      ![self check:_api->GetTensorShapeElementCount(info,&count) error:error] ||
      ![self check:_api->GetTensorElementType(info,&type) error:error] ||
      type!=ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT ||
      ![self check:_api->GetTensorMutableData(outputs[i],&ptr) error:error]){result=nil;goto done;}
   _api->ReleaseTensorTypeAndShapeInfo(info);info=NULL;
   result[[NSString stringWithUTF8String:outNames[i]]]=[NSData dataWithBytes:ptr length:count*sizeof(float)];
  }
done:
  if(info)_api->ReleaseTensorTypeAndShapeInfo(info);
  if(outputs){for(size_t i=0;i<n;i++)if(outputs[i])_api->ReleaseValue(outputs[i]);free(outputs);}
  if(outNames){for(size_t i=0;i<n;i++)if(outNames[i]){OrtStatus *st=_api->AllocatorFree(allocator,outNames[i]);if(st)_api->ReleaseStatus(st);}free(outNames);}
  if(inName){OrtStatus *st=_api->AllocatorFree(allocator,inName);if(st)_api->ReleaseStatus(st);}
  if(input)_api->ReleaseValue(input);
  if(!result && error && !*error)*error=[NSError errorWithDomain:@"Midiverse.NativeInference" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Invalid model input or output"}];
  return result;
 }
}
- (void)dealloc {if(_api){if(_memory)_api->ReleaseMemoryInfo(_memory);if(_session)_api->ReleaseSession(_session);if(_env)_api->ReleaseEnv(_env);}}
@end
