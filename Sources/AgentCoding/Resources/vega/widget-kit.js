// Shared by the native web view and React. Treat every panel as data:
// no HTML insertion, executable strings, network fetches or file access.
// Colours and shapes are ModCharts.swift's (ModStyle) and chat.css's.
const styles = `
:host{display:block;min-width:0}
*{box-sizing:border-box}
main{font:13px/1.5 -apple-system,BlinkMacSystemFont,"SF Pro Text",Inter,"Segoe UI",sans-serif;-webkit-font-smoothing:antialiased;--accent:#5866fe;--line:rgba(0,0,0,.07);--edge:rgba(0,0,0,.12);--fill:rgba(0,0,0,.045);--hover:rgba(0,0,0,.075);--raised:#fff;--muted:rgba(0,0,0,.52);color:rgba(0,0,0,.85);display:grid;grid-template-columns:minmax(0,1fr);gap:16px;overflow-wrap:anywhere}
main.dark{color-scheme:dark;color:rgba(255,255,255,.87);--accent:#8e9aff;--line:rgba(255,255,255,.075);--edge:rgba(255,255,255,.13);--fill:rgba(255,255,255,.06);--hover:rgba(255,255,255,.1);--raised:rgba(255,255,255,.14);--muted:rgba(255,255,255,.55)}
[hidden]{display:none!important}
section{min-width:0}.box{display:flex;gap:14px;flex-direction:column;padding:14px;border-radius:12px;background:var(--fill)}
.row{flex-direction:row;flex-wrap:wrap;align-items:flex-end}.row>section{flex:1 1 140px}
small,label{display:block;color:var(--muted);font-size:12px;font-weight:500;margin:0 0 6px}
button,select,input{font:inherit;border:0;border-radius:8px;background:var(--fill);color:inherit;padding:7px 11px;max-width:100%;transition:background .12s,box-shadow .12s}
button{font-weight:500}button,select{cursor:pointer}input,select{width:100%}option{color:CanvasText;background:Canvas}
.box input,.box select{background-color:var(--raised);box-shadow:inset 0 0 0 1px var(--line)}
select{appearance:none;-webkit-appearance:none;padding-right:28px;background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='10' height='6' fill='none' stroke='%238a8f9c' stroke-width='1.6' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M1 1l4 4 4-4'/%3E%3C/svg%3E");background-repeat:no-repeat;background-position:right 11px center}
button:hover{background:var(--hover)}
input:focus,button:focus-visible,select:focus-visible{outline:none;box-shadow:0 0 0 2px var(--accent)!important}
.tabs{display:flex;flex-wrap:wrap;gap:2px;border-radius:9px;padding:2px;background:var(--fill);width:fit-content}
.tabs button{background:none;padding:4px 13px;border-radius:7px;font-size:12.5px;color:var(--muted)}
.tabs button:hover{color:inherit}
.tabs button[aria-pressed=true]{color:inherit;background:var(--raised);box-shadow:0 .5px 2px rgba(0,0,0,.14)}
.link{color:var(--accent);padding:0;background:none}.link:hover{background:none;text-decoration:underline;text-underline-offset:3px}
pre,code,.mono{font:12px/1.6 ui-monospace,"SF Mono",Menlo,Consolas,monospace}
pre{margin:0;overflow:auto;padding:12px 0;background:var(--fill);border-radius:10px}pre>div,pre.code{padding-inline:14px}
code{padding:1.5px 5px;background:var(--fill);border-radius:5px}
.plus{color:#0b7a4b;background:rgba(0,184,120,.11)}.minus{color:#c2323a;background:rgba(236,70,71,.1)}
.dark .plus{color:#6fdcae}.dark .minus{color:#ff9b9b}
.heading,h3{font-size:15px;font-weight:600;letter-spacing:-.15px;margin:0 0 3px}.muted{color:var(--muted)}.italic{font-style:italic}.bold{font-weight:600}
.scroller{overflow:auto;max-height:520px}
table{border-collapse:separate;border-spacing:0;width:100%;font-variant-numeric:tabular-nums}
th{font-size:12px;text-align:left;font-weight:500;color:var(--muted);white-space:nowrap}
.list th,.list td{padding:8px 12px 8px 0;border-bottom:1px solid var(--line);text-align:left}
.list th+*,.list td,.list .num{text-align:right}.list tr>:last-child{padding-right:2px}
.list tbody tr:last-child>*{border-bottom:0}.list tbody tr:hover>*{background:var(--fill)}
.list tbody tr>:first-child{border-radius:6px 0 0 6px}.list tbody tr>:last-child{border-radius:0 6px 6px 0}
.list.text th,.list.text td{text-align:left}.list.text .num{text-align:right}
.list td button{background:none;border-radius:0;padding:0;width:auto;font-weight:500}
.list td button[aria-pressed=true]{color:var(--accent)}
.grid{border-spacing:3px}.grid th{padding:4px 10px 4px 3px}.grid thead th{text-align:center;padding:4px 6px}
.grid td{padding:0;border-radius:7px}
.grid td button{width:100%;min-width:34px;padding:7px 8px;border-radius:7px;background:none;color:inherit;font-weight:500}
.grid td button:hover{box-shadow:inset 0 0 0 1.5px var(--edge)}
.grid td button[aria-pressed=true]{box-shadow:0 0 0 2px var(--accent)}
.foot{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-top:10px;color:var(--muted);font-size:12px;font-variant-numeric:tabular-nums}
.ramp{display:flex;align-items:center;gap:7px;margin-left:auto;white-space:nowrap}.ramp i{width:84px;height:6px;border-radius:3px}
output{display:block;color:var(--muted);font-size:12px;min-height:18px}
figure{margin:0;position:relative;overflow:hidden;border-radius:10px}
img{display:block;width:100%;max-height:560px;object-fit:contain}
canvas{display:block}figure canvas{position:absolute;inset:0;width:100%;height:100%;pointer-events:none}
`;

