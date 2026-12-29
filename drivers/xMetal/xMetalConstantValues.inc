// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <simd/types.h>
@protocol xMetalConstantArrays
- (NSArray *)newNamedConstantArray;
- (NSArray *)newIndexedConstantArray;
@end

@protocol xMetalConstantEntry <NSObject>
@property(readonly) NSUInteger index;
@property(readonly) NSString *name;
@property(readonly) MTLDataType dataType;
@property(readonly) const void *data;
@end

namespace {
using ConstantKey = std::pair<std::string,uint32_t>;
struct ConstantValue {
    air::ConstantType type;
    std::array<uint32_t,4> words{};
};
size_t valueSize(MTLDataType type)
{
    return type <= UINT8_MAX ? air::constantPayloadBytes(air::ConstantType(type)) : 0;
}
}

@interface xMetalFunctionConstantValues ()
- (BOOL)snapshot:(air::ConstantAssignments &)out;
@end

namespace {
bool snapshotConstants(MTLFunctionConstantValues *values, air::ConstantAssignments &out)
{
    if (object_getClass(values) == xMetalFunctionConstantValues.class)
        return [(xMetalFunctionConstantValues *)values snapshot:out];
    MTLFunctionConstantValues<xMetalConstantArrays> *copy = [values copy];
    if (object_getClass(copy) != object_getClass(values) || copy == values ||
        ![copy respondsToSelector:@selector(newIndexedConstantArray)] ||
        ![copy respondsToSelector:@selector(newNamedConstantArray)]) return false;
    auto result = [xMetalFunctionConstantValues new];
    auto replay = [MTLFunctionConstantValues new];
    for (bool named : {false, true}) {
        NSArray *entries = named ? [copy newNamedConstantArray] : [copy newIndexedConstantArray];
        if (![entries isKindOfClass:NSArray.class]) return false;
        for (id<xMetalConstantEntry> item in entries) {
            if (![item respondsToSelector:@selector(dataType)] || !valueSize(item.dataType) ||
                ![item respondsToSelector:@selector(data)] || !item.data) return false;
            if (named) {
                if (![item respondsToSelector:@selector(name)] || ![item.name isKindOfClass:NSString.class] ||
                    !item.name.length) return false;
                [result setConstantValue:item.data type:item.dataType withName:item.name];
                [replay setConstantValue:item.data type:item.dataType withName:item.name];
            } else {
                if (![item respondsToSelector:@selector(index)] || item.index > UINT16_MAX) return false;
                [result setConstantValue:item.data type:item.dataType atIndex:item.index];
                [replay setConstantValue:item.data type:item.dataType atIndex:item.index];
            }
        }
    }
    return [copy isEqual:replay] && [result snapshot:out];
}
}

@implementation xMetalFunctionConstantValues {
    std::map<ConstantKey,ConstantValue> _items;
    BOOL _invalid;
}
- (void)reset
{
    @synchronized (self) {
        _items.clear();
        _invalid = NO;
    }
}
- (void)setConstantValue:(const void *)value type:(MTLDataType)type atIndex:(NSUInteger)index
{
    [self setConstantValues:value type:type withRange:NSMakeRange(index,1)];
}
- (void)setConstantValues:(const void *)values type:(MTLDataType)type withRange:(NSRange)range
{
    @synchronized (self) {
        const size_t n = valueSize(type);
        if (!n || !values || range.location > UINT16_MAX ||
            range.length > (UINT16_MAX + 1u) - range.location) {
            _invalid = YES;
            return;
        }
        try {
            // Three-lane SIMD arrays use four-lane slots. Copy only the payload.
            const size_t stride = n == 6 ? sizeof(simd_ushort3) : n == 12 ? sizeof(simd_float3) : n;
            const auto *p = static_cast<const uint8_t *>(values);
            for (NSUInteger i = 0; i < range.length; ++i) {
                ConstantValue item{air::ConstantType(type)};
                std::memcpy(item.words.data(), p + i * stride, n);
                _items[{{},uint32_t(range.location + i)}] = item;
            }
        } catch (const std::exception &) {
            _invalid = YES;
        }
    }
}
- (void)setConstantValue:(const void *)value type:(MTLDataType)type withName:(NSString *)name
{
    const size_t n = valueSize(type);
    NSData *utf = [name isKindOfClass:NSString.class] ?
        [name dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO] : nil;
    @synchronized (self) {
        if (!value || !n || !utf.length || std::memchr(utf.bytes, 0, utf.length)) {
            _invalid = YES;
            return;
        }
        try {
            ConstantValue item{air::ConstantType(type)};
            std::memcpy(item.words.data(), value, n);
            std::string key(static_cast<const char *>(utf.bytes),utf.length);
            _items[{std::move(key),UINT32_MAX}] = item;
        } catch (const std::exception &) {
            _invalid = YES;
        }
    }
}
- (id)copyWithZone:(NSZone *)zone
{
    auto *result = [[xMetalFunctionConstantValues allocWithZone:zone] init];
    if (!result) return nil;
    @synchronized (self) {
        try {
            result->_items = _items;
            result->_invalid = _invalid;
        } catch (const std::exception &) {
            return nil;
        }
    }
    return result;
}
- (BOOL)snapshot:(air::ConstantAssignments &)out
{
    @synchronized (self) {
        out.clear();
        if (_invalid) return NO;
        try {
            out.reserve(_items.size());
            for (const auto &[key,value] : _items)
                out.push_back({key.first,key.second,value.type,value.words[0],
                               {value.words[1],value.words[2],value.words[3]}});
            return YES;
        } catch (const std::exception &) {
            out.clear();
            return NO;
        }
    }
}
@end
