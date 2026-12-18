(function () {
  "use strict";
  const VERSION = "h5.6.1";
  if (!Element.prototype.replaceChildren) Element.prototype.replaceChildren = function (...nodes) {
    this.textContent = ""; this.append(...nodes);
  };
  const CSS = __JGPT_CSS_JSON__;
  const icons = {
    home:'<rect x="3" y="3" width="7" height="7" rx="1.5"/><rect x="14" y="3" width="7" height="7" rx="1.5"/><rect x="3" y="14" width="7" height="7" rx="1.5"/><rect x="14" y="14" width="7" height="7" rx="1.5"/>',
    chats:'<path d="M21 11.5a7.5 7.5 0 0 1-7.5 7.5H6l-3 2v-9.5A7.5 7.5 0 0 1 10.5 4h3a7.5 7.5 0 0 1 7.5 7.5Z"/><path d="M8 10h8m-8 4h5"/>',
    events:'<rect x="3" y="5" width="18" height="16" rx="3"/><path d="M7 3v4m10-4v4M3 10h18m-13 5 2 2 5-4"/>',
    memory:'<path d="M4 6a2 2 0 0 1 2-2h14v17H6a2 2 0 0 1-2-2V6Zm0 12h16M9 8h7m-7 4h4"/>',
    ai:'<path d="M12 3c.7 5.7 3.3 8.3 9 9-5.7.7-8.3 3.3-9 9-.7-5.7-3.3-8.3-9-9 5.7-.7 8.3-3.3 9-9Zm7-1v4m-2-2h4"/>',
    search:'<circle cx="10.5" cy="10.5" r="6"/><path d="m15 15 5 5"/>', arrow:'<path d="M5 12h14m-6-6 6 6-6 6"/>',
    shield:'<path d="m12 3 8 3v5c0 5-3.2 8.2-8 10-4.8-1.8-8-5-8-10V6l8-3Z"/><path d="m9 12 2 2 4-4"/>',
    plus:'<path d="M12 5v14M5 12h14"/>', clock:'<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>',
    mark:'<path d="M6 4h12v17l-6-4-6 4Z"/>', sync:'<path d="M20 7v5h-5M4 17v-5h5M5 9a7.5 7.5 0 0 1 13-3l2 2M4 16l2 2a7.5 7.5 0 0 0 13-3"/>', close:'<path d="m6 6 12 12M18 6 6 18"/>'
  };
  const nav = [["home","首页"],["chats","会话"],["events","事件"],["memory","记忆"],["ai","AI"]];
  const categories = {task:"待办", appointment:"日程", promise:"承诺", deadline:"截止", notice:"通知", project:"项目", note:"留档"};
  const types = {profile:"人物", preference:"偏好", event:"事件", promise:"承诺", state:"状态", inference:"推断", knowledge:"知识", project:"项目", saved:"主动保存", summary:"会话摘要"};
  const states = {open:"待处理",completed:"已完成",cancelled:"已取消",active:"有效",expired:"已过期",superseded:"已替代",disputed:"待核实"};
  const kinds = {message:"微信原文", event:"事件", memory:"记忆", personalMemory:"个人记忆", chat:"会话"};
  const cache = {route:"conversation", chat:"", eventChat:"", memoryChat:"", granted:[], catalog:[], request:0, day:new Date(), eventView:"timeline", query:"", ai:null, online:false};
  const pending = new Map();
  let serial = 0, activeDialog;
  const style = document.createElement("style"); style.textContent = CSS; document.head.append(style);
  function el(tag, cls, ...children) {
    const n = document.createElement(tag); if (cls) n.className = cls;
    for (const child of children.flat()) if (child !== null && child !== undefined && child !== false) n.append(child instanceof Node ? child : document.createTextNode(String(child)));
    return n;
  }
  function icon(key) {
    const n = document.createElementNS("http://www.w3.org/2000/svg", "svg"); n.setAttribute("viewBox","0 0 24 24"); n.setAttribute("aria-hidden","true"); n.innerHTML = icons[key] || icons.arrow; return n;
  }
  function button(text, action, cls = "button", glyph) {
    const n = el("button", cls, glyph && icon(glyph), text); n.type = "button";
    n.addEventListener("click", event => { event.preventDefault(); Promise.resolve().then(action).catch(report); }); return n;
  }
  function input(type, label, value = "") {
    const n = document.createElement(type === "textarea" ? "textarea" : "input"); if (type !== "textarea") n.type = type;
    n.placeholder = label; n.setAttribute("aria-label", label); n.value = value; if (type === "textarea") n.rows = 3; return n;
  }
  function select(options, value, label) {
    const n = el("select"); n.setAttribute("aria-label", label);
    for (const [key,title] of options) { const option = el("option", "", title); option.value = key; n.append(option); }
    n.value = value; return n;
  }
  function usable() { return window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.JGPT; }
  function send(method, requestId, params) { usable().postMessage({requestId, method, params}); }
  function api(method, params = {}, timeout = 15000) {
    return new Promise((resolve,reject) => {
      if (!usable()) { reject(new Error("未连接微信插件。请从微信内的 AI 助手入口打开。")); return; }
      const id = `ws-${Date.now().toString(36)}-${++serial}`;
      const timer = setTimeout(() => { pending.delete(id); try { send("cancel", id, {}); } catch (_) {} reject(new Error("请求超时，请重试")); }, timeout);
      pending.set(id, {resolve,reject,timer});
      try { send(method, id, params); } catch (_) { clearTimeout(timer); pending.delete(id); reject(new Error("微信连接暂不可用")); }
    });
  }
  window.sendMessage = function (raw) {
    let msg = raw; if (typeof raw === "string") { try { msg = JSON.parse(raw); } catch (_) { return; } }
    if (!msg) return;
    if (msg.type === "assistant_started") { if(activeTurn && activeTurn.id===msg.data.requestId) { conversationId=msg.data.conversationId; if(!activeTurn.started&&!activeTurn.regenerate)historyOffset++; activeTurn.started=true; } return; }
    if (msg.type === "assistant_action") { if(activeTurn && activeTurn.id===msg.data.requestId){ activeTurn.actionMessage=msg.data.message; activeTurn.actionItem=msg.data.item?.ref?msg.data.item:null; if(activeTurn.actionMessage)notify(activeTurn.actionMessage); } return; }
    if (msg.type === "assistant_delta") { if (activeTurn && activeTurn.id===msg.data.requestId) { activeTurn.output.replaceChildren(markdown(msg.data.accumulated)); scrollChat(); } return; }
    if (msg.type !== "response") return;
    const delivery = pending.get(msg.requestId); if (!delivery) return;
    pending.delete(msg.requestId); clearTimeout(delivery.timer);
    if (msg.ok) delivery.resolve(msg.data || {}); else delivery.reject(new Error(msg.error && msg.error.message || "操作未完成"));
  };
  window.addEventListener("pagehide", () => { for (const p of pending.values()) { clearTimeout(p.timer); p.reject(new Error("页面已关闭")); } pending.clear(); });
  const sidebar = el("aside","sidebar"), content = el("main","workspace"), primaryNav = el("nav","nav"), toast = el("div","toast");
  primaryNav.setAttribute("aria-label","工作台导航"); toast.setAttribute("role","status"); toast.hidden = true;
  const routes = new Map(nav.map(([key,title]) => [key,button(title,() => go(key),"nav-item",key)]));
  for (const b of routes.values()) primaryNav.append(b);
  const privacyBtn = button("授权与隐私", showPrivacy, "sidebar-link", "shield");
  const indicator = el("span","indicator"), connection = el("span","connection-text","等待连接");
  sidebar.append(el("div","brand",el("span","brand-icon",icon("ai")),el("div","",el("strong","","微信 AI 助手"),el("small","","个人信息中心"))),
    el("p","sidebar-label","我的工作台"),primaryNav,el("div","sidebar-foot",privacyBtn,el("div","connection",indicator,connection)));
  const root=el("div","shell",sidebar,content,toast); root.id="jgpt-assistant-root"; document.body.append(root);
  let toastTimer;
  function notify(text) { if (!text) return; toast.textContent=text; toast.hidden=false; clearTimeout(toastTimer); toastTimer=setTimeout(() => { toast.hidden=true; },4200); }
  function report(error) { notify(error && error.message || String(error)); }
  function labelChat(id) { const chat = cache.granted.find(c=>c.id===id) || cache.catalog.find(c=>c.id===id); return chat ? chat.name : (id ? "微信会话" : "个人 · 无会话"); }
  const df = new Intl.DateTimeFormat("zh-CN",{month:"numeric",day:"numeric"});
  const tf = new Intl.DateTimeFormat("zh-CN",{month:"numeric",day:"numeric",hour:"2-digit",minute:"2-digit",hour12:false});
  function date(at, full=false) { return at > 0 ? (full ? tf : df).format(new Date(at*1000)) : "时间未确认"; }
  function dateInput(at) { if (!at) return ""; const d=new Date(at*1000); return `${d.getFullYear()}-${String(d.getMonth()+1).padStart(2,"0")}-${String(d.getDate()).padStart(2,"0")}`; }
  function nextDay(value) { const d=new Date(value+"T00:00:00"); d.setDate(d.getDate()+1); return d.getTime()/1000; }
  function timeValue(value) { return value ? Math.round(new Date(value + "T00:00:00").getTime()/1000) : 0; }
  function chip(text, mode="") { return el("span",`chip ${mode}`,text); }
  function textEmpty(title, description, action) { return el("div","empty",el("strong","",title),el("p","",description),action); }
  function pageLabel(kicker, title, summary, ...actions) {
    return el("header","page-header",el("div","",el("div","kicker",kicker),el("h1","",title),el("p","sub",summary)),el("div","header-actions",...actions));
  }
  function section(title, sub, body, action) { return el("section","panel",el("header","panel-header",el("div","",el("h2","",title),sub && el("p","muted",sub)),action),body); }
  function stack(items) { return el("div","stack",...items); }
  function scopeArgs(chat) { return chat ? {chatID:chat} : {}; }
  function searchForm(placeholder, value, action, title="搜索") {
    const field=input("search",placeholder,value); field.maxLength=300;
    const form=el("form","searchbar",icon("search"),field,button(title,()=>action(field.value.trim()),"button dark"));
    form.addEventListener("submit",e=>{e.preventDefault(); Promise.resolve(action(field.value.trim())).catch(report);});
    return form;
  }
  function evidenceRow(item) {
    const ref=item.ref; if(!ref)return el("p","wrap",item.text||"");
    return el("article","evidence-row",el("div","meta",chip(kinds[ref.kind]||"资料"), el("span","",item.name||labelChat(ref.chatID)), item.at>0 && el("time","",date(item.at,true)), item.inferred && chip("推断","violet")),
      el("p","wrap",item.text),ref.id && button(ref.kind==="message"?"查看原文":"查看详情",()=>openRef(ref),"link", "arrow"));
  }
  function eventRow(e) {
    return el("article","event-row",el("span","event-glyph",icon(e.category==="appointment"?"clock":"events")),
      el("div","row-body",button(e.title,()=>openRef({kind:"event",id:e.id,chatID:e.chatID}),"row-title"),
        el("div","meta",chip(categories[e.category]||"事件"),el("span","",labelChat(e.chatID)), e.confirmed===false?chip("待确认","warm"):states[e.status] && el("span","",states[e.status]))),
      el("span","event-date",e.dueAt?`${date(e.dueAt)} 截止`:(e.occurredAt?date(e.occurredAt):"未定日期")));
  }
  function memoryRow(item) { return el("article","memory-row",el("div","meta",chip(types[item.type]||"记忆",item.inferred?"violet":""),el("span","",labelChat(item.ref.chatID)),el("span","",states[item.status]||"")),
    button(item.text,()=>openRef(item.ref),"memory-text"),el("small","muted",item.sources && item.sources.length ? `${item.sources.length} 条原文引用` : "无原文引用")); }
  function grantedSelect(value, label) { return select([["", "全部已授权会话"], ...cache.granted.map(c=>[c.id,c.name])], value, label); }
  async function refreshCatalog() { const data=await api("workspace.catalog"); cache.granted=data.granted||[]; cache.catalog=data.chats||[]; cache.online=true; }
  function setConnection() { indicator.classList.toggle("online",cache.online); connection.textContent=cache.online?"微信本地 · 已连接":"微信本地 · 未连接"; }
  async function go(route) { if(activeTurn) { notify("请先停止当前回答"); return; } cache.route=route; closeDialog(); window.scrollTo(0,0); return render(); }
  async function render() {
    const revision=++cache.request;
    for (const [k,b] of routes) { if(k===cache.route) b.setAttribute("aria-current","page"); else b.removeAttribute("aria-current"); }
    content.replaceChildren(el("div","loading","正在读取本机资料…")); content.setAttribute("aria-busy","true");
    try {
      root.classList.toggle("conversation-mode",cache.route==="conversation");
      if (!cache.online && cache.route!=="conversation") { await refreshCatalog(); setConnection(); }
      const page=await ({conversation:renderConversation,home:renderHome,chats:renderChats,events:renderEvents,memory:renderMemory,ai:renderAI}[cache.route])();
      if (revision===cache.request) content.replaceChildren(page);
    } catch (e) {
      if (revision===cache.request) content.replaceChildren(pageLabel("微信 AI 助手","工作台暂不可用",e.message),textEmpty("没有加载聊天资料","本页面只读取微信插件提供的授权数据。",button("重新连接",render,"button dark","sync")));
    } finally { if(revision===cache.request) content.setAttribute("aria-busy","false"); }
  }
  async function renderHome() {
    const d = await api("workspace.home");
    const day = new Intl.DateTimeFormat("zh-CN",{month:"long",day:"numeric",weekday:"long"}).format(new Date());
    const threads=(d.chats||[]).filter(c=>c.count>0);
    const stats=el("div","stats",...[[d.todayCount,"今日已同步消息","chats"],[d.openCount,"待处理事项","events"],[d.upcomingCount,"即将到来","clock"]].map(([n,label,key])=>el("div","stat",icon(key),el("strong","",n),el("span","",label))));
    const hero=el("section","hero",el("div","hero-copy",el("p","hero-label","微信信息总览"),el("h2","","从聊天到行动"),el("p","", "查看今天聊了什么、还有哪些事需要推进。")),
      searchForm("搜索聊天、事件和记忆", "",q=>{cache.query=q; cache.ai=null; return go("ai");},"查找"));
    const summary=section("今日聊天摘要","按已授权会话统计，摘要为最近一条原文摘录",threads.length?stack(threads.map(c=>el("article","brief-row",el("div","avatar",icon(c.group?"chats":"ai")),
      el("div","row-body",button(c.name,()=>{cache.chat=c.id;return go("chats");},"row-title"),el("p","wrap",c.summary||"该条没有可显示文本")),chip(`${c.count} 条`)))):textEmpty("今天还没有同步消息",d.chats.length?"可以到会话页同步选中会话的最近 7 天。":"先在授权设置中选择有本地历史的会话。",button(d.chats.length?"打开会话":"管理授权",d.chats.length?()=>go("chats"):showPrivacy,"link","arrow")));
    const work=section("待处理事项",null,d.events.length?stack(d.events.map(eventRow)):textEmpty("暂无待处理事项","可以从会话原文整理事件，也可以手动新建。"),button("查看全部",()=>go("events"),"link"));
    const agenda=section("即将到来",null,d.upcoming.length?stack(d.upcoming.map(eventRow)):textEmpty("没有已排定的事项","未确认时间的事件保留在时间轴中。"));
    const memories=section("最近更新的记忆",null,d.memories.length?stack(d.memories.map(memoryRow)):textEmpty("暂无记忆","记忆来自已授权会话，可从原文手动保存。"),button("查看记忆",()=>go("memory"),"link"));
    const organize=section("从聊天整理事件","本机规则只给候选，由你决定是否保存。",cache.granted.length?button("查看待确认候选",()=>showCandidates(""),"button small","ai"):el("p","muted","授权至少一个会话后可使用。"));
    const sync=el("div","sync-line",icon("sync"),el("span","",d.lastMessageAt?`本机资料 · 最新已存消息 ${date(d.lastMessageAt,true)}`:"本机资料 · 暂无可用消息时间"),button("授权与隐私",showPrivacy,"link","shield"));
    return el("div","page",pageLabel(day,"首页","从授权的微信会话整理你的日常。",button("授权与隐私",showPrivacy,"button compact","shield")),hero,stats,
      el("div","dashboard",el("div","column",summary,work),el("div","column",agenda,memories,organize)),sync);
  }
  async function renderChats() {
    let current = cache.granted.find(c=>c.id===cache.chat);
    if (!current) current=cache.granted[0];
    const chooser=el("div","thread-list");
    for (const [title,group] of [["联系人",false],["群聊",true]]) {
      const chats=cache.granted.filter(c=>c.group===group);
      if (chats.length) chooser.append(el("h3","list-heading",title), ...chats.map(c=>button(c.name,()=>{cache.chat=c.id;return render();},`chat-choice ${current&&current.id===c.id?"selected":""}`,"chats")));
    }
    const wrapper=el("div","page",pageLabel("微信 · 授权范围","会话","按联系人和群聊查看原文、摘要与关联资料。",button("管理授权",showPrivacy,"button","shield")));
    if (!current) { wrapper.append(textEmpty("还没有已授权的会话","选择会话后，工作台只会读取这些会话的本地记录。",button("选择会话",showPrivacy,"button dark"))); return wrapper; }
    cache.chat=current.id;
    const d=await api("workspace.thread",{chatID:current.id});
    const messages=el("div","transcript",...d.messages.map(messageRow));
    const tools=el("div","toolbar");
    if(d.more) {
      let offset=d.nextOffset;
      const more=button("加载更早消息",async()=>{more.disabled=true;try{const data=await api("workspace.thread",{chatID:current.id,offset});messages.prepend(...data.messages.map(messageRow));offset=data.nextOffset;more.hidden=!data.more;}finally{more.disabled=false;}},"button small"); tools.append(more);
    }
    const results=el("div","search-results");
    const finder=searchForm("搜索当前会话", "",async q=>{if(!q) {results.replaceChildren();return;} results.replaceChildren(el("div","loading","正在本机检索…"));try{const r=await api("workspace.search",{chatID:current.id,query:q});results.replaceChildren(r.items.length?stack(r.items.map(evidenceRow)):textEmpty("未找到相关资料","可尝试关键词、日期或更具体的名称。"));}catch(e){results.replaceChildren(textEmpty("搜索失败",e.message));}});
    const sync=button("同步近 7 天",async()=>{ if(!window.confirm(`从微信读取「${current.name}」最近 7 天的记录，并保存到本机？`))return;sync.disabled=true;sync.textContent="正在本机同步…";try{const r=await api("workspace.sync",{chatID:current.id},120000);notify(r.complete?`同步返回：读取 ${r.fetched} 条，新增 ${r.inserted} 条`:`同步未完成，已新增 ${r.inserted} 条`);await render();}finally{sync.disabled=false;sync.textContent="同步近 7 天";}},"button small","sync");
    wrapper.append(el("div","thread-layout",section("已授权会话",`${cache.granted.length} 个已连接`,chooser),el("div","column",section(current.name,d.summary||"此会话没有可显示的已保存摘要。",el("div","thread-body",el("div","toolbar",sync,button("整理事件",()=>{cache.eventChat=current.id;return go("events");},"link")),finder,results,tools,messages)),
      section("关联资料",null,el("div","related",stack(d.events.map(eventRow)),stack(d.memories.map(memoryRow)),!d.events.length&&!d.memories.length&&textEmpty("暂无关联资料","可以从消息原文创建事件或记忆。"))))));
    return wrapper;
  }
  function messageRow(m) {
    return el("article",`message-row ${m.outgoing?"outgoing":""}`,el("div","meta",el("span","",m.outgoing?"我":"微信来信"),el("time","",date(m.at,true)),m.marked&&chip("重要","warm")),el("p","wrap",m.text),m.ref.id&&button("打开原文",()=>openRef(m.ref),"link","arrow"));
  }
  async function renderEvents() {
    const filters={status:cache.eventStatus||"",...scopeArgs(cache.eventChat)};
    if (cache.eventView==="tasks") filters.tasks=true;
    if (cache.eventView==="calendar") {
      const month=cache.day;
      filters.after=new Date(month.getFullYear(),month.getMonth(),1).getTime()/1000;
      filters.before=new Date(month.getFullYear(),month.getMonth()+1,1).getTime()/1000;
    }
    const res=await api("workspace.events",filters);
    const selectChat=grantedSelect(cache.eventChat,"事件会话"); selectChat.onchange=()=>{cache.eventChat=selectChat.value;render();};
    const status=select([["","全部状态"],["open","待处理"],["completed","已完成"],["cancelled","已取消"]],filters.status,"事件状态"); status.onchange=()=>{cache.eventStatus=status.value;render();};
    let records=res.items;
    const panelBody=el("div","column"), list=el("div","stack");
    const tabs=el("div","segments",...[["timeline","时间轴"],["calendar","日历"],["tasks","待办"]].map(([id,name])=>button(name,()=>{cache.eventView=id;return render();},`segment ${cache.eventView===id?"active":""}`)));
    const toolbar=el("div","toolbar view-toolbar",tabs,el("div","filters",selectChat,status));
    const create=button("新建事件",()=>eventForm({chatID:cache.eventChat}),"button dark","plus");
    const extract=button("从聊天整理",()=>showCandidates(cache.eventChat),"button","ai"); extract.disabled=!cache.granted.length;
    async function paint() {
      if(cache.eventView==="calendar") { list.replaceChildren(calendar(records)); return; }
      const visible=cache.eventView==="tasks"?records.filter(e=>e.category==="task"||e.category==="deadline"||e.category==="promise"):records;
      list.replaceChildren(visible.length?stack(visible.map(eventRow)):textEmpty("没有符合条件的事件","事件会在你确认后保存；日期不明确时可保留为空。"));
    }
    let more;
    if(res.more) {
      more=button("加载更多",async()=>{more.disabled=true;try{const next=await api("workspace.events",{...filters,offset:records.length});records=records.concat(next.items);more.hidden=!next.more;await paint();}finally{more.disabled=false;}},"button small");
    }
    await paint(); panelBody.append(list,more||el("span"));
    return el("div","page", pageLabel("计划与行动","事件","把聊天中提到的约定、截止日期和重要信息整理成可处理的事件。",extract,create),toolbar,section(cache.eventView==="calendar"?"按日期浏览":"事件列表",null,panelBody));
  }
  function calendar(records) {
    const y=cache.day.getFullYear(),m=cache.day.getMonth(),first=new Date(y,m,1),days=new Date(y,m+1,0).getDate();
    const change=direction=>{cache.day=new Date(y,m+direction,1);return render();};
    const dates=new Map();
    for(const item of records){for(const k of new Set([item.occurredAt,item.dueAt].filter(Boolean).map(dateInput))){if(!dates.has(k))dates.set(k,[]);dates.get(k).push(item);}}
    const active=el("div","calendar-events");
    const draw=day=>{const when=new Date(y,m,day).getTime()/1000, items=dates.get(dateInput(when))||[];active.replaceChildren(el("h3","",`${m+1} 月 ${day} 日`),items.length?stack(items.map(eventRow)):el("p","muted","当天没有已安排的事件"));};
    const grid=el("div","calendar-grid",...["一","二","三","四","五","六","日"].map(x=>el("span","weekday",x)));
    for(let i=0;i<(first.getDay()+6)%7;i++)grid.append(el("span","calendar-space"));
    for(let day=1;day<=days;day++){
      const count=(dates.get(dateInput(new Date(y,m,day).getTime()/1000))||[]).length;
      const b=button(String(day),()=>draw(day),`calendar-day ${count?"has-event":""}`); b.setAttribute("aria-label",`${m+1}月${day}日，${count} 条事件`);grid.append(b);
    }
    const now=new Date(); draw(now.getFullYear()===y&&now.getMonth()===m?now.getDate():1);
    return el("div","calendar",el("div","calendar-header",button("上个月",()=>change(-1),"button small"),el("strong","",`${y} 年 ${m+1} 月`),button("下个月",()=>change(1),"button small")),grid,active);
  }
  async function showCandidates(chatID) {
    showDialog("整理聊天事件",el("div","loading","正在从本机聊天筛选候选…"));
    const dlg=activeDialog;
    try {
      const d=await api("workspace.extract",scopeArgs(chatID)); if(activeDialog!==dlg) return;
      updateDialog(d.items.length?el("div","stack",el("p","muted","本机按常见表达筛选。日期、相关人和事实由你确认；候选不会自动保存。"),...d.items.map(e=>el("article","evidence-row",el("div","meta",chip(categories[e.category]),chip("待确认","warm"),labelChat(e.chatID)),el("p","wrap",e.detail),el("div","toolbar",button("查看原文",()=>openRef(e.references[0]),"link"),button("检查并保存",()=>eventForm(e),"button small"))))):textEmpty("没有找到新候选","本次只扫描每个所选会话的最近 35 条消息。也可以从任意原文手动新建事件。"));
    }catch(e){if(activeDialog===dlg)updateDialog(textEmpty("暂时无法筛选",e.message));}
  }
  function field(label, control) { return el("label","field",el("span","",label),control); }
  function formSubmit(text, action) {
    const b=el("button","button dark",text); b.type="submit";
    return [b, async event=>{event.preventDefault();b.disabled=true;try{await action();}catch(e){report(e);}finally{b.disabled=false;}}];
  }
  function eventForm(record) {
    const title=input("text","例如：和同事确认方案",record.title||"");title.required=true;title.maxLength=120;
    const note=input("textarea","补充描述",record.detail||"");note.maxLength=1400;
    const category=select(Object.entries(record.origin==="legacy"?{task:"待办"}:categories),record.category||"task","事件类型");
    const chat=select([["","个人事件 · 无会话"],...cache.granted.map(c=>[c.id,c.name])],record.chatID||"","关联会话");chat.disabled=!!record.id||!!(record.references&&record.references.length);
    const occurred=input("date","发生日期",dateInput(record.occurredAt)),due=input("date","截止日期",dateInput(record.dueAt));occurred.disabled=record.origin==="legacy";
    const status=select([["open","待处理"],["completed","已完成"],["cancelled","已取消"]],record.status||"open","状态");
    const people=input("text","用顿号分隔",(record.relatedPeople||[]).join("、"));people.maxLength=820;
    const [save,handler]=formSubmit(record.confirmed===false?"确认并保存":"保存事件",async()=>{
      await api("workspace.eventSave",{id:record.id||"",chatID:chat.value,...(record.references&&!record.id?{sourceID:record.references[0].id}:{}),fields:{title:title.value,detail:note.value,category:category.value,occurredAt:timeValue(occurred.value),dueAt:timeValue(due.value),status:status.value,relatedPeople:people.value.split(/[、,，]+/).map(s=>s.trim()).filter(Boolean)}});
      closeDialog();notify("事件已保存");await render();
    });
    const form=el("form","editor",field("事件名称",title),field("描述",note),el("div","form-grid",field("类型",category),field("状态",status),field("发生日期（可留空）",occurred),field("截止日期（可留空）",due)),field("关联会话",chat),record.origin!=="legacy"&&field("相关人（可留空）",people),save);
    form.addEventListener("submit",handler);showDialog(record.id?"编辑事件":"新建事件",form);
  }
  async function renderMemory() {
    const filters={...scopeArgs(cache.memoryChat),type:cache.memoryType||"",status:cache.memoryStatus||"",query:cache.memoryQuery||"",...(cache.memoryDate?{after:timeValue(cache.memoryDate),before:nextDay(cache.memoryDate)}:{})};
    const d=await api("workspace.memories",filters);
    const ch=grantedSelect(cache.memoryChat,"记忆会话"),type=select([["","全部类别"],...Object.entries(types)],filters.type,"记忆类别"),status=select([["","全部状态"],...["active","expired","superseded","disputed"].map(k=>[k,states[k]])],filters.status,"记忆状态"),day=input("date","记忆发生日期",cache.memoryDate||"");
    for(const [control,key] of [[ch,"memoryChat"],[type,"memoryType"],[status,"memoryStatus"],[day,"memoryDate"]])control.onchange=()=>{cache[key]=control.value;render();};
    const list=stack(d.items.map(memoryRow)); let offset=d.items.length;
    const more=button("加载更多",async()=>{more.disabled=true;try{const r=await api("workspace.memories",{...filters,offset});list.append(...r.items.map(memoryRow));offset+=r.items.length;more.hidden=!r.more;}finally{more.disabled=false;}},"button small");more.hidden=!d.more;
    const add=button("保存记忆",()=>memoryForm({ref:{kind:"memory",chatID:cache.memoryChat||cache.granted[0].id}}),"button dark","plus");add.disabled=!cache.granted.length;
    return el("div","page",pageLabel("可追溯的知识库","记忆","按会话、类别和发生时间看信息。AI 推断单独标识。",add),el("div","filters memory-filters",ch,type,status,day),searchForm("搜索记忆内容",filters.query,q=>{cache.memoryQuery=q;return render();}),
      section("长期记忆",null,d.items.length?el("div","column",list,more):textEmpty("没有符合条件的记忆",cache.granted.length?"调整筛选，或从消息原文保存。":"授权会话后可以查看已有的结构化记忆。")));
  }
  function memoryForm(record, source) {
    const ref=record.ref||{}, isEditing=!!ref.id;
    const ch=select(cache.granted.map(c=>[c.id,c.name]),ref.chatID||cache.granted[0].id,"记忆归属会话");ch.disabled=isEditing||!!source;
    const text=input("textarea","记忆内容",record.text||"");text.required=true;text.maxLength=800;
    const annotation=input("textarea","用户批注（可选）",record.annotation||"");annotation.maxLength=500;
    const type=select(Object.entries(types).filter(([key])=>record.inferred||key!=="inference"),record.type||"saved","归类");type.disabled=!!record.inferred;
    const at=input("date","记忆时间",dateInput(record.at));
    const review=select([["","保留当前状态"],["disputed","标为待核实"],...(record.status==="disputed"?[["active","恢复有效"]]:[])],"","处理冲突");
    const [save,handler]=formSubmit("保存记忆",async()=>{await api("workspace.memorySave",{chatID:ch.value,id:ref.id||"",text:text.value,annotation:annotation.value,type:type.value,occurredAt:timeValue(at.value),review:review.value,...(source?{sourceID:source}: {})});closeDialog();notify("记忆已保存");await render();});
    const form=el("form","editor",field("归属会话",ch),field("记忆内容",text),field("用户批注",annotation),el("div","form-grid",field("归类",type),field("发生日期（可留空）",at)),isEditing&&field("处理冲突",review),isEditing&&record.inferred&&el("p","muted","编辑会保留原有推断性质与来源。"),save);form.addEventListener("submit",handler);
    showDialog(isEditing?"编辑记忆":"保存记忆",form);
  }
  function renderAI() {
    const output=el("div","column");
    const selector=grantedSelect(cache.aiChat||"","AI 检索范围");
    selector.onchange=()=>{cache.aiChat=selector.value;cache.ai=null;draw();};
    const question=input("search","例如：有哪些尚未完成的约定？",cache.query);question.maxLength=300;
    question.addEventListener("input",()=>{cache.query=question.value;cache.ai=null;draw();});
    async function run() {
      if(!question.value.trim()){notify("请输入问题或关键词");return;}
      const query=question.value.trim(),chatID=selector.value, request={query,chatID};cache.query=query;cache.ai=request;
      output.replaceChildren(el("div","loading","正在检索本机的授权资料…"));
      try{const d=await api("workspace.prepare",{query,...scopeArgs(chatID)});if(cache.ai!==request)return;Object.assign(request,d);draw();}
      catch(e){if(cache.ai===request){request.error=e.message;draw();}}
    }
    const form=el("form","searchbar",icon("search"),question,button("检索资料",run,"button dark"));form.onsubmit=e=>{e.preventDefault();run().catch(report);};
    async function ask(state) {
      if(cache.ai!==state||!state.token)return;
      state.busy=true;draw();
      try{const d=await api("workspace.ask",{token:state.token},120000);if(cache.ai===state){state.answer=d.answer;state.used=d.items;}}
      catch(e){if(cache.ai===state)state.error=e.message;}
      finally{state.token=null;state.busy=false;if(cache.ai===state)draw();}
    }
    function draw() {
      const state=cache.ai;
      if(!state){output.replaceChildren(section("可以这样问",null,el("div","suggestions",...["我有哪些尚未完成的约定？","上个月的项目讨论","之前聊天里提到的网站"].map(q=>button(q,()=>{question.value=q;return run();},"button small","arrow")))));return;}
      output.replaceChildren();
      if(state.error)output.append(textEmpty("请求未完成",state.error));
      if(state.answer)output.append(section("AI 回答","仅基于当前预览发送的资料；引用可点击核查",el("div","answer",el("p","wrap",state.answer),stack((state.used||[]).map(evidenceRow)))));
      if(state.busy)output.append(el("div","loading","正在等待所配置模型的回答…"));
      if(state.items&&state.items.length)output.append(section("本机检索资料",state.token?`以下内容和问题会在确认后发送给 ${state.endpoint}。`:(state.message||"本次检索的本地资料"),el("div","column",el("p","muted",`问题：${state.query}`),stack(state.items.map(evidenceRow))),state.token&&!state.busy&&button("确认发送并回答",()=>ask(state),"button dark","ai")));
      else if(state.message)output.append(textEmpty("证据不足",state.message));
    }
    const page=el("div","page",pageLabel("检索与理解","问 AI","先在本机找可追溯的资料，再决定是否交给模型回答。"),el("div","ai-intro",el("span","brand-icon",icon("ai")),el("div","",el("h2","","你想找回什么信息？"),el("p","muted","搜索本身不上传聊天。回答不会自动写入事件、记忆或发送到微信。"))),el("div","toolbar ai-search",form,selector),output);
    draw();if(cache.query&&!cache.ai)run().catch(report);return page;
  }
  function closeDialog() {
    if (!activeDialog) return;
    const n=activeDialog; activeDialog=null;
    if(n.open&&typeof n.close==="function")n.close();
    n.remove(); root.removeAttribute("aria-hidden"); document.body.classList.remove("fallback-modal");
  }
  function showDialog(title,node) {
    closeDialog(); const dialog=el("dialog","dialog",el("header","dialog-head",el("h2","",title),button("关闭",closeDialog,"button small","close")),el("div","dialog-body",node));
    dialog.setAttribute("aria-label",title);document.body.append(dialog);activeDialog=dialog;
    dialog.addEventListener("cancel", e=>{e.preventDefault();closeDialog();});
    if(typeof dialog.showModal==="function") dialog.showModal();
    else {
      dialog.setAttribute("open", ""); dialog.setAttribute("role", "dialog"); dialog.setAttribute("aria-modal", "true");
      root.setAttribute("aria-hidden", "true"); document.body.classList.add("fallback-modal");
      dialog.querySelector("button").focus();
      dialog.addEventListener("keydown",e=>{if(e.key==="Escape")closeDialog();});
    }
  }
  function updateDialog(node) { if(activeDialog)activeDialog.querySelector(".dialog-body").replaceChildren(node); }
  async function showPrivacy() {
    if(activeTurn)return notify("请先停止当前回答");
    const settings=await api("chat.permissions");
    const external=input("checkbox","允许 AI 按需使用微信资料"); external.checked=!!(settings.externalChatIDs||[]).length;
    const chosen=new Set(cache.granted.map(c=>c.id));
    const body=el("div","column"), rows=el("div","stack"), picked=el("p","muted");
    const displayed=el("div","selected-scopes");
    const refreshChosen=()=>{picked.textContent=`已选 ${chosen.size} / 5 个会话`;displayed.replaceChildren(...[...chosen].map(id=>button(labelChat(id),()=>{chosen.delete(id);const row=[...rows.querySelectorAll("input")].find(x=>x.value===id);if(row)row.checked=false;refreshChosen();},"chip selected-chip","close")));};
    const help=el("p","muted","仅列出插件已有本地历史的会话。选择 AI 可以读取的会话。可以独立启用模型使用这些资料；关闭后普通聊天仍可使用。");
    const dlgTitle="授权与隐私";
    let generation=0;
    const load=async(query="",offset=0)=>{
      const revision=++generation;
      if(!offset)rows.replaceChildren(el("div","loading","正在读取会话目录…"));
      try{
        const d=await api("workspace.catalog",{query,offset});if(activeDialog!==dlg||revision!==generation)return;
        cache.catalog=[...new Map(cache.catalog.concat(d.chats).map(c=>[c.id,c])).values()];
        const mapped=d.chats.map(c=>{const box=input("checkbox",c.name);box.value=c.id;box.checked=chosen.has(c.id);box.onchange=()=>{if(box.checked&&chosen.size>=5){box.checked=false;notify("一次最多授权 5 个会话");return;}if(box.checked)chosen.add(c.id);else chosen.delete(c.id);refreshChosen();};return el("label","choice",box,el("strong","",c.name),chip(c.group?"群聊":"联系人"));});
        if(!offset)rows.replaceChildren();else rows.querySelector(".scope-more")?.remove();rows.append(...mapped);
        if(d.more)rows.append(button("查看更多会话",()=>load(query,offset+d.chats.length),"button small scope-more"));
        if(!offset&&!mapped.length)rows.append(textEmpty("没有匹配会话","如果插件还未存有历史，可以先回微信插件按会话导入。"));
        refreshChosen();
      }catch(e){if(activeDialog===dlg&&revision===generation)rows.replaceChildren(textEmpty("授权目录不可用",e.message));}
    };
    body.append(help,el("label","choice",external,el("div","",el("strong","","允许 AI 按需使用微信资料"),el("p","muted",settings.endpoint?`仅在已选会话和当前模型服务 ${settings.endpoint} 范围内生效，更换接口后需重新设置。`:"请先配置模型接口。"))),picked,displayed,searchForm("查找联系人或群聊", "",q=>load(q),"筛选"),rows,button("保存授权范围",async()=>{
      await api("history.setAuthorizedChats",{chatIDs:[...chosen],external:external.checked});await refreshCatalog();conversationId="";conversationMessages=[];historyOffset=0;historyMore=false;cache.ai=null;cache.query="";cache.chat="";cache.eventChat="";cache.memoryChat="";cache.aiChat="";closeDialog();setConnection();notify("授权范围已更新");await render();
    },"button dark","shield"));
    showDialog(dlgTitle,body);const dlg=activeDialog;refreshChosen();await load();
  }
  async function openRef(ref) {
    if(ref.kind==="personalMemory")return showPersonalMemories(ref.id);
    if(ref.kind==="chat"){cache.chat=ref.chatID;return go("chats");}
    const title=kinds[ref.kind]||"信息详情"; showDialog(title,el("div","loading","正在读取本机资料…"));
    const dlg=activeDialog;
    try {
      const d=await api("workspace.detail",{...ref});if(activeDialog!==dlg)return;
      const item=d.item, sourceLinks=(refs)=>el("div","toolbar",...(refs||[]).map((r,index)=>button(`${kinds[r.kind]||"来源"} ${index+1}`,()=>openRef(r),"button small","arrow")));
      if(ref.kind==="message"){
        const mark=button(item.marked?"取消重要标记":"标为重要",async()=>{await api("workspace.mark",{...ref,marked:!item.marked});await render();return openRef(ref);},"button","mark");
        updateDialog(el("div","column",el("div","meta",chip(labelChat(ref.chatID)),date(item.at,true),item.marked&&chip("重要","warm")),el("div","source-text wrap",item.text),
          el("div","toolbar",mark,button("创建事件",()=>eventForm({chatID:ref.chatID,references:[ref],detail:item.text,confirmed:false}),"button","events"),button("保存为记忆",()=>memoryForm({ref:{chatID:ref.chatID},text:item.text.slice(0,800)},ref.id),"button","memory"),button("查看会话",()=>{cache.chat=ref.chatID;return go("chats");},"link","arrow")),
          (item.analysis||item.suggestions?.length)&&section("插件已有分析", "本机缓存 · 与原消息关联 · 建议不会自动发送", el("div","column",item.analysis&&el("p","wrap",item.analysis),...(item.suggestions||[]).map(s=>el("p","source-text wrap",s))))));return;
      }
      if(ref.kind==="event"){
        const change=async status=>{await api("workspace.eventSave",{id:item.id,chatID:item.chatID||"",fields:{status}});await render();return openRef(ref);};
        const merge=!item.id.startsWith("legacy:")&&button("合并重复事件",()=>mergeEvent(item),"button");
        updateDialog(el("div","column",el("div","meta",chip(categories[item.category]||"事件"),chip(states[item.status]||""),el("span","",labelChat(item.chatID))),el("h3","detail-title",item.title),item.detail&&el("p","source-text wrap",item.detail),item.relatedPeople?.length&&el("p","muted wrap",`相关人：${item.relatedPeople.join("、")}`),el("p","muted",`发生：${date(item.occurredAt)} · 截止：${date(item.dueAt)}`),sourceLinks(item.references),item.autoChange&&el("div","toolbar",chip(item.autoSuggestion?"有待确认的变更":"自动完成"),item.autoSuggestion&&el("p","wrap",item.autoSuggestion.text),item.autoSuggestion&&button("检查变更",()=>eventForm({...item,status:item.autoSuggestion.kind==="cancelled"?"cancelled":item.status}),"button"),button("撤销自动变更",async()=>{await api("workspace.eventUndo",{id:item.id,chatID:item.chatID});await render();if(item.autoChange.created){closeDialog();notify("已撤销新增任务");return;}return openRef(ref);},"button")),
          el("div","toolbar",button(item.confirmed===false?"确认并编辑":"编辑",()=>eventForm(item),"button"),item.confirmed===false?null:item.status==="open"?button("标为完成",()=>change("completed"),"button dark"):button("恢复待处理",()=>change("open"),"button"),item.confirmed!==false&&item.status==="open"&&button("取消事件",()=>change("cancelled"),"button"),merge,button("删除事件",async()=>{if(!window.confirm("删除这个事件？引用的原始消息不会删除。"))return;await api("workspace.eventDelete",{id:item.id,chatID:item.chatID||""});closeDialog();notify("事件已删除");await render();},"button danger"))));return;
      }
      updateDialog(el("div","column",el("div","meta",chip(types[item.type]),chip(states[item.status]),item.inferred?chip("模型推断","violet"):chip("记忆记录"),labelChat(ref.chatID)),el("div","source-text wrap",item.text),item.annotation&&el("p","wrap",`批注：${item.annotation}`),
        el("p","muted",`${date(item.at,true)}${item.inferred?" · 不作为事实使用":""}${item.sources?.length?"":" · 无可跳转原文"}`),sourceLinks(item.sources),el("div","toolbar",button("编辑记忆",()=>memoryForm(item),"button"),button("删除记忆",async()=>{if(!window.confirm("删除这条记忆？关联聊天和事件会保留。"))return;await api("workspace.memoryDelete",ref);closeDialog();notify("记忆已删除");await render();},"button danger"))));
    }catch(e){if(activeDialog===dlg)updateDialog(textEmpty("资料暂不可查看",e.message));}
  }
  async function mergeEvent(item) {
    const options=[];
    for(let offset=0; ; ) {
      const d=await api("workspace.events",{offset}); options.push(...d.items.filter(e=>e.id!==item.id&&!e.id.startsWith("legacy:")));
      if(!d.more||!d.items.length)break; offset+=d.items.length;
    }
    if(!options.length){notify("没有其他可合并的事件");return;}
    const target=select(options.map(e=>[e.id,e.title]),options[0].id,"合并到哪条事件");
    const [save,handler]=formSubmit("确认合并",async()=>{await api("workspace.eventMerge",{id:target.value,otherID:item.id});closeDialog();notify("事件已合并，保留双方引用");await render();});
    const form=el("form","editor",el("p","muted","保留目标条目的标题、日期与状态，把这条事件的描述和引用并入目标。"),field("保留的事件",target),save);form.addEventListener("submit",handler);showDialog("合并重复事件",form);
  }
  let activeTurn=null, conversationId="", conversationMessages=[], historyOffset=0, historyMore=false, threadNode, composer, actionButton;
  function scrollChat(){ if(threadNode) threadNode.scrollTop=threadNode.scrollHeight; }
  function markdown(text){
    const body=el("div","markdown"); let code=null, table=null, list=null, quote=null;
    const inline=value=>String(value).split(/(\*\*[^*]+\*\*|`[^`]+`|\*[^*]+\*|~~[^~]+~~)/g).map(t=>t.startsWith("**")&&t.endsWith("**")?el("strong","",t.slice(2,-2)):t.startsWith("`")&&t.endsWith("`")?el("code","",t.slice(1,-1)):t.startsWith("~~")&&t.endsWith("~~")?el("del","",t.slice(2,-2)):t.startsWith("*")&&t.endsWith("*")?el("em","",t.slice(1,-1)):t);
    for(const line of String(text||"").split("\n")){
      if(/^\s*```/.test(line)){if(code!==null){body.append(el("pre","",el("code","",code.join("\n"))));code=null;}else code=[];list=table=quote=null;continue;}
      if(code!==null){code.push(line);continue;}
      if(/^\s*\|.*\|\s*$/.test(line)){if(/^\s*\|[ :|-]+\|\s*$/.test(line))continue;if(!table){table=el("table");body.append(el("div","table-scroll",table));}table.append(el("tr","",...line.trim().slice(1,-1).split("|").map(v=>el(table.children.length?"td":"th","",...inline(v.trim())))));list=quote=null;continue;}table=null;
      const heading=line.match(/^(#{1,6})\s+(.+)/), item=line.match(/^\s*(?:([-+*])|(\d+)\.)\s+(.+)/), quoted=line.match(/^>\s?(.*)/);
      if(item){const tag=item[2]?"ol":"ul";if(!list||list.tagName.toLowerCase()!==tag){list=el(tag);if(item[2])list.start=Number(item[2]);body.append(list);}list.append(el("li","",...inline(item[3])));quote=null;continue;}list=null;
      if(quoted){if(!quote){quote=el("blockquote");body.append(quote);}quote.append(el("p","",...inline(quoted[1])));continue;}quote=null;
      if(!line.trim())continue;
      if(/^\s*(?:---+|\*\*\*+)\s*$/.test(line)){body.append(el("hr"));continue;}
      body.append(el(heading?`h${heading[1].length}`:"p","",...inline(heading?heading[2]:line)));
    }if(code!==null)body.append(el("pre","",el("code","",code.join("\n"))));return body;
  }
  function chatBubble(m, retry){
    const answer= m.role!=="user", row=el("article",answer?"assistant-turn":"user-turn",answer?markdown(m.content):el("div","user-bubble wrap",m.content));
    if(answer){const ops=el("div","turn-actions",button("复制",async()=>{if(navigator.clipboard?.writeText)await navigator.clipboard.writeText(m.content);else{const field=el("textarea");field.value=m.content;document.body.append(field);field.select();if(!document.execCommand("copy"))notify("请长按选择文本复制");field.remove();}},"link"));if(retry)ops.append(button("重新生成",()=>submitTurn(retry,true),"link"));row.append(ops);}
    const refs=m.items||m.references||[];if(answer&&refs.length)row.append(button(`查看来源（${refs.length}）`,()=>showDialog("信息来源",stack(refs.map(evidenceRow))),"link source-toggle"));return row;
  }
  function redrawThread(){if(!threadNode)return;threadNode.replaceChildren();if(historyMore&&conversationId)threadNode.append(button("查看更早的消息",async()=>{if(activeTurn)return notify("请先停止当前回答");const oldHeight=threadNode.scrollHeight,oldTop=threadNode.scrollTop, id=conversationId;const d=await api("chat.get",{conversationId,offset:historyOffset});if(id!==conversationId||activeTurn)return;historyOffset=d.conversation.nextOffset||0;historyMore=!!d.conversation.truncated;conversationMessages=(d.conversation.messages||[]).map(toChatMessage).concat(conversationMessages);redrawThread();threadNode.scrollTop=oldTop+threadNode.scrollHeight-oldHeight;},"link"));if(!conversationMessages.length)threadNode.append(el("div","welcome",el("h2","","今天想聊些什么？")));else threadNode.append(...conversationMessages.map((m,i)=>chatBubble(m,i===conversationMessages.length-1&&m.role==="assistant"&&m.remote?conversationMessages.slice(0,i).reverse().find(x=>x.role==="user")?.content:null)));scrollChat();}
  function toChatMessage(m){return {...m,remote:m.role==="assistant"&&Array.isArray(m.contextChatIDs)&&!m.content.startsWith("（旧资料")};}
  async function chatHistory(){
    if(activeTurn)return notify("请先停止当前回答");const result=await api("chat.list"), search=input("search","搜索历史对话"), list=el("div","history-list");
    const paint=()=>{list.replaceChildren(...result.conversations.filter(x=>x.title.includes(search.value)).map(c=>el("div","history-row",button(c.title,async()=>{if(activeTurn)return notify("请先停止当前回答");const d=await api("chat.get",{conversationId:c.conversationId});conversationId=c.conversationId;conversationMessages=(d.conversation.messages||[]).map(toChatMessage);historyOffset=d.conversation.nextOffset||conversationMessages.length;historyMore=!!d.conversation.truncated;closeDialog();await go("conversation");},"history-title"),el("small","",date(c.updatedAt)),button("重命名",async()=>{const title=window.prompt("对话标题",c.title);if(title?.trim()){await api("chat.rename",{conversationId:c.conversationId,title:title.trim()});await chatHistory();}},"link"),button("删除",async()=>{if(!window.confirm("删除这段助手对话？"))return;await api("chat.delete",{conversationId:c.conversationId});if(conversationId===c.conversationId){conversationId="";conversationMessages=[];historyOffset=0;historyMore=false;redrawThread();}await chatHistory();},"link"))));};search.oninput=paint;paint();showDialog("历史对话",el("div","column",button("新建对话",newConversation,"button","plus"),search,list,button("设置",showSettings,"button")));
  }
  function newConversation(){if(activeTurn)return notify("请先停止当前回答");conversationId="";conversationMessages=[];historyOffset=0;historyMore=false;closeDialog();return go("conversation");}
  async function showPersonalMemories(focusId){
    const data=await api("chat.personalMemories"); const rows=(data.items||[]).filter(m=>!focusId||m.id===focusId).map(m=>el("article","evidence-row",el("p","wrap",m.text),el("small","muted",date(m.updatedAt,true)),m.revisions?.length&&el("details","",el("summary","muted","历史变更"),...m.revisions.map(r=>el("p","wrap",`${date(r.updatedAt,true)}：${r.text}`))),m.sourceConversation&&button("查看来源对话",async()=>{if(activeTurn)return notify("请先停止当前回答");const d=await api("chat.get",{conversationId:m.sourceConversation});conversationId=m.sourceConversation;conversationMessages=(d.conversation.messages||[]).map(toChatMessage);historyOffset=d.conversation.nextOffset||conversationMessages.length;historyMore=!!d.conversation.truncated;closeDialog();await go("conversation");},"link"),button("删除",async()=>{if(!window.confirm("删除这条个人记忆？"))return;await api("chat.memoryDelete",{id:m.id});await showPersonalMemories();},"link")));
    showDialog("个人记忆",el("div","column",el("p","muted","与助手对话时主动保存的信息；无需关联微信联系人。"),rows.length?stack(rows):textEmpty("暂无记忆","可以直接告诉助手要记住什么。"),focusId&&button("查看全部",()=>showPersonalMemories(),"button")));
  }
  function showSettings(){showDialog("设置",el("div","column",button("微信联动",async()=>{await refreshCatalog();await showPrivacy();},"button"),button("个人记忆",()=>showPersonalMemories(),"button"),button("微信记忆管理",()=>go("memory"),"button"),button("聊天记录管理",()=>go("chats"),"button"),button("任务管理",()=>go("events"),"button"),el("p","muted","模型接口在微信插件原生设置中配置。微信联动在此设置后持续生效。")));}
  function stopTurn(){if(!activeTurn)return; const turn=activeTurn;activeTurn=null;try{send("cancel",turn.id,{});}catch(_){}const delivery=pending.get(turn.id);if(delivery){clearTimeout(delivery.timer);pending.delete(turn.id);delivery.reject(new Error("已停止生成"));}actionButton.textContent="↑";turn.output.textContent+="\n（已停止）"+(turn.actionMessage?"\n"+turn.actionMessage:"");if(turn.actionItem)turn.output.parentNode.append(evidenceRow(turn.actionItem));}
  async function submitTurn(value, regenerate=false, reuseBubble=false){
    const q=String(value||"").trim();if(!q||activeTurn)return;
    if(!regenerate&&!reuseBubble){conversationMessages.push({role:"user",content:q});composer.value="";redrawThread();}
    const output=el("div","stream-output","正在回答…"), row=el("article","assistant-turn",output);threadNode.append(row);scrollChat();
    const id=`ws-${Date.now().toString(36)}-${++serial}`, turn={id,output,regenerate};activeTurn=turn;actionButton.textContent="■";
    try{
      const response=await new Promise((resolve,reject)=>{if(!usable())return reject(new Error("未连接微信插件")); const timer=setTimeout(()=>{pending.delete(id);send("cancel",id,{});reject(new Error("请求超时"));},240000);pending.set(id,{resolve,reject,timer});send(regenerate?"chat.regenerate":"chat.send",id,{conversationId,message:q});});
      if(activeTurn===turn){conversationId=response.conversationId;conversationMessages.push({role:"assistant",content:response.answer,items:response.items||[],remote:true});historyOffset++;redrawThread();}
    }catch(e){if(activeTurn===turn){output.textContent=e.message+(turn.actionMessage?"\n"+turn.actionMessage:"");if(turn.actionItem)row.append(evidenceRow(turn.actionItem));row.append(button("重试",()=>{row.remove();submitTurn(q,regenerate||!!turn.started,true);},"link"));}}
    finally{if(activeTurn===turn){activeTurn=null;actionButton.textContent="↑";}}
  }
  function renderConversation(){
    threadNode=el("div","conversation-thread");composer=input("textarea","给 AI 助手发消息");composer.rows=1;composer.maxLength=8000;
    composer.oninput=()=>{composer.style.height="auto";composer.style.height=Math.min(composer.scrollHeight,150)+"px";};
    actionButton=button("↑",()=>activeTurn?stopTurn():submitTurn(composer.value),"send-round");actionButton.setAttribute("aria-label","发送或停止");
    const historyButton=button("☰",chatHistory,"plain-icon");historyButton.setAttribute("aria-label","历史对话");const header=el("header","conversation-header",historyButton,el("strong","","AI 助手"),button("新建",newConversation,"plain-icon"));
    const form=el("form","composer",composer,actionButton);form.onsubmit=e=>{e.preventDefault();submitTurn(composer.value);};composer.onkeydown=e=>{if(e.key==="Enter"&&!e.shiftKey&&!e.isComposing){e.preventDefault();submitTurn(composer.value);}};
    redrawThread();return el("div","conversation-shell",header,threadNode,el("div","composer-wrap",form,el("p","composer-note","AI 可能出错，请核实重要信息。")));
  }
  // 高级管理页通过返回聊天进入，不再显示五模块主导航。
  primaryNav.replaceChildren(button("返回 AI 助手",()=>go("conversation"),"nav-item","arrow"));
  window.__jgptAssistantState="ready"; window.__jgptAssistantVersion=VERSION;
  if(usable())send("h5_ready",`ready-${Date.now().toString(36)}`,{});
  render();
})();
