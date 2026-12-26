#import "DettatoRunner.h"
#import <onnxruntime/onnxruntime_c_api.h>
#import <os/proc.h>


// Native ONNX Runtime from Microsoft's signed NuGet distribution.
// One 8-second 16 kHz float PCM window -> the six source-evidence maps.
static const NSUInteger kInputBytes=128000*sizeof(float);
static const NSUInteger kOutputCount=6*400*88;
static const NSUInteger kPianoInputBytes=160000*sizeof(float);
static const NSUInteger kPianoOutputCount=1001*88;

@interface DettatoRunner () {
    const OrtApi *_api;
    OrtEnv *_env;
    OrtSession *_session;
    OrtMemoryInfo *_memory;
}
@property(nonatomic,readwrite) NSString *backend;
@property(nonatomic,copy) NSString *modelPath;
@property(nonatomic) BOOL precisionPiano;
@end

@implementation DettatoRunner
- (BOOL)check:(OrtStatus *)status error:(NSError **)error {
    if (!status) return YES;
    const char *reason=_api->GetErrorMessage(status);
    if (error) *error=[NSError errorWithDomain:@"MIDIDettato" code:_api->GetErrorCode(status) userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithUTF8String:reason ?: "ONNX Runtime error"]}];
    _api->ReleaseStatus(status);
    return NO;
}
// The 8-second model is unchanged. Use native CPU directly instead of
// compiling Core ML graph partitions on the phone; compilation can exhaust
// the application memory budget before the first progress callback.
- (BOOL)makeSession:(NSString *)path error:(NSError **)error {
    OrtSessionOptions *options=NULL;
    if (![self check:_api->CreateSessionOptions(&options) error:error]) return NO;
    BOOL ok=[self check:_api->SetIntraOpNumThreads(options,2) error:error]
      && [self check:_api->SetInterOpNumThreads(options,1) error:error]
      && [self check:_api->SetSessionExecutionMode(options,ORT_SEQUENTIAL) error:error]
      && [self check:_api->SetSessionGraphOptimizationLevel(options,self.precisionPiano?ORT_DISABLE_ALL:ORT_ENABLE_BASIC) error:error]
      && [self check:_api->DisableCpuMemArena(options) error:error]
      && [self check:_api->DisableMemPattern(options) error:error]
      && [self check:_api->AddSessionConfigEntry(options,"session.disable_prepacking","1") error:error]
      && [self check:_api->AddSessionConfigEntry(options,"session.intra_op.allow_spinning","0") error:error];
    if (ok) ok=[self check:_api->CreateSession(_env,path.fileSystemRepresentation,options,&_session) error:error];
    _api->ReleaseSessionOptions(options);
    return ok;
}
- (nullable instancetype)initWithModelPath:(NSString *)path error:(NSError **)error {
    self=[super init];if(!self)return nil;
    self.modelPath=path;
    self.precisionPiano=[path.lastPathComponent isEqualToString:@"piano_note_pedal.onnx"];
    _api=OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if(!_api){if(error)*error=[NSError errorWithDomain:@"MIDIDettato" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Native inference library unavailable"}];return nil;}
    if(![self check:_api->CreateEnv(ORT_LOGGING_LEVEL_WARNING,"MIDI",&_env) error:error])return nil;
    OrtStatus *telemetry=_api->DisableTelemetryEvents(_env); if(telemetry)_api->ReleaseStatus(telemetry);
    if(![self makeSession:path error:error])return nil;
    self.backend=self.precisionPiano?@"Native CPU · high-resolution piano":@"Native CPU · memory-safe";
    if(![self check:_api->CreateCpuMemoryInfo(OrtDeviceAllocator,OrtMemTypeDefault,&_memory) error:error])return nil;
    return self;
}
- (nullable NSData *)runNativeWindow:(NSData *)pcm error:(NSError **)error {
    if(pcm.length!=kInputBytes){if(error)*error=[NSError errorWithDomain:@"MIDIDettato" code:2 userInfo:@{NSLocalizedDescriptionKey:@"Invalid 8-second audio window"}];return nil;}
    int64_t shape[2]={1,128000};
    OrtValue *input=NULL,*output=NULL;OrtTensorTypeAndShapeInfo *info=NULL;NSData *result=nil;
    // ORT uses this immutable input only for the synchronous Run.
    if(![self check:_api->CreateTensorWithDataAsOrtValue(_memory,(void *)pcm.bytes,pcm.length,shape,2,ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,&input) error:error])goto done;
    const char *ins[]={"audio"},*outs[]={"maps"};const OrtValue *values[]={input};
    if(![self check:_api->Run(_session,NULL,ins,values,1,outs,1,&output) error:error])goto done;
    if(![self check:_api->GetTensorTypeAndShape(output,&info) error:error])goto done;
    size_t count=0;ONNXTensorElementDataType type=ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
    if(![self check:_api->GetTensorShapeElementCount(info,&count) error:error]||![self check:_api->GetTensorElementType(info,&type) error:error])goto done;
    if(count!=kOutputCount||type!=ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT){if(error)*error=[NSError errorWithDomain:@"MIDIDettato" code:3 userInfo:@{NSLocalizedDescriptionKey:@"Unexpected model output"}];goto done;}
    void *ptr=NULL;if(![self check:_api->GetTensorMutableData(output,&ptr) error:error])goto done;
    result=[NSData dataWithBytes:ptr length:count*sizeof(float)];
done:
    if(info)_api->ReleaseTensorTypeAndShapeInfo(info);
    if(output)_api->ReleaseValue(output);
    if(input)_api->ReleaseValue(input);
    return result;
}
// Q. Kong et al. high-resolution note model: four [1,1001,88]
// arrays in onset, offset, frame, velocity order. Runs sequentially,
// in a separate native session with graph fusion disabled.
- (nullable NSData *)runPianoWindow:(NSData *)pcm error:(NSError **)error {
    if(pcm.length!=kPianoInputBytes){if(error)*error=[NSError errorWithDomain:@"MIDIDettato" code:5 userInfo:@{NSLocalizedDescriptionKey:@"Invalid high-resolution piano window"}];return nil;}
    int64_t shape[2]={1,160000};
    OrtValue *input=NULL,*outputs[4]={NULL,NULL,NULL,NULL};OrtTensorTypeAndShapeInfo *info=NULL;
    NSMutableData *result=nil;size_t count=0;ONNXTensorElementDataType type=ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;void *ptr=NULL;
    const char *ins[]={"audio"};const char *outs[]={"reg_onset_output","reg_offset_output","frame_output","velocity_output"};const OrtValue *values[1]={NULL};
    if(![self check:_api->CreateTensorWithDataAsOrtValue(_memory,(void *)pcm.bytes,pcm.length,shape,2,ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,&input) error:error])goto done;
    values[0]=input;
    if(![self check:_api->Run(_session,NULL,ins,values,1,outs,4,outputs) error:error])goto done;
    result=[NSMutableData dataWithCapacity:4*kPianoOutputCount*sizeof(float)];
    for(int j=0;j<4;j++){
        info=NULL;count=0;ptr=NULL;type=ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
        if(![self check:_api->GetTensorTypeAndShape(outputs[j],&info) error:error]||![self check:_api->GetTensorShapeElementCount(info,&count) error:error]||![self check:_api->GetTensorElementType(info,&type) error:error]){
            result=nil;goto done;
        }
        _api->ReleaseTensorTypeAndShapeInfo(info);info=NULL;
        if(count!=kPianoOutputCount||type!=ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT){
            if(error)*error=[NSError errorWithDomain:@"MIDIDettato" code:6 userInfo:@{NSLocalizedDescriptionKey:@"Unexpected high-resolution piano evidence"}];result=nil;goto done;
        }
        if(![self check:_api->GetTensorMutableData(outputs[j],&ptr) error:error]){result=nil;goto done;}
        [result appendBytes:ptr length:count*sizeof(float)];
    }
done:
    if(info)_api->ReleaseTensorTypeAndShapeInfo(info);
    for(int j=0;j<4;j++)if(outputs[j])_api->ReleaseValue(outputs[j]);
    if(input)_api->ReleaseValue(input);
    return result;
}
- (nullable NSData *)runWindow:(NSData *)pcm error:(NSError **)error {
    @autoreleasepool {
        if (!_session || !_memory) {
            if(error)*error=[NSError errorWithDomain:@"MIDIDettato" code:4 userInfo:@{NSLocalizedDescriptionKey:@"Dettato session is not available"}];
            return nil;
        }
        return self.precisionPiano?[self runPianoWindow:pcm error:error]:[self runNativeWindow:pcm error:error];
    }
}
+ (BOOL)hasEvidenceBudget {
    // Leave a generous reserve for the model graph and temporary tensors.
    // A low memory device uses the existing transcription path instead.
    return [NSProcessInfo processInfo].physicalMemory >= 6ULL*1024*1024*1024 && os_proc_available_memory() >= 900ULL*1024*1024;
}
// Dettato's hidden-state output is reduced immediately, in native code.
// No full hidden tensor is copied into Swift, and no whole-track hidden state
// is retained. Do not request stem or insertion output.
- (nullable NSData *)hiddenWithPCM:(NSData *)pcm spans:(NSData *)spans weights:(NSData *)weights error:(NSError **)error {
 @autoreleasepool {
  const size_t C=368,F=400,P=88;
  size_t n=spans.length/(3*sizeof(int32_t));
  if(!_session||pcm.length!=128000*sizeof(float)||weights.length!=F*sizeof(float)||
     spans.length!=n*3*sizeof(int32_t)||n==0||n>20000) return nil;
  int64_t shape[2]={1,128000};
  OrtValue *input=NULL,*output=NULL;OrtTensorTypeAndShapeInfo *info=NULL;
  NSMutableData *result=nil;void *ptr=NULL;size_t count=0;ONNXTensorElementDataType type=ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
  const char *ins[]={"audio"},*outs[]={"hidden"};const OrtValue *values[1]={NULL};
  if(![self check:_api->CreateTensorWithDataAsOrtValue(_memory,(void*)pcm.bytes,pcm.length,shape,2,ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,&input) error:error])goto done;
  values[0]=input;
  if(![self check:_api->Run(_session,NULL,ins,values,1,outs,1,&output) error:error]||
     ![self check:_api->GetTensorTypeAndShape(output,&info) error:error]||
     ![self check:_api->GetTensorShapeElementCount(info,&count) error:error]||
     ![self check:_api->GetTensorElementType(info,&type) error:error]||
     count!=C*F*P||type!=ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT||
     ![self check:_api->GetTensorMutableData(output,&ptr) error:error])goto done;
  result=[NSMutableData dataWithLength:n*2*C*sizeof(float)];
  const float *h=ptr,*w=weights.bytes;const int32_t *s=spans.bytes;float *r=result.mutableBytes;
  for(size_t j=0;j<n;j++){
   int a=s[3*j],b=s[3*j+1],p=s[3*j+2];
   if(p<0||p>=88||a>=b){result=nil;goto done;}
   int lo=MAX(0,a),hi=MIN(400,b);
   for(size_t c=0;c<C;c++){
    const float *lane=h+c*F*P+p;
    if(a>=0&&a<400)r[j*2*C+c]=lane[a*P]*w[a];
    float sum=0;
    for(int t=lo;t<hi;t++)sum+=lane[t*P]*w[t];
    r[j*2*C+C+c]=sum;
   }
  }
done:
  if(info)_api->ReleaseTensorTypeAndShapeInfo(info);
  if(output)_api->ReleaseValue(output);
  if(input)_api->ReleaseValue(input);
  if(!result&&error&&!*error)*error=[NSError errorWithDomain:@"Midiverse.Evidence" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Invalid hidden-state evidence"}];
  return result;
 }
}
- (nullable NSData *)repairWithInputs:(NSArray<NSData *> *)data noteCount:(NSInteger)noteCount error:(NSError **)error {
 @autoreleasepool {
  if(!_session||data.count!=8||noteCount<=0||noteCount>512)return nil;
  size_t n=(size_t)noteCount;
  const char *ins[]={"inst","pitch","vel","on","dur","ev","ctx","grid"};
  const char *outs[]={"keep","don","dur_ratio"};
  int64_t dims[3]={1,n,1};
  const size_t width[]={1,1,1,1,1,769,8,28},outWidths[]={1,201,161};
  OrtValue *inputs[8]={NULL},*outputs[3]={NULL};
  OrtTensorTypeAndShapeInfo *info=NULL;NSMutableData *result=nil;
  for(size_t j=0;j<8;j++){
   BOOL integer=j<3;size_t sz=integer?sizeof(int64_t):sizeof(float);
   NSData *d=data[j];dims[2]=width[j];
   if(d.length!=n*width[j]*sz)goto done;
   if(![self check:_api->CreateTensorWithDataAsOrtValue(_memory,(void*)d.bytes,d.length,dims,j>=5?3:2,
          integer?ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64:ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,&inputs[j]) error:error])goto done;
  }
  if(![self check:_api->Run(_session,NULL,ins,(const OrtValue *const *)inputs,8,outs,3,outputs) error:error])goto done;
  result=[NSMutableData dataWithCapacity:n*(1+201+161)*sizeof(float)];
  for(size_t j=0;j<3;j++){
   size_t count=0;void *ptr=NULL;ONNXTensorElementDataType type=ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
   if(![self check:_api->GetTensorTypeAndShape(outputs[j],&info) error:error]||
      ![self check:_api->GetTensorShapeElementCount(info,&count) error:error]||
      ![self check:_api->GetTensorElementType(info,&type) error:error]||
      count!=n*outWidths[j]||type!=ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT||
      ![self check:_api->GetTensorMutableData(outputs[j],&ptr) error:error]){result=nil;goto done;}
   _api->ReleaseTensorTypeAndShapeInfo(info);info=NULL;
   [result appendBytes:ptr length:count*sizeof(float)];
  }
done:
  if(info)_api->ReleaseTensorTypeAndShapeInfo(info);
  for(size_t j=0;j<3;j++)if(outputs[j])_api->ReleaseValue(outputs[j]);
  for(size_t j=0;j<8;j++)if(inputs[j])_api->ReleaseValue(inputs[j]);
  if(!result&&error&&!*error)*error=[NSError errorWithDomain:@"Midiverse.Evidence" code:2 userInfo:@{NSLocalizedDescriptionKey:@"Invalid repair model evidence"}];
  return result;
 }
}


- (void)dealloc {
    if(_api){if(_memory)_api->ReleaseMemoryInfo(_memory);if(_session)_api->ReleaseSession(_session);if(_env)_api->ReleaseEnv(_env);}
}
@end
