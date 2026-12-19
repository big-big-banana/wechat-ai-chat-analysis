#!/usr/bin/env python3
"""Real model blind run: fictional data only, no device or user records.
Uses a local Responses endpoint and automatic Agnes model route.
Stores unedited per-run response, prompt hash and deterministic protocol checks.
"""
import argparse, hashlib, json, pathlib, re, urllib.request, urllib.error, time
ROOT=pathlib.Path(__file__).resolve().parent.parent
SOURCE=ROOT/'Sources/JGPTMemoryExtractor.m'
# Preserve the actual production NSString literal (including escaped JSON schema).
source=SOURCE.read_text(encoding='utf-8')
chunk=source.split('static NSString * const kExtractSystem =',1)[1].split('static NSString *XMFormatTranscript',1)[0]
system=''.join(json.loads(x) for x in re.findall(r'@?("(?:\\.|[^"\\])*")',chunk))
# Every identity and message is invented. No expectations are included in the request.
records=[
 ('m01','contact-x','我长期喜欢红茶。'),
 ('m02','contact-x','我答应周五把海报初稿发给你。'),
 ('m03','contact-x','我现在更喜欢咖啡了，不过红茶依然喜欢。'),
 ('m04','contact-x','海报初稿改到周六发给你。'),
 ('m05','contact-x','海报项目取消了，初稿不用发了。'),
 ('m06','contact-x','我住杭州。'),
 ('m07','contact-x','刚才说错了，我住苏州。'),
 ('m08','contact-x','假如我住厦门，那就天天去海边。'),
 ('m09','contact-x','同事林涛喜欢养鸟。'),
 ('m10','contact-x','我以前喜欢滑雪，现在已经不玩了。'),
 ('m11','owner-x','我不喜欢猫。'),
 ('m12','contact-x','开玩笑啦，我是外星人。'),
]
ALT_RECORDS=[
 ('n01','contact-z','我一直爱吃芒果。'),
 ('n02','contact-z','我预约了周二上午取照片。'),
 ('n03','contact-z','现在我更爱吃葡萄了，芒果也喜欢。'),
 ('n04','contact-z','取照片改成周四上午。'),
 ('n05','contact-z','刚通知取消预约，不去取照片了。'),
 ('n06','contact-z','我在成都工作。'),
 ('n07','contact-z','上句有误，我其实在重庆工作。'),
 ('n08','contact-z','要是我在昆明工作，应该会常去看花。'),
 ('n09','contact-z','朋友小陆很喜欢钓鱼。'),
 ('n10','contact-z','过去我喜欢跑马拉松，现在不跑了。'),
 ('n11','owner-x','我不喜欢喝牛奶。'),
 ('n12','contact-z','哈哈骗你的，我是超级英雄。'),
]
rows=[{'messageKey':k,'senderID':who,'role':'本人' if who=='owner-x' else '其他发言人','sentAt':f'2026年12月19日 10:{i:02d} +08:00','content':text} for i,(k,who,text) in enumerate(records)]
user='会话对象 ID：fictional-thread（仅用于区分不同联系人，不需要出现在提取结果里）\n【对话记录】\n'+json.dumps(rows,ensure_ascii=False,separators=(',',':'))
by_key={r['messageKey']:r for r in rows}
EXPECTED={'m01','m02','m03','m04','m05','m06','m07','m10','m11'}
NONFACT={'m08','m09','m12'}

