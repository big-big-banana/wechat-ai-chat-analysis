#!/usr/bin/env python3
# Embed local HTML, JavaScript, and CSS so the tweak has no runtime file dependency.
import base64
import pathlib

here = pathlib.Path(__file__).parent
resources = {
    "kJGPTHtmlLines": (here / "h5" / "index.html").read_bytes(),
    "kJGPTScriptLines": (here / "h5" / "assistant.js").read_bytes(),
    "kJGPTStyleLines": (here / "h5" / "assistant.css").read_bytes(),
}

arrays = []
for name, data in resources.items():
    encoded = base64.b64encode(data).decode("ascii")
    lines = [encoded[i:i + 76] for i in range(0, len(encoded), 76)]
    arrays.append(
        f"static const char *const {name}[] = {{\n"
        + "\n".join(f'    "{line}",' for line in lines)
        + "\n    NULL\n};\n"
    )

impl = '''#import "JGPTH5Bundle.h"

// Generated from h5/index.html, h5/assistant.js, and h5/assistant.css.
// Regenerate after editing these resources: python3 Sources/web/gen_bundle.py
''' + "\n".join(arrays) + '''
static NSData *JGPTDecodeLines(const char *const *source) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSUInteger i = 0; source[i]; i++) [parts addObject:@(source[i])];
    return [[NSData alloc] initWithBase64EncodedString:[parts componentsJoinedByString:@""] options:0];
}

@implementation JGPTH5Bundle

+ (NSString *)htmlContent {
    return [[NSString alloc] initWithData:JGPTDecodeLines(kJGPTHtmlLines) encoding:NSUTF8StringEncoding] ?: @"";
}

+ (NSString *)userScriptSource {
    NSString *script = [[NSString alloc] initWithData:JGPTDecodeLines(kJGPTScriptLines) encoding:NSUTF8StringEncoding];
    NSString *css = [[NSString alloc] initWithData:JGPTDecodeLines(kJGPTStyleLines) encoding:NSUTF8StringEncoding];
    if (!script || !css) return @"";
    NSData *jsonArray = [NSJSONSerialization dataWithJSONObject:@[css] options:0 error:NULL];
    if (!jsonArray.length) return @"";
    NSString *json = [[NSString alloc] initWithData:jsonArray encoding:NSUTF8StringEncoding];
    if (json.length < 2) return @"";
    NSString *cssLiteral = [json substringWithRange:NSMakeRange(1, json.length - 2)];
    return [script stringByReplacingOccurrencesOfString:@"__JGPT_CSS_JSON__" withString:cssLiteral];
}

+ (NSString *)h5Version { return @"h5.6.0"; }

+ (NSUInteger)h5ByteLength {
    return JGPTDecodeLines(kJGPTHtmlLines).length
        + JGPTDecodeLines(kJGPTScriptLines).length
        + JGPTDecodeLines(kJGPTStyleLines).length;
}

@end
'''
(here / "JGPTH5Bundle.m").write_text(impl)
print("generated JGPTH5Bundle.m:", ", ".join(f"{len(data)} {name}" for name, data in resources.items()))
