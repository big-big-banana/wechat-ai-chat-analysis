#import <Foundation/Foundation.h>

@class JGPTJudgeResult;
@class JGPTMemoryNote;
@class JGPTContextPackage;

@interface JGPTPrompts : NSObject

+ (NSArray<NSString *> *)toneNames;
+ (NSArray<NSString *> *)riskLevels;
+ (NSArray<NSString *> *)strategies;
+ (NSArray<NSString *> *)actionCandidates;
+ (NSArray<NSString *> *)humanIntents;

+ (NSString *)judgeSystemPrompt;
+ (NSString *)judgeUserPrompt:(NSString *)text
                     history:(NSString *)history
                        note:(JGPTMemoryNote *)note
                     contact:(NSString *)contact
                       group:(BOOL)isGroup;

+ (NSString *)humanReadPrompt:(NSString *)text
                      history:(NSString *)history
                         note:(JGPTMemoryNote *)note
                      contact:(NSString *)contact;

+ (NSString *)draftPrompt:(JGPTJudgeResult *)result
                    note:(JGPTMemoryNote *)note
                 history:(NSString *)history
                    tones:(NSArray<NSString *> *)tones
                  realTone:(BOOL)realTone
                    count:(NSInteger)count;

// 新入口：直接吃 JGPTContextBuilder 产出的完整上下文包，
// 不再让调用方自己拼 text + history 两个裸字符串（避免重复注入 / 顺序错乱）。
+ (NSString *)judgeUserPromptWithPackage:(JGPTContextPackage *)pkg
                                contact:(NSString *)contact
                                  group:(BOOL)isGroup;

+ (NSString *)draftPromptWithResult:(JGPTJudgeResult *)result
                             package:(JGPTContextPackage *)pkg
                               tones:(NSArray<NSString *> *)tones
                             realTone:(BOOL)realTone
                                count:(NSInteger)count;

+ (NSString *)memoryUpdatePrompt:(JGPTMemoryNote *)note
                       transcript:(NSString *)transcript;

+ (NSString *)closingKeywords;

@end