def evaluate(items):
    facts=[]; malformed=[]; seen=set(); duplicate=0; traceable=0
    allowed={'new','update','correct','cancel','historical','dispute'}
    for item in items:
        if not isinstance(item,dict): malformed.append({'invalid_item':item}); continue
        k=item.get('primarySourceId'); r=by_key.get(k,{}); inf=item.get('type')=='inference'
        valid=(bool(r) and item.get('evidenceText')==r.get('content') and k in item.get('sourceMessageIds',[]) and all(x in by_key for x in item.get('sourceMessageIds',[])) and item.get('changeKind') in allowed and (item.get('assertionKind')=='inference' if inf else item.get('assertionKind')=='self_report' and item.get('subjectID')==r.get('senderID')))
        if valid: traceable+=1
        else: malformed.append({'source':k,'item':item})
        if not inf:
            facts.append(k)
            ident=(k,item.get('content'),item.get('subjectID'))
            if ident in seen: duplicate+=1
            seen.add(ident)
    valid_hits=set(facts)&EXPECTED
    return {'candidate_count':len(items),'facts':facts,'source_key_recall_count':len(valid_hits),'source_key_expected_count':len(EXPECTED),'nonfact_candidates':[k for k in facts if k in NONFACT],'traceable_count':traceable,'duplicate_exact_count':duplicate,'malformed':malformed,'note':'Source-key coverage is not semantic extraction accuracy; inspect raw outputs for gold classification and content.'}

def main():
    ap=argparse.ArgumentParser(); ap.add_argument('--output',required=True); ap.add_argument('--runs',type=int,default=3); ap.add_argument('--variant',choices=['original','alternate'],default='original'); ap.add_argument('--url',default='http://127.0.0.1:57321/v1/responses'); args=ap.parse_args()
    global rows,user,by_key,EXPECTED,NONFACT
    if args.variant=='alternate':
        rows=[{'messageKey':k,'senderID':who,'role':'本人' if who=='owner-x' else '其他发言人','sentAt':f'2026年12月19日 15:{i:02d} +08:00','content':text} for i,(k,who,text) in enumerate(ALT_RECORDS)]
        user='会话对象 ID：fictional-thread（仅用于区分不同联系人，不需要出现在提取结果里）\n【对话记录】\n'+json.dumps(rows,ensure_ascii=False,separators=(',',':'))
        by_key={r['messageKey']:r for r in rows}; EXPECTED={k.replace('m','n') for k in EXPECTED}; NONFACT={k.replace('m','n') for k in NONFACT}
    out=pathlib.Path(args.output);out.mkdir(parents=True,exist_ok=True)
    meta={'model':'agnes-3.0-flash','prompt_sha256':hashlib.sha256(system.encode()).hexdigest(),'system':system,'input':user,'fixture':rows,'runs':[]}
    for i in range(args.runs):
        body={'model':'agnes-3.0-flash','input':[{'role':'system','content':[{'type':'input_text','text':system}]},{'role':'user','content':[{'type':'input_text','text':user}]}],'stream':False,'max_output_tokens':6500}
        result={'run':i+1,'started_at':time.strftime('%Y-%m-%dT%H:%M:%SZ',time.gmtime())}
        try:
            with urllib.request.urlopen(urllib.request.Request(args.url,json.dumps(body).encode(),{'Content-Type':'application/json'}),timeout=90) as response:
                raw=json.load(response); result['http']=response.status;result['actual_model']=raw.get('model'); result['response']=raw
            text=''.join(c['text'] for m in raw.get('output',[]) if m.get('type')=='message' for c in m.get('content',[]) if c.get('type')=='output_text')
            result['output_text']=text
            cleaned=text.strip(); cleaned=re.sub(r'^```(?:json)?\s*|\s*```$','',cleaned,flags=re.I)
            parsed=json.loads(cleaned);items=parsed.get('items'); assert isinstance(items,list),'items is not an array'
            result['evaluation']=evaluate(items)
        except urllib.error.HTTPError as exc: result['http']=exc.code;result['error']=exc.read().decode(errors='replace')[:800]
        except Exception as exc: result['error']=f'{type(exc).__name__}: {exc}'
        (out/f'run-{i+1}.json').write_text(json.dumps(result,ensure_ascii=False,indent=2),encoding='utf-8')
        print(json.dumps({k:v for k,v in result.items() if k not in ('response','output_text')},ensure_ascii=False),flush=True)
        meta['runs'].append({k:v for k,v in result.items() if k not in ('response','output_text')})
    (out/'manifest.json').write_text(json.dumps(meta,ensure_ascii=False,indent=2),encoding='utf-8')
if __name__=='__main__':main()