function node(parent, tag, content, cls) {
  const el = document.createElement(tag);
  if (content != null) el.textContent = content;
  if (cls) el.className = cls;
  parent.append(el);
  return el;
}

function markdown(section, source) {
  let code = null;
  for (const line of source.split('\n')) {
    if (line.startsWith('```')) { code = code ? null : node(section,'pre',null,'code'); continue; }
    if (code) { code.append(line+'\n'); continue; }
    const row = node(section,/^#{1,6} /.test(line) ? 'h3' : 'div');
    if (!line) { node(row,'br'); continue; }
    for (const part of line.replace(/^#{1,6} /,'').replace(/^[-*] /,'• ').split(/(\*\*[^*\n]+\*\*|`[^`\n]+`|\*[^*\n]+\*)/g)) {
      if (part.startsWith('**') && part.endsWith('**')) node(row,'strong',part.slice(2,-2));
      else if (part.startsWith('`') && part.endsWith('`')) node(row,'code',part.slice(1,-1));
      else if (part.startsWith('*') && part.endsWith('*')) node(row,'em',part.slice(1,-1));
      else row.append(part);
    }
  }
}

const numeric=t=>/^\s*[-+]?[$€£]?\d[\d,.\s]*\s*[%a-zA-Zµ/]{0,8}\s*$/.test(t);

function matrix(el,w,set,dark) {
  const cols=w.columns, data=w.values, rows=w.labels;
  if (!data) {
    const table=node(node(el,'div',null,'scroller'),'table',null,'list text');
    const head=node(node(table,'thead'),'tr'), body=node(table,'tbody');
    const lines=w.text.split('\n').slice(0,256).map(line=>line.split('\t').slice(0,cols.length));
    // A column of numbers lines up on the right, its name with it.
    const num=cols.map((_,i)=>i>0&&lines.every(l=>!l[i]||numeric(l[i])));
    cols.forEach((k,i)=>node(head,'th',k,num[i]?'num':''));
    for(const l of lines) { const tr=node(body,'tr');l.forEach((cell,i)=>node(tr,'td',cell,num[i]?'num':'')); }
    return;
  }
  // One hue, from the card's own ground to the full colour.
  const color=/^#[\da-f]{6}$/i.test(w.color||'') ? w.color : dark ? '#7480ff' : '#5866fe';
  const base=[1,3,5].map(n=>parseInt(color.slice(n,n+2),16)), ground=dark?[36,41,53]:[243,244,249];
  const lo=Math.min(0,...data), hi=Math.max(...data);
  const mix=t=>ground.map((g,i)=>Math.round(g+(base[i]-g)*t));
  const rgb=v=>mix((v-lo)/(hi-lo||1));
  const ramp=foot=>{
    const r=node(foot,'span',null,'ramp');node(r,'span',lo.toLocaleString());
    node(r,'i').style.background='linear-gradient(90deg,rgb('+mix(0)+'),rgb('+mix(1)+'))';
    node(r,'span',hi.toLocaleString());
  };
  if(w.kind==='raster') {
    // Small grids are drawn as rounded squares, large ones as an image.
    const cell=cols.length*rows.length<=1500?22:1, gap=cell>1?3:0;
    const c=node(el,'canvas'); c.width=cols.length*cell; c.height=rows.length*cell;
    if(cell>1) c.style.cssText='width:100%;max-width:'+cols.length*34+'px';
    else c.style.cssText='width:100%;max-height:480px;border-radius:8px;image-rendering:pixelated';
    c.setAttribute('role','img');c.setAttribute('aria-label',w.label||'Raster');
    const ctx=c.getContext('2d');
    data.forEach((v,i)=>{
      const x=i%cols.length*cell, y=Math.floor(i/cols.length)*cell;
      ctx.fillStyle='rgb('+rgb(v)+')';
      if(gap&&ctx.roundRect){ctx.beginPath();ctx.roundRect(x+gap/2,y+gap/2,cell-gap,cell-gap,4.5);ctx.fill()}
      else ctx.fillRect(x,y,cell-gap,cell-gap);
    });
    const foot=node(el,'div',null,'foot'), out=node(foot,'output'); ramp(foot);
    c.onpointerleave=()=>{out.textContent=''};
    c.onpointermove=e=>{
      const x=Math.min(cols.length-1,Math.max(0,Math.floor(e.offsetX/c.clientWidth*cols.length)));
      const y=Math.min(rows.length-1,Math.max(0,Math.floor(e.offsetY/c.clientHeight*rows.length)));
      out.textContent=rows[y]+' · '+cols[x]+' · '+data[y*cols.length+x];
    };
    return;
  }
  const heat=w.kind!=='table';
  const table=node(node(el,'div',null,'scroller'),'table',null,heat?'grid':'list');
  const head=node(node(table,'thead'),'tr'), body=node(table,'tbody');
  node(head,'th'); cols.forEach(col=>node(head,'th',col));
  const foot=node(el,'div',null,'foot'), out=node(foot,'output');
  if(heat) ramp(foot); else foot.hidden=true;
  let selected;
  rows.forEach((row,y)=>{
    const tr=node(body,'tr'); node(tr,'th',row);
    cols.forEach((col,x)=>{
      const v=data[y*cols.length+x], cell=node(tr,'td');
      if(heat) {
        const [r,g,b]=rgb(v);
        cell.style.background='rgb('+[r,g,b]+')';
        cell.style.color=.299*r+.587*g+.114*b>130?'#1b1f2b':'#fff';
      }
      const btn=node(cell,'button',v);btn.title=row+' · '+col+' · '+v;
      btn.setAttribute('aria-label',btn.title);
      btn.onclick=()=>{
        selected?.setAttribute('aria-pressed','false'); selected=btn;
        btn.setAttribute('aria-pressed','true');foot.hidden=false;out.textContent=btn.title;
        if(w.id) set(w.id,String(v));
      };
    });
  });
}

// A fixed GPU program over an inert SVG. No agent-supplied shader source.
function glow(figure) {
  const canvas=node(figure,'canvas');canvas.width=640;canvas.height=320;
  const gl=canvas.getContext('webgl',{premultipliedAlpha:false,preserveDrawingBuffer:true});
  if (!gl) {
    return (x,y)=>{ canvas.style.background='radial-gradient(circle at '+x+'% '+y+'%,#5dd7ff88,transparent 45%)' };
  }
  const program=gl.createProgram();
  function attach(type,src) {
    const shader=gl.createShader(type); gl.shaderSource(shader,src);gl.compileShader(shader);
    gl.attachShader(program,shader);gl.deleteShader(shader);
  }
  attach(gl.VERTEX_SHADER,'attribute vec2 p;void main(){gl_Position=vec4(p,0.,1.);}');
  attach(gl.FRAGMENT_SHADER,'precision mediump float;uniform vec2 pos;uniform float phase;void main(){vec2 d=(gl_FragCoord.xy/vec2(640.,320.)-pos)*vec2(2.,1.);gl_FragColor=vec4(.3+phase*.55,.8,1.-phase*.45,.58*exp(-12.*dot(d,d)));}');
  gl.linkProgram(program);gl.useProgram(program);
  gl.bindBuffer(gl.ARRAY_BUFFER,gl.createBuffer());
  gl.bufferData(gl.ARRAY_BUFFER,new Float32Array([-1,-1,3,-1,-1,3]),gl.STATIC_DRAW);
  const loc=gl.getAttribLocation(program,'p'); gl.enableVertexAttribArray(loc);gl.vertexAttribPointer(loc,2,gl.FLOAT,false,0,0);
  return (x,y,n)=>{
    gl.uniform2f(gl.getUniformLocation(program,'pos'),x/100,1-y/100);
    gl.uniform1f(gl.getUniformLocation(program,'phase'),n%2);
    gl.drawArrays(gl.TRIANGLES,0,3);
  };
}

function picture(section,w,values,set) {
  const figure=node(section,'figure'), img=node(figure,'img');
  img.alt=w.label||'Dashboard graphic';
  if(w.kind==='image') { if(w.text.startsWith('data:image/png;base64,')) img.src=w.text;return; }
  const shader=w.kind==='shader' ? glow(figure) : null;
  let x=50,y=50,n=0;
  function update() {
    const src=w.text.replace(/{{(x|y|clicks)}}/g,(_,k)=>String({x,y,clicks:n}[k]));
    const svg=src.includes('xmlns=')?src:src.replace('<svg','<svg xmlns="http://www.w3.org/2000/svg"');
    const uri='data:image/svg+xml;charset=utf-8,'+encodeURIComponent(svg);
    if(img.src!==uri) img.src=uri;
    shader?.(x,y,n);
  }
  update();
  if (w.kind==='svg') return;
  figure.tabIndex=0;
  figure.onpointermove=e=>{
    const rect=figure.getBoundingClientRect();
    x=Math.round(100*(e.clientX-rect.left)/rect.width);
    y=Math.round(100*(e.clientY-rect.top)/rect.height);
    update();
  };
  figure.onclick=()=>{n++;update();if(w.id)set(w.id,String(n))};
  figure.onkeydown=e=>{if(e.key==='Enter')figure.click()};
}

export function mountWidgets(root, widgets, dark, openLink) {
  const shadow=root.shadowRoot||root.attachShadow({mode:'open'});
  const focus=shadow.activeElement?.dataset.field;
  const values=root.widgetState ||= new Map();
  const boxes=new Map(), updates=[];
  shadow.replaceChildren();
  node(shadow,'style',styles);
  const main=node(shadow,'main',null,dark?'dark':'');
  function set(key,value) { values.set(key,value); updates.forEach(fn=>fn()); }
  const render=text=>text.replace(/{{([\w-]+)}}/g,(_,id)=>values.get(id)??'').slice(0,64000);
  for (const w of widgets) {
    const el=node(boxes.get(w.parent)||main,'section');
    if(w.when) {
      const i=w.when.indexOf('=');
      updates.push(()=>{el.hidden=i<1||values.get(w.when.slice(0,i))!==w.when.slice(i+1)});
    }
    if(w.label && !['link','button'].includes(w.kind)) node(el,'small',w.label);
    if(w.id && !values.has(w.id)) values.set(w.id,w.value??w.options?.[0]??'');
    switch(w.kind) {
    case 'box':
      el.className=w.layout==='row'?'box row':'box';boxes.set(w.id,el);break;
    case 'input':case 'select': {
      const field=node(el,w.kind);
      if(w.kind==='select') {
        for(const option of w.options) node(field,'option',option);
        if(!w.options.includes(values.get(w.id))) values.set(w.id,w.options[0]);
      } else {field.maxLength=500;field.autocomplete='off'}
      field.setAttribute('aria-label',w.label||w.id);field.dataset.field=w.id;
      field.oninput=()=>set(w.id,field.value);
      updates.push(()=>{if(field.value!==values.get(w.id)) field.value=values.get(w.id)});
      if(focus===w.id)field.focus({preventScroll:true});
      break;
    }
    case 'tabs': {
      const tabs=node(el,'div',null,'tabs');
      for(const label of w.options) {
        const button=node(tabs,'button',label);
        button.onclick=()=>set(w.id,label);
        updates.push(()=>button.setAttribute('aria-pressed',String(values.get(w.id)===label)));
      }
      break;
    }
    case 'button': node(el,'button',w.label).onclick=()=>set(w.target,w.value);break;
    case 'link': {
      const link=node(el,'button',w.label||w.href,'link');
      link.title=w.href;
      link.onclick=()=>{const u=new URL(w.href);if(u.protocol==='https:'&&!u.username&&!u.password) openLink(w.href)};
      break;
    }
    case 'text':case 'markdown': {
      const body=node(el,'div');
      if(['heading','muted','bold','mono','italic'].includes(w.style))body.className=w.style;
      if(/^#[\da-f]{6}$/i.test(w.color))body.style.color=w.color;
      body.style.whiteSpace='pre-wrap';
      updates.push(()=>{
        body.replaceChildren();
        if(w.kind==='markdown') markdown(body,render(w.text)); else body.textContent=render(w.text);
      });
      break;
    }
    case 'code': node(el,'pre',w.text,'code');break;
    case 'diff': {
      const pre=node(el,'pre');
      for(const line of w.text.split('\n'))node(pre,'div',line||' ',line[0]==='+'?'plus':line[0]==='-'?'minus':'');
      break;
    }
    case 'raster':case 'heatmap':case 'table': matrix(el,w,set,dark);break;
    case 'svg':case 'image':case 'client':case 'shader': picture(el,w,values,set);break;
    }
  }
  updates.forEach(fn=>fn());
}
