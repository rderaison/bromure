// Shared by the native web view and React. Treat every panel as data:
// no HTML insertion, executable strings, network fetches or file access.
const styles = `
:host{display:block;min-width:0}
*{box-sizing:border-box}
main{font:14px/1.48 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;--accent:#2563ca;--line:#8290ab40;--fill:#8899b312;--muted:#647084;color:#162239;display:grid;grid-template-columns:minmax(0,1fr);gap:14px;padding:2px;overflow-wrap:anywhere}
main.dark{color-scheme:dark;color:#e6eaf1;--accent:#86baff;--muted:#aab6ce}
[hidden]{display:none!important}
section{min-width:0} .box{display:flex;gap:14px;flex-direction:column;padding:14px;border-radius:14px;border:1px solid var(--line);background:var(--fill)}
.row{flex-direction:row;flex-wrap:wrap;align-items:flex-end}.row>section{flex:1 1 140px}
small,label{display:block;color:var(--muted);font-size:12px;font-weight:550;margin:0 0 6px}
button,select,input{font:inherit;border:1px solid var(--line);border-radius:8px;background:var(--fill);color:inherit;padding:7px 10px;max-width:100%}
button,select{cursor:pointer}input,select{width:100%}option{color:CanvasText;background:Canvas}
button:hover{border-color:var(--accent)}button:focus-visible,input:focus-visible,select:focus-visible{outline:2px solid var(--accent)}
.tabs{display:flex;flex-wrap:wrap;gap:3px;border-radius:10px;padding:3px;background:var(--fill);width:fit-content}
.tabs button{background:none;border-color:transparent;padding:5px 12px;font-weight:550;font-size:13px}
.tabs button[aria-pressed=true]{color:var(--accent);background:var(--line)}
.link{color:var(--accent);border:0;padding:0;background:none;text-decoration:underline}
pre,code,.mono{font:13px/1.55 ui-monospace,monospace;background:var(--fill);border-radius:9px}
pre{margin:0;overflow:auto;padding:12px}code{padding:2px 4px}
.plus{color:#13885e;background:#28bc6b18}.minus{color:#cd4946;background:#e06a6920}
.dark .plus{color:#6bddae}.dark .minus{color:#ff9999}
.heading,h3{font-size:18px;font-weight:650;letter-spacing:-.4px;margin:0 0 4px}.muted{color:var(--muted)}.italic{font-style:italic}.bold{font-weight:650}
.scroller{overflow:auto;max-height:520px}table{border-spacing:3px;width:100%;font-variant-numeric:tabular-nums}
th{font-size:12px;text-align:left;font-weight:550;color:var(--muted);white-space:nowrap;padding:6px}
thead th{text-align:center}td{text-align:center;border-radius:6px;padding:6px;border-bottom:1px solid var(--line)}
td button{font:inherit;font-weight:600;color:inherit;border:0;background:none;width:100%;padding:5px 9px}
td:has(button){padding:0;border:0}td:has(button:hover),td:has(button[aria-pressed=true]){outline:2px solid var(--accent);outline-offset:-2px}
output{display:block;color:var(--muted);font-size:12px;min-height:18px;margin-top:5px}
figure{margin:0;position:relative;overflow:hidden;border-radius:12px}
img{display:block;width:100%;max-height:560px;object-fit:contain}
canvas{display:block;width:100%;image-rendering:pixelated}figure canvas{position:absolute;inset:0;height:100%;pointer-events:none}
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
    if (line.startsWith('```')) { code = code ? null : node(section,'pre'); continue; }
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

function matrix(el,w,set) {
  const cols=w.columns, data=w.values, rows=w.labels;
  const color=/^#[\da-f]{6}$/i.test(w.color) ? w.color : '#137d94';
  const base=[1,3,5].map(n=>parseInt(color.slice(n,n+2),16));
  const lo=Math.min(0,...(data||[])), hi=Math.max(...(data||[]));
  const rgb=v=>base.map(channel=>Math.round(245+(channel-245)*((v-lo)/(hi-lo||1))));
  if(w.kind==='raster') {
    const c=node(el,'canvas'); c.width=cols.length; c.height=rows.length;
    c.style.maxHeight='480px'; c.setAttribute('aria-label',w.label||'Raster');
    const ctx=c.getContext('2d');
    data.forEach((v,i)=>{ctx.fillStyle='rgb('+rgb(v)+')';ctx.fillRect(i%cols.length,Math.floor(i/cols.length),1,1)});
    const out=node(el,'output');
    c.onpointermove=e=>{
      const x=Math.floor(e.offsetX/c.clientWidth*c.width), y=Math.floor(e.offsetY/c.clientHeight*c.height);
      out.textContent=rows[y]+' · '+cols[x]+' · '+data[y*c.width+x];
    };
    return;
  }
  const table=node(node(el,'div',null,'scroller'),'table'), head=node(node(table,'thead'),'tr');
  const body=node(table,'tbody');
  if (!data) {
    cols.forEach(k=>node(head,'th',k));
    for(const line of w.text.split('\n').slice(0,256)) {
      const tr=node(body,'tr');
      line.split('\t').slice(0,cols.length).forEach(cell=>node(tr,'td',cell));
    }
    return;
  }
  node(head,'th'); cols.forEach(col=>node(head,'th',col));
  const out=node(el,'output','Range '+Math.min(...data)+' – '+hi);
  let selected;
  rows.forEach((row,y)=>{
    const tr=node(body,'tr'); node(tr,'th',row);
    cols.forEach((col,x)=>{
      const v=data[y*cols.length+x], [r,g,b]=rgb(v), cell=node(tr,'td');
      if(w.kind!=='table') cell.style.background='rgb('+[r,g,b]+')';
      if(w.kind!=='table') cell.style.color=(.299*r+.587*g+.114*b)>145?'#162239':'white';
      const btn=node(cell,'button',v);btn.title=row+' · '+col+' · '+v;
      btn.setAttribute('aria-label',btn.title);
      btn.onclick=()=>{
        selected?.setAttribute('aria-pressed','false'); selected=btn;
        btn.setAttribute('aria-pressed','true');out.textContent=btn.title;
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
    case 'code': node(el,'pre',w.text);break;
    case 'diff': {
      const pre=node(el,'pre');
      for(const line of w.text.split('\n'))node(pre,'div',line||' ',line[0]==='+'?'plus':line[0]==='-'?'minus':'');
      break;
    }
    case 'raster':case 'heatmap':case 'table': matrix(el,w,set);break;
    case 'svg':case 'image':case 'client':case 'shader': picture(el,w,values,set);break;
    }
  }
  updates.forEach(fn=>fn());
}
