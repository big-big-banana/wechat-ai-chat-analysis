/* 高级管理组件回归：合成 Bridge，将测试入口切回旧导航；生产入口由 JGPTAIChatH5Tests.js 检查。字段与行为仍使用当前页面代码。 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {chromium} = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const dir = path.resolve(__dirname, '../Sources/web/h5');
const html = fs.readFileSync(path.join(dir, 'index.html'), 'utf8');
const js = fs.readFileSync(path.join(dir, 'assistant.js'), 'utf8').replace('route:"conversation"','route:"home"').replace('primaryNav.replaceChildren(button("返回 AI 助手",()=>go("conversation"),"nav-item","arrow"));','').replace('__JGPT_CSS_JSON__', () => JSON.stringify(fs.readFileSync(path.join(dir, 'assistant.css'), 'utf8')));
const boot = () => {
  const now = Math.floor(Date.now()/1000), today = new Date(); today.setHours(0,0,0,0);
  const chats = [{id:'synthetic-a',name:'林舟（测试）',group:false},{id:'synthetic@chatroom',name:'远山项目组（测试）',group:true},{id:'ungranted',name:'未授权联系人',group:false}];
  const a = chats[0].id, g = chats[1].id;
  let granted = [a,g], token, seq = 0;
  const reference = (kind,id,chatID=a) => ({kind,id,chatID});
  const message = {ref:reference('message','m1'),text:'我答应明天把远山项目方案发给你，会议前先对齐。',at:now,outgoing:true,marked:false};
  const group = {ref:reference('message','m2',g),text:'远山小组：本周项目进度已同步到共享文档。',at:now,outgoing:false,marked:false};
  const source = reference('message','m1');
  const base = {chatID:a,category:'promise',status:'open',dueAt:today.getTime()/1000+400,occurredAt:today.getTime()/1000+20,references:[source],confirmed:true};
  let events = [{...base,id:'e1',title:'发送远山项目方案',detail:'汇总接口排期与走查意见。'},{...base,id:'e2',title:'确认原型走查',detail:'跟项目组约定走查时间。',chatID:g,category:'appointment',references:[group.ref],occurredAt:now+3*86400,dueAt:0}];
  let memories = [{ref:reference('memory','r1'),text:'远山项目先走查原型，再确定交付日。',at:now,type:'event',status:'active',inferred:false,sources:[source]}];
  const eventList = p => events.filter(e=>(!e.chatID||granted.includes(e.chatID))&&e.references.every(r=>granted.includes(r.chatID))&&(!p.chatID||e.chatID===p.chatID||e.references.some(r=>r.chatID===p.chatID))&&(!p.status||e.status===p.status)&&(!p.tasks||['task','promise','deadline'].includes(e.category))&&(!p.after||[e.occurredAt,e.dueAt].some(t=>t>=p.after&&t<p.before)));
  const memoryList = p => memories.filter(m=>granted.includes(m.ref.chatID)&&(!p.chatID||m.ref.chatID===p.chatID)&&(!p.query||m.text.includes(p.query)));
  window.__calls = [];
  const respond = (method, p) => {
    if (p.chatID && !granted.includes(p.chatID)) throw Error('该会话未授权');
    switch (method) {
      case 'workspace.catalog': return {chats:chats.filter(c=>c.name.includes(p.query||'')).map(c=>({...c,authorized:granted.includes(c.id)})),granted:chats.filter(c=>granted.includes(c.id)),more:false};
      case 'chat.permissions': return {externalChatIDs:granted,endpoint:'model.example.invalid'};
      case 'history.setAuthorizedChats': granted=[...p.chatIDs];token=null;return {};
      case 'workspace.home': { const e=eventList({}).filter(x=>x.status==='open'); return {todayCount:granted.length,openCount:e.length,upcomingCount:e.length,lastMessageAt:granted.length?now:0,chats:chats.filter(c=>granted.includes(c.id)).map(c=>({...c,count:1,summary:c.group?group.text:message.text})),events:e,upcoming:e,memories:memoryList({})}; }
      case 'workspace.thread': return {chat:chats.find(c=>c.id===p.chatID),messages:[p.chatID===a?message:group],events:eventList(p),memories:memoryList(p),summary:'本机会话摘要：双方正在准备远山方案。',more:false};
      case 'workspace.events': return {items:eventList(p).slice(p.offset||0,(p.offset||0)+16),more:eventList(p).length>(p.offset||0)+16};
      case 'workspace.extract': return {items:granted.includes(a)?[{...base,chatID:a,title:'检查会议材料',detail:message.text,confirmed:false,occurredAt:0,dueAt:0}]:[]};
      case 'workspace.eventSave': { const old=events.find(e=>e.id===p.id);const item={occurredAt:0,dueAt:0,confirmed:true,references:p.sourceID?[source]:[],chatID:p.chatID,id:`new-${++seq}`,...old,...p.fields}; events=events.filter(e=>e.id!==item.id).concat(item);return {item}; }
      case 'workspace.eventDelete': events=events.filter(e=>e.id!==p.id);return {};
      case 'workspace.eventMerge': {const one=events.find(e=>e.id===p.id),other=events.find(e=>e.id===p.otherID);one.references.push(...other.references);events=events.filter(e=>e.id!==other.id);return {item:one};}
      case 'workspace.detail': { const item = p.kind==='message'?[message,group].find(x=>x.ref.id===p.id&&x.ref.chatID===p.chatID):p.kind==='event'?eventList({}).find(e=>e.id===p.id):memoryList({}).find(m=>m.ref.id===p.id);if(!item)throw Error('找不到资料');return {item}; }
      case 'workspace.mark': message.marked=p.marked;return {marked:p.marked};
      case 'workspace.memories': return {items:memoryList(p),more:false};
      case 'workspace.memorySave': {const old=memories.find(m=>m.ref.id===p.id);const item={ref:reference('memory',`r-${++seq}`,p.chatID),type:'profile',at:now,status:'active',sources:p.sourceID?[source]:[],...old,text:p.text,annotation:p.annotation};memories=memories.filter(m=>m.ref.id!==item.ref.id).concat(item);return {item};}
      case 'workspace.memoryDelete': memories=memories.filter(m=>m.ref.id!==p.id);return {};
      case 'workspace.search': return {items:granted.includes(a)?[message]:[]};
      case 'workspace.sync': return {complete:true,inserted:2,fetched:10};
      case 'workspace.prepare': if (!granted.includes(a)||p.query.includes('无匹配')) {token=null;return {items:[],message:'本机没有足够的已授权资料。'};} token='synthetic-token';return {token,endpoint:'model.example.invalid',items:[message]};
      case 'workspace.ask': if(!token||p.token!==token)throw Error('请先预览');token=null;return {answer:'可核查的约定是发送远山项目方案。',items:[message]};
      default: throw Error('未模拟方法 '+method);
    }
  };
  window.webkit = {messageHandlers:{JGPT:{postMessage(request){
    const {method,params,requestId}=request;
    window.__calls.push(request);
    if(['h5_ready','cancel'].includes(method)) return;
    setTimeout(()=>{try{window.sendMessage({type:'response',requestId,ok:true,data:respond(method,params)});}catch(e){window.sendMessage({type:'response',requestId,ok:false,error:{message:e.message}});}},8);
  }}}};
};
const options = process.env.CHROME_EXECUTABLE ? {executablePath:process.env.CHROME_EXECUTABLE} : {};
async function waitText(page,text) { await page.getByText(text,{exact:true}).first().waitFor(); }
async function route(page,name) { await page.getByRole('navigation').getByRole('button',{name,exact:true}).click(); }
async function init(page,connected=true) { await page.setContent(html);if(connected)await page.evaluate(boot);await page.addScriptTag({content:js}); }
async function layout(page) { assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),true); await page.getByRole('navigation').getByRole('button',{name:'AI',exact:true}).waitFor(); }
(async()=>{
  const browser=await chromium.launch(options); const failures=[]; const external=[];
  try {
    const preview=process.env.PREVIEW_DIR;
    if(preview)fs.mkdirSync(preview,{recursive:true});
    for(const [name,viewport,colorScheme] of [['desktop',{width:1440,height:1040},'light'],['mobile',{width:390,height:844},'dark']]) {
      const page=await browser.newPage({viewport,colorScheme,isMobile:name==='mobile',hasTouch:name==='mobile'});
      page.setDefaultTimeout(7000);
      page.on('pageerror',e=>failures.push(e.message)); page.on('request',r=>external.push(r.url())); page.on('dialog',d=>d.accept());
      await init(page);await waitText(page,'从聊天到行动');await layout(page);
      if(preview)await page.screenshot({path:path.join(preview,`${name}-home.png`),fullPage:true});
      await route(page,'会话');await page.getByRole('button',{name:'打开原文',exact:true}).click();
      const dialog=page.getByRole('dialog');await dialog.getByRole('button',{name:'标为重要',exact:true}).click();
      await dialog.getByRole('button',{name:'取消重要标记',exact:true}).waitFor();
      await dialog.getByRole('button',{name:'保存为记忆',exact:true}).click();
      await dialog.getByRole('textbox',{name:'记忆内容'}).fill('用户保存的合成记忆');await dialog.getByRole('button',{name:'保存记忆',exact:true}).click();
      await waitText(page,'记忆已保存'); await route(page,'记忆');
      await page.getByRole('button',{name:'用户保存的合成记忆',exact:true}).click();
      await dialog.getByRole('button',{name:'编辑记忆',exact:true}).click();
      await dialog.getByRole('textbox',{name:'用户批注（可选）'}).fill('测试修改'); await dialog.getByRole('button',{name:'保存记忆',exact:true}).click();
      await page.getByRole('button',{name:'用户保存的合成记忆',exact:true}).click(); await waitText(page,'批注：测试修改');
      await dialog.getByRole('button',{name:'删除记忆',exact:true}).click();await waitText(page,'记忆已删除');
      await route(page,'事件'); await page.getByRole('button',{name:'从聊天整理',exact:true}).click();
      await dialog.getByRole('button',{name:'检查并保存',exact:true}).click(); assert.equal(await dialog.getByLabel('发生日期', {exact:true}).inputValue(),'');
      await dialog.getByRole('button',{name:'确认并保存',exact:true}).click(); await waitText(page,'事件已保存');
      await page.getByRole('button',{name:'检查会议材料',exact:true}).click();
      await dialog.getByRole('button',{name:'微信原文 1',exact:true}).click(); await dialog.getByRole('button',{name:'取消重要标记',exact:true}).waitFor();
      await dialog.getByRole('button',{name:'关闭',exact:true}).click();
      await page.getByRole('button',{name:'日历',exact:true}).click();
      await page.getByRole('heading',{name:'按日期浏览'}).waitFor(); await layout(page);
      const today=new Date(); await page.getByRole('button',{name:`${today.getMonth()+1}月${today.getDate()}日，1 条事件`}).waitFor();
      assert.ok(await page.evaluate(()=>window.__calls.some(c=>c.method==='workspace.events'&&c.params.after<c.params.before)));
      if(preview) await page.screenshot({path:path.join(preview,`${name}-calendar.png`),fullPage:true});
      await page.getByRole('button',{name:'时间轴',exact:true}).click();
      await page.getByRole('button',{name:'检查会议材料',exact:true}).click();
      await dialog.getByRole('button',{name:'标为完成',exact:true}).click(); await dialog.getByRole('button',{name:'恢复待处理',exact:true}).waitFor();
      await dialog.getByRole('button',{name:'合并重复事件',exact:true}).click();
      await dialog.getByRole('combobox',{name:'合并到哪条事件'}).selectOption('e2');
      await dialog.getByRole('button',{name:'确认合并',exact:true}).click(); await waitText(page,'事件已合并，保留双方引用');
      await page.getByRole('combobox',{name:'事件会话'}).selectOption('synthetic-a');
      await page.getByRole('button',{name:'确认原型走查',exact:true}).click();
      await dialog.getByRole('button',{name:'微信原文 2',exact:true}).waitFor();
      await dialog.getByRole('button',{name:'删除事件',exact:true}).click(); await waitText(page,'事件已删除');
      await route(page,'AI'); await page.getByRole('button',{name:'我有哪些尚未完成的约定？',exact:true}).click();
      await page.getByRole('button',{name:'确认发送并回答',exact:true}).waitFor();
      assert.equal(await page.evaluate(()=>window.__calls.filter(c=>c.method==='workspace.ask').length),0);
      await page.getByRole('button',{name:'确认发送并回答',exact:true}).click(); await waitText(page,'可核查的约定是发送远山项目方案。');
      assert.equal(await page.evaluate(()=>window.__calls.filter(c=>c.method==='workspace.ask').length),1);
      await page.getByRole('button',{name:'查看原文',exact:true}).first().click(); await dialog.getByRole('button',{name:'取消重要标记',exact:true}).waitFor();
      await dialog.getByRole('button',{name:'关闭',exact:true}).click();
      await page.getByRole('searchbox').fill('无匹配'); await page.getByRole('button',{name:'检索资料',exact:true}).click();await waitText(page,'证据不足');
      await route(page,'首页');await page.getByRole('button',{name:'授权与隐私',exact:true}).filter({visible:true}).first().click();
      await waitText(page,'已接入 2 个会话'); await dialog.getByRole('checkbox',{name:'林舟（测试）',exact:true}).uncheck(); await dialog.getByRole('checkbox',{name:'远山项目组（测试）',exact:true}).uncheck();
      await dialog.getByRole('button',{name:'保存授权范围',exact:true}).click();await waitText(page,'授权范围已更新');
      await route(page,'会话');await waitText(page,'还没有已授权的会话'); assert.equal(await page.getByText('我答应明天把远山项目方案发给你，会议前先对齐。').count(),0);
      console.log(`${name}: 实际渲染、原文、标记、记忆增改删、候选确认、日历、跨会话合并、AI 确认、撤权通过`);await page.close();
    }
    const offline=await browser.newPage({viewport:{width:320,height:690}});await init(offline,false);await waitText(offline,'工作台暂不可用');await offline.getByRole('button',{name:'重新连接'}).waitFor();await layout(offline);
    assert.deepEqual(failures,[]); assert.deepEqual(external,[]); console.log('离线提示、无页面异常、无网页外部请求：通过');
  }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
