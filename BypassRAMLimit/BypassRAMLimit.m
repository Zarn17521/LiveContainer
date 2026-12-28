//
//  main.m
//  LiveContainer
//
//  Bounded shared-memory transport experiment for LiveProcess.
//
@import Foundation;
#import <mach/mach.h>
#import "../LiveContainer/FoundationPrivate.h"
#import "../LiveContainer/UIKitPrivate.h"
#import "../LiveContainer/LCSharedUtils.h"
#import "../LiveContainer/utils.h"

static const vm_size_t kRegionSize = 16ull * 1024 * 1024;
static const vm_size_t kMaximumTotalBytes = 64ull * 1024 * 1024;

@interface LCShmemItem : NSExtensionItem
+ (instancetype)itemWithMemory:(xpc_object_t)mem;
- (xpc_object_t)memory;
@end

@interface LiveProcessHandler : NSObject<NSExtensionRequestHandling>
+ (NSExtensionContext *)extensionContext;
+ (NSDictionary *)retrievedAppInfo;
@end

int main(void) {
    Class handlerClass = NSClassFromString(@"LiveProcessHandler");
    if (!handlerClass) {
        NSLog(@"BypassRAMLimit: LiveProcessHandler class unavailable");
        return 1;
    }

    NSExtensionContext *context = [handlerClass extensionContext];
    if (!context) {
        NSLog(@"BypassRAMLimit: extension context unavailable");
        return 1;
    }

    NSMutableArray<LCShmemItem *> *shmemArray = [NSMutableArray array];
    const uint64_t physicalMemory = NSProcessInfo.processInfo.physicalMemory;
    const vm_size_t totalLimit = MIN(kMaximumTotalBytes, (vm_size_t)(physicalMemory / 64));
    const NSUInteger regionCount = (NSUInteger)(totalLimit / kRegionSize);

    for (NSUInteger i = 0; i < regionCount; i++) {
        vm_address_t address = 0;
        kern_return_t result = vm_allocate(mach_task_self(), &address, kRegionSize, VM_FLAGS_ANYWHERE);
        if (result != KERN_SUCCESS) {
            NSLog(@"BypassRAMLimit: vm_allocate failed at region %lu: %d",
                  (unsigned long)i, result);
            break;
        }

        xpc_object_t memory = xpc_shmem_create((void *)(uintptr_t)address, kRegionSize);
        if (!memory) {
            NSLog(@"BypassRAMLimit: xpc_shmem_create failed at region %lu", (unsigned long)i);
            vm_deallocate(mach_task_self(), address, kRegionSize);
            break;
        }

        LCShmemItem *item = [LCShmemItem itemWithMemory:memory];
        xpc_release(memory);
        if (!item) {
            NSLog(@"BypassRAMLimit: could not create extension item at region %lu", (unsigned long)i);
            vm_deallocate(mach_task_self(), address, kRegionSize);
            break;
        }

        [shmemArray addObject:item];
    }

    NSLog(@"BypassRAMLimit: sending %lu shared-memory regions (%llu bytes reserved)",
          (unsigned long)shmemArray.count,
          (unsigned long long)(shmemArray.count * kRegionSize));

    [context completeRequestReturningItems:shmemArray completionHandler:^(BOOL expired) {
        NSLog(@"BypassRAMLimit: extension request completed (expired=%d)", expired);
    }];

    CFRunLoopRun();
    return 0;
}

@implementation LCShmemItem
+ (BOOL)supportsSecureCoding { return YES; }

+ (instancetype)itemWithMemory:(xpc_object_t)mem {
    if (!mem) return nil;
    LCShmemItem *item = [self new];
    item.userInfo = @{@"shmem": (__bridge id)mem};
    return item;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [(NSXPCCoder *)coder encodeXPCObject:self.userInfo[@"shmem"]
                                  forKey:@"shmem"];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        xpc_object_t memory = [(NSXPCCoder *)coder
            decodeXPCObjectOfType:XPC_TYPE_SHMEM forKey:@"shmem"];
        if (!memory) return nil;
        self.userInfo = @{@"shmem": (__bridge id)memory};
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    LCShmemItem *copy = [[[self class] allocWithZone:zone] init];
    copy.userInfo = self.userInfo;
    return copy;
}

- (NSString *)description {
    return [self.memory description];
}

- (xpc_object_t)memory {
    return (__bridge xpc_object_t)self.userInfo[@"shmem"];
}
@end

#pragma mark - Code to be called from LiveContainer to spawn this payload
@implementation NSExtension(BypassRAMLimitPayload)
+ (void)spawnBypassRAMLimitPayload {
    NSError *error = nil;
    NSExtension *extension = [NSExtension
        extensionWithIdentifier:[PrivClass(LCSharedUtils) liveProcessBundleIdentifier]
        error:&error];
    if (!extension) {
        NSLog(@"BypassRAMLimit: LiveProcess not found: %@", error);
        return;
    }

    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{
        @"customPayloadDylib": @"@rpath/BypassRAMLimit.framework/BypassRAMLimit",
        @"customPayloadEntry": @"main"
    };

    extension.requestCompletionBlock = ^(NSUUID *uuid, NSArray *items) {
        NSUInteger mappedCount = 0;
        uint64_t mappedBytes = 0;

        for (LCShmemItem *shmemItem in items) {
            xpc_object_t memory = shmemItem.memory;
            if (!memory) {
                NSLog(@"BypassRAMLimit: received item without shared memory");
                continue;
            }

            void *map = NULL;
            size_t size = xpc_shmem_map(memory, &map);
            if (!map || size == 0) {
                NSLog(@"BypassRAMLimit: xpc_shmem_map failed (map=%p size=%zu)", map, size);
                continue;
            }

            mappedCount++;
            mappedBytes += size;
            NSLog(@"BypassRAMLimit: mapped shared-memory region %p size 0x%zx",
                  map, size);
        }

        NSLog(@"BypassRAMLimit: mapping result regions=%lu bytes=%llu; mapping alone is not guest-heap proof",
              (unsigned long)mappedCount, (unsigned long long)mappedBytes);
    };

    extension.requestCancellationBlock = ^(NSUUID *uuid, NSError *requestError) {
        NSLog(@"BypassRAMLimit: request cancelled: %@", requestError);
    };
    extension.requestInterruptionBlock = ^(NSUUID *uuid) {
        NSLog(@"BypassRAMLimit: request interrupted");
    };

    [extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
        CFRunLoopStop(CFRunLoopGetMain());
    }];
    CFRunLoopRun();
}
@end
