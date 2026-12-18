'use strict';
const $ = id => document.getElementById(id);
const paths = {
  edit:'M12 4H5a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-7 M10 14l1-4 8-8 3 3-8 8Z',
  time:'M3 11a9 9 0 1 1 2 7 M3 4v7h6 M12 7v6l4 2',
  send:'M3 9 21 3l-6 18-4-8Z M11 13 21 3', refresh:'M20 10a8 8 0 1 0 0 5 M20 4v6h-6',
  box:'M12 2 3 7v10l9 5 9-5V7Z M3 7l9 5 9-5M12 12v10M8 5l9 5',
  bell:'M5 10a7 7 0 0 1 14 0v4l2 3H3l2-3Z M10 20q2 3 4 0',
  plus:'M12 5v14M5 12h14', back:'M15 5l-7 7 7 7', more:'M5 12h.5M12 12h.5M19 12h.5',
  sun:'M7 12a5 5 0 1 1 10 0 5 5 0 1 1-10 0 M12 1v2m0 18v2M1 12h2m18 0h2M4 4l2 2m12 12 2 2M4 20l2-2M18 6l2-2',
  shield:'M12 2 3 6v5q0 7 9 11 9-4 9-11V6Z M8 12l3 3 5-6',
  lock:'M5 10h14v11H5ZM8 10V7a4 4 0 1 1 8 0v3M12 15v2'
};
function icon(i) {
  return '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="1.8"><path d="'+paths[i]+'"/></svg>';
}
document.querySelectorAll('[data-i]').forEach(i => i.innerHTML=icon(i.dataset.i));
$('waves').innerHTML='<svg viewBox="0 0 300 210" preserveAspectRatio="none"><defs><linearGradient id="g"><stop stop-color="#b08bff"/><stop offset=".55" stop-color="#ff75a9"/><stop offset="1" stop-color="#ffb181"/></linearGradient></defs><g fill="none" stroke="url(#g)" opacity=".48" stroke-width=".65">'+Array.from({length:28},(_,i)=>'<path d="M-10 '+(80+i*2.8)+' C80 '+(30+i*5)+' 179 '+(202-i*6)+' 315 '+(74+i*2.6)+'"/>').join('')+'</g></svg>';
const token=location.hash.slice(1)||sessionStorage.soundone;
if (token) sessionStorage.soundone=token;
window.history.replaceState(null,'','/');
let live, draft, base, busy=false, archive=false, selected, accepted;
const localKey='soundone.editor.1';
const clone=x=>JSON.parse(JSON.stringify(x));
function el(tag,text,cls) {
  const n=document.createElement(tag);
  n.textContent=text;
  if(cls)n.className=cls;
  return n;
}
function btn(text,action,cls='sub') {
  const b=el('button',text,cls);
  b.onclick=action;
  return b;
}
function notice(msg='') {
  $('notice').hidden=!msg;
  $('notice').textContent=msg;
}
async function request(path,data={}) {
  const response=await fetch('/'+path,{method:'POST',headers:{'Content-Type':'application/json','Authorization':'Bearer '+token},body:JSON.stringify(data)});
  if(response.status===403)throw Error('本次连接已失效，请重新打开管理后台启动器。');
  const result=await response.json();
  if(!response.ok)throw Error(result.error||'请求失败，请重试');
  return result;
}
function change() {
  return live && JSON.stringify(live.news)!==JSON.stringify(draft);
}
function update() {
  const dirty=change();
  const conflict=dirty&&base!==live.hash;
  $('save').textContent=conflict?'线上已更新':dirty?'草稿已保存':'与线上一致';
  $('save').classList.toggle('dirty',!!dirty);
  $('publish').disabled=busy||!dirty||conflict;
  $('reset').disabled=!dirty||busy;
  $('count').textContent=draft.announcements.length;
  $('add').disabled=draft.announcements.length>=30;
  preview(draft);
}
function save() {
  localStorage.setItem(localKey,JSON.stringify({base,draft}));
  if(!change()){base=live.hash;localStorage.removeItem(localKey);}
  update();
}
function preview(news) {
  $('pv').textContent='版本 '+(news.version||'—');
  $('pb').textContent='SoundOne '+news.version+' ('+(news.build||'—')+')';
  $('pn').textContent=news.notes;
  $('pa').replaceChildren();
  for(const item of news.announcements) {
    const a=el('article','');
    a.append(el('strong',item.title||'公告标题'),el('p',item.body||'公告内容'));
    $('pa').append(a);
  }
  if(!news.announcements.length)$('pa').append(el('article','暂无公告'));
}
function render() {
  for(const k of ['version','build','notes']) {
    $(k).value=draft[k]||'';
    $(k).oninput=()=>{draft[k]=k==='build'?Number($(k).value):$(k).value; save()};
  }
  const list=draft.announcements;
  $('items').replaceChildren();
  if(!list.length) {
    const empty=btn('暂无公告，点击创建第一条',add,'empty');
    empty.insertAdjacentHTML('afterbegin','<i>'+icon('bell')+'</i>');
    $('items').append(empty);
  }
  list.forEach((item,i)=>{
    const entry=el('section','','entry');
    const bar=el('div','','row'), tools=el('div','','actions');
    bar.append(el('strong','公告 '+(i+1)),tools);
    for(const [text,offset] of [['上移',-1],['下移',1]]) {
      const j=i+offset;
      if(list[j])tools.append(btn(text,()=>{[list[i],list[j]]=[list[j],list[i]]; render(); save()}));
    }
    tools.append(btn('删除',()=>confirmAction('删除这条公告？',item.title||'未命名公告','删除',()=>{
      list.splice(i,1);render();save();
    })));
    entry.append(bar);
    for(const [k,title] of [['title','标题'],['body','正文']]){
      const label=el('label',title);
      const field=document.createElement(k==='title'?'input':'textarea');
      field.value=item[k];
      field.placeholder=k==='title'?'填写公告标题':'填写公告正文';
      field.oninput=()=>{item[k]=field.value;save()};
      label.append(field);
      entry.append(label);
    }
    $('items').append(entry);
  });
  update();
}
function add(){
  if(draft.announcements.length>=30)return;
  draft.announcements.unshift({id:crypto.randomUUID(),title:'',body:''});
  render();save();$('items').querySelector('input').focus();
}
function confirmAction(title,detail,action,fn,check=false){
  $('prompt').textContent=title;
  $('detail').textContent=detail;
  $('confirmText').hidden=!check;
  $('confirmText').value='';
  $('ok').textContent=action;
  $('ok').disabled=check;
  $('confirmText').oninput=()=>{$('ok').disabled=$('confirmText').value.trim()!=='发布'};
  accepted=fn;
  $('dialog').showModal();
}
$('ok').onclick=()=>{$('dialog').close();accepted()};
$('cancel').onclick=()=>$('dialog').close();
function tab(show) {
  archive=show;
  $('editor').classList.toggle('active',!show);
  $('history').classList.toggle('active',show);
  $('archive').hidden=!show;
  $('form').hidden=show;
  $('publish').hidden=show;
  $('title').textContent=show?'发布历史':'公告与版本';
  if(!live)return;
  if(show){preview(live.news);records()} else render();
}
function records() {
  $('records').replaceChildren();
  function record(name,info,action) {
    const r=el('div','','record'),copy=el('div','');
    copy.append(el('strong',name),el('p',info));
    r.append(copy,action);
    $('records').append(r);
  }
  record('当前 · '+live.news.version,'已验证签名',btn('预览',()=>{notice();$('restore')?.remove();preview(live.news)},'link'));
  for(const name of live.history){
    const stamp=name.replace(/^(....)(..)(..)T(..)(..)(..).*/,'$1-$2-$3T$4:$5:$6Z');
    record(new Date(stamp).toLocaleString('zh-CN'),'备份',btn('查看备份',()=>run(async()=>{
      selected=await request('history',{name});
      preview(selected.news);
      notice(selected.revision?'历史签名已验证':'早期备份未签名，请核对预览后再使用。');
      const prior=$('restore');if(prior)prior.remove();
      const button=btn('将此备份恢复为草稿',()=>confirmAction('覆盖本地草稿？','不会改动线上版本。','恢复草稿',()=>{
        draft=clone(selected.news);base=live.hash;tab(false);save();notice('已恢复到编辑区，请检查版本和公告。');
      }),'link');
      button.id='restore';
      $('records').prepend(button);
    }),'link'));
  }
}
async function run(fn) {
  if(busy)return;
  busy=true;notice();
  for(const id of ['fields','refresh','publish','editor','history'])$(id).disabled=true;
  $('archive').inert=true;
  $('status').classList.remove('online');$('status').textContent='正在同步…';
  try{
    await fn();
    $('status').textContent='SSH 已验证';
    $('status').classList.add('online');
  }catch(e){notice(e.message);$('status').textContent='请检查连接'}
  finally{
    busy=false;
    for(const id of ['refresh','editor','history'])$(id).disabled=false;
    $('archive').inert=false;
    $('fields').disabled=!live;
    if(live){
      $('meta').textContent='线上 v'+live.news.version+' · '+new Date(live.revision*1000).toLocaleString('zh-CN');
      if(!archive)update();
    }
  }
}
function refresh(){
  run(async()=>{
    live=await request('state');
    const saved=JSON.parse(localStorage.getItem(localKey)||'null');
    draft=saved?.draft||clone(live.news);base=saved?.base||live.hash;
    if(saved&&base!==live.hash&&change())notice('线上版本已更新。请复制需要保留的草稿内容，撤销本地更改后再编辑。');
    tab(archive);
  });
}
$('editor').onclick=()=>{notice();tab(false)};
$('history').onclick=()=>{notice();tab(true)};
$('refresh').onclick=refresh;
$('add').onclick=add;
$('reset').onclick=()=>confirmAction('撤销本地更改？','将重新载入当前线上版本。','撤销更改',()=>{
  draft=clone(live.news);base=live.hash;render();save();notice();
});
$('theme').onclick=()=>{
  const light=$('phone').classList.toggle('light');
  $('theme').textContent=light?'切换深色':'切换浅色';
};
$('publish').onclick=()=>{
  if(!draft.version.trim()||!Number.isSafeInteger(draft.build)||draft.build<1||draft.announcements.some(a=>!a.title.trim()||!a.body.trim())){
    notice('请填写有效的版本号、正整数构建号和完整的公告。');return;
  }
  const submission=clone(draft);
  confirmAction('确认发布到 soundone.cn？',
    '版本 '+draft.version+' ('+draft.build+') · '+draft.announcements.length+' 条公告\n'+draft.notes+
    draft.announcements.map(a=>'\n\n'+a.title+'\n'+a.body).join('')+'\n\n发布后，用户下次获取公告时可以看到这些内容。',
    '签名并发布',()=>run(async()=>{
      const state=await request('publish',{news:submission,hash:base,confirm:'发布'});
      live={...state,history:live.history};
      base=state.hash;draft=clone(state.news);localStorage.removeItem(localKey);render();
      notice('已签名发布。缓存更新最长约 5 分钟。');
      live=await request('state');
    }),true);
};
if(token)refresh();else{notice('请使用这台 Mac 上的管理后台启动器进入。');$('status').textContent='未授权';$('meta').textContent='仅限本机访问'}
