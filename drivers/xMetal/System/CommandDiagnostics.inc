// SPDX-License-Identifier: BSD-2-Clause-Patent
typedef void (^xMetalLogHandler)(NSString *,NSString *,MTLLogLevel,NSString *);

@interface xMetalLogState : NSObject <MTLLogState>
@property(nonatomic,strong) xMetalDevice *device;
@property(nonatomic) MTLLogLevel level;
- (void)emit:(NSString *)message;
@end
@implementation xMetalLogState {
    NSMutableArray<xMetalLogHandler> *_handlers;
}
- (void)addLogHandler:(xMetalLogHandler)handler
{
    if (!handler) [NSException raise:NSInvalidArgumentException format:@"Missing Metal log handler"];
    @synchronized (self) {
        if (!_handlers) _handlers=[NSMutableArray array];
        [_handlers addObject:[handler copy]];
    }
}
- (void)emit:(NSString *)message
{
    if (_level>MTLLogLevelError) return;
    NSArray *callbacks;
    @synchronized (self) { callbacks=[_handlers copy]; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        if (!callbacks.count) NSLog(@"xMetal %@",message);
        for (xMetalLogHandler handler in callbacks)
            handler(@"org.unixnu.xMetal",@"CommandBuffer",MTLLogLevelError,message);
    });
}
@end

@implementation xMetalDevice (Logging)
- (id<MTLLogState>)newLogStateWithDescriptor:(MTLLogStateDescriptor *)desc error:(NSError **)error
{
    if (error) *error=nil;
    MTLLogStateDescriptor *d=[desc isKindOfClass:MTLLogStateDescriptor.class] ? [desc copy] : nil;
    BOOL badSize=d && (d.bufferSize<1024 || NSUInteger(d.bufferSize)>self.maxBufferLength);
    if (!d || badSize || d.level<MTLLogLevelUndefined || d.level>MTLLogLevelFault) {
        if (error) *error=[NSError errorWithDomain:MTLLogStateErrorDomain
            code:badSize ? MTLLogStateErrorInvalidSize : MTLLogStateErrorInvalid userInfo:nil];
        return nil;
    }
    auto state=[xMetalLogState new];
    state.device=self;
    state.level=d.level;
    return state;
}
@end

@interface xMetalCommandBufferEncoderInfo : NSObject <MTLCommandBufferEncoderInfo>
@property(nonatomic,strong) NSString *label;
@property(nonatomic,strong) NSArray<NSString *> *debugSignposts;
@property(nonatomic) MTLCommandEncoderErrorState errorState;
@end
@implementation xMetalCommandBufferEncoderInfo
@end

@interface xMetalFunctionLogDebugLocation : NSObject <MTLFunctionLogDebugLocation>
@property(nonatomic,strong) NSString *functionName;
@property(nonatomic,strong) NSURL *URL;
@property(nonatomic) NSUInteger line;
@property(nonatomic) NSUInteger column;
@end
@implementation xMetalFunctionLogDebugLocation
@end

@interface xMetalFunctionLog : NSObject <MTLFunctionLog>
@property(nonatomic,strong) NSString *encoderLabel;
@property(nonatomic,strong) id<MTLFunction> function;
@property(nonatomic,strong) id<MTLFunctionLogDebugLocation> debugLocation;
@property(nonatomic,copy) NSString *message;
@end
@implementation xMetalFunctionLog
- (id<MTLFunctionLogDebugLocation>)debugLocation { return _debugLocation ?: [xMetalFunctionLogDebugLocation new]; }
- (MTLFunctionLogType)type { return MTLFunctionLogTypeValidation; }
- (NSString *)description { return _message; }
@end

@interface xMetalLogContainer : NSObject <MTLLogContainer>
@property(nonatomic,copy) NSArray *entries;
@end
@implementation xMetalLogContainer
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained *)items count:(NSUInteger)n
{
    return [_entries countByEnumeratingWithState:state objects:items count:n];
}
@end

static bool validLog(id value,xMetalDevice *device)
{
    return !value || (object_getClass(value)==xMetalLogState.class && [(xMetalLogState *)value device]==device);
}
