// SPDX-License-Identifier: BSD-2-Clause-Patent
- (void)clearSubmissionKeys
{
    if (_worker) dispatch_queue_set_specific(_worker,&_submissionTarget,nullptr,nullptr);
    if (_submissionTarget) dispatch_queue_set_specific(_submissionTarget,&_submissionTarget,nullptr,nullptr);
}
- (void)dealloc { [self clearSubmissionKeys]; }
- (void)setSubmissionQueue:(dispatch_queue_t)queue
{
    @synchronized (self) {
        checkState(!_activeCommands, @"Configure the submission queue while idle");
        [self clearSubmissionKeys];
        _submissionTarget = queue;
        _worker = queue
            ? dispatch_queue_create_with_target("org.unixnu.xMetal.submit", DISPATCH_QUEUE_SERIAL, queue)
            : dispatch_queue_create("org.unixnu.xMetal.submit", serialQueueAttr());
        dispatch_queue_set_specific(_worker,&_submissionTarget,&_submissionTarget,nullptr);
        if (queue) dispatch_queue_set_specific(queue,&_submissionTarget,&_submissionTarget,nullptr);
    }
}
- (void)setCompletionQueue:(dispatch_queue_t)queue
{
    @synchronized (self) {
        checkState(!_activeCommands, @"Configure the completion queue while idle");
        _completionCallbacks = queue
            ? dispatch_queue_create_with_target("org.unixnu.xMetal.completed", DISPATCH_QUEUE_SERIAL, queue)
            : dispatch_queue_create("org.unixnu.xMetal.completed", serialQueueAttr());
    }
}
- (NSUInteger)getGPUPriority
{
    std::lock_guard<std::mutex> guard(_priorityLock);
    return _gpuPriority;
}
- (NSUInteger)getBackgroundGPUPriority
{
    std::lock_guard<std::mutex> guard(_priorityLock);
    return _backgroundGPUPriority;
}
- (BOOL)setGPUPriority:(NSUInteger)priority
{
    if (priority > 5u || priority == 3u) return NO;
    // Keep the IPC and getter state in one transaction without holding the FIFO monitor.
    std::lock_guard<std::mutex> guard(_priorityLock);
    if (_device.session->setPriority(uint32_t(priority), uint32_t(_backgroundGPUPriority))) return NO;
    _gpuPriority = priority;
    return YES;
}
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority
{
    if (priority > 5u) return NO;
    std::lock_guard<std::mutex> guard(_priorityLock);
    if (_device.session->setPriority(uint32_t(_gpuPriority), uint32_t(priority))) return NO;
    _backgroundGPUPriority = priority;
    return YES;
}
- (BOOL)setGPUPriority:(NSUInteger)priority offset:(unsigned short)offset
{
    return !offset && [self setGPUPriority:priority];
}
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority offset:(unsigned short)offset
{
    return !offset && [self setBackgroundGPUPriority:priority];
}
- (BOOL)_setGPUPriority:(NSUInteger)priority backgroundPriority:(NSUInteger)background
{
    if (priority > 5u || priority == 3u || background > 5u) return NO;
    std::lock_guard<std::mutex> guard(_priorityLock);
    if (_device.session->setPriority(uint32_t(priority), uint32_t(background))) return NO;
    _gpuPriority = priority;
    _backgroundGPUPriority = background;
    return YES;
}
