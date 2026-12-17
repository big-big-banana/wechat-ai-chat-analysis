#import <Foundation/Foundation.h>

// 第三阶段 P3.1：时间语义系统。
// 核心红线（对应审计 B1~B6）：
//  - 相对时间解析的基准（referenceTime）= 该消息自己的发送时间，不是当前/导入时间；
//  - 缺 timestamp 的消息不得伪造发送时间（未知就是未知）；
//  - 模型/相对词推断的时间必须标 inferred，confidence 上限 0.8；
//  - 只提取消息里出现的时间，没出现的不编造；解析不出就 unknown，不硬凑。

// 时间精度：越粗越不能擅自补细
typedef NS_ENUM(NSInteger, JGPTTimePrecision) {
    JGPTTimePrecisionUnknown = 0,
    JGPTTimePrecisionSecond,
    JGPTTimePrecisionHour,
    JGPTTimePrecisionDay,
    JGPTTimePrecisionWeek,
    JGPTTimePrecisionMonth,
    JGPTTimePrecisionYear,
};

// 时间来源
typedef NS_ENUM(NSInteger, JGPTTimeSource) {
    JGPTTimeSourceUnknown = 0,
    JGPTTimeSourceMessageTime,
    JGPTTimeSourceExplicit,
    JGPTTimeSourceInferred,
};

// 统一时间引用
@interface JGPTTimeRef : NSObject
@property (nonatomic, assign) NSTimeInterval anchor;
@property (nonatomic, assign) JGPTTimePrecision precision;
@property (nonatomic, assign) JGPTTimeSource source;
@property (nonatomic, assign) double confidence;
@property (nonatomic, copy) NSString *timezone;
- (NSString *)displayString;
- (NSDictionary *)dictionary;
+ (instancetype)refFromDictionary:(NSDictionary *)d;
+ (instancetype)unknown;
@end

// 相对时间解析器
@interface JGPTRelativeTime : NSObject
+ (JGPTTimeRef *)resolve:(NSString *)expr
            referenceTime:(NSTimeInterval)ref
                 timezone:(NSString *)tz;
+ (BOOL)isPastTense:(NSString *)expr;
@end

// 统一时间语义入口
@interface JGPTTimeSemantics : NSObject
+ (JGPTTimeRef *)eventTimeFromContent:(NSString *)content
                            messageTime:(NSTimeInterval)messageTime
                            timezone:(NSString *)tz;
+ (JGPTTimeRef *)timeRefForEntry:(NSDictionary *)entry;
@end
