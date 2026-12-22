// Claude Code mods are programs. Parse their syntax as data and keep only
// literal UI. Never evaluate the source or load its imports.
import {parseTSX} from './claude-syntax.js';

export function importDashboard(source, filename, id) {
  const title = filename.replace(/\.[^.]+$/, '').trim().slice(0, 96) || 'Claude dashboard';
  const text = source.trim();
  if (!text || text.includes('\0')) throw Error('Choose a UTF-8 dashboard file.');
  if (/\.svg$/i.test(filename) && /<svg[\s>]/i.test(text)) {
    return {id,title,widgets:[{kind:'svg',text}]};
  }
  if (/\.json$/i.test(filename)) {
    const doc = JSON.parse(text);
    const m = doc?.name?.endsWith?.('show_mod') ? doc.input : doc;
    if (!m || typeof m!=='object') throw Error('Choose a dashboard object or a list of widgets.');
    if (m.files?.length || m.media?.length || m.actions?.length)
      throw Error('Remove guest files, media paths and prompt actions before importing.');
    return {id,title:m.title || title,note:m.note,rows:m.rows,charts:m.charts,
            widgets:Array.isArray(m)?m:m.widgets};
  }
  if (!/\.[jt]sx?$/i.test(filename)) throw Error('Choose a Claude dashboard or hooks/register.tsx.');
  const ast = parseTSX(text,{sourceType:'unambiguous',plugins:['jsx','typescript']});
  const constants = new Map(), roots = [], widgets = [], rows = [];
  let partial = false, budget = 50000;
  const spend = () => { if (--budget < 0) throw Error('This dashboard is too complex. Export a smaller view.'); };
  function collect(n) {
    if (!n || typeof n!=='object') return;
    spend();
    if (n.type==='JSXElement' || n.type==='JSXFragment') { roots.push(n); return; }
    if (n.type==='VariableDeclaration' && n.kind==='const') {
      for (const d of n.declarations) if(d.id.type==='Identifier') {
        const name=d.id.name;
        constants.set(name,constants.has(name)?undefined:d.init);
      }
    }
    for (const [k,v] of Object.entries(n)) if(k!=='loc' && k!=='extra') collect(v);
  }
  collect(ast.program);
  function literal(n,depth=0) {
    spend();
    if (!n || depth>16) return;
    const read = v=>literal(v,depth+1);
    switch(n.type) {
      case 'JSXExpressionContainer':case 'TSAsExpression':case 'TSSatisfiesExpression':return read(n.expression);
      case 'Identifier':return read(constants.get(n.name));
      case 'StringLiteral':case 'NumericLiteral':case 'BooleanLiteral':return n.value;
      case 'UnaryExpression':if(n.operator==='-' && n.argument.type==='NumericLiteral')return -n.argument.value;break;
      case 'TemplateLiteral': {
        let s=n.quasis[0].value.cooked;
        for(let i=0;i<n.expressions.length;i++){
          const v=read(n.expressions[i]);
          if(!['number','string'].includes(typeof v) || s.length>48000)return;
          s+=v+n.quasis[i+1].value.cooked;
        }
        return s;
      }
      case 'ObjectExpression': {
        const obj=Object.create(null);
        for(const p of n.properties) {
          if(p.type!=='ObjectProperty'||p.computed)return;
          obj[p.key.name??p.key.value]=read(p.value);
        }
        return obj;
      }
      case 'ArrayExpression':return n.elements.map(read);
    }
  }
  function content(n) {
    if(n.type==='JSXText')return n.value.replace(/\s*\n\s*/g,' ');
    if(n.type==='JSXElement'||n.type==='JSXFragment')return n.children.map(content).join('');
    if(n.expression?.type==='JSXEmptyExpression')return '';
    const value=literal(n);
    if(['number','string'].includes(typeof value))return String(value);
    partial=true;
    return '…';
  }
  function render(n,parent) {
    spend();
    if (n.type==='JSXFragment') { n.children.forEach(c=>render(c,parent)); return; }
    if (n.type!=='JSXElement') {
      if(n.expression?.type==='JSXElement')return render(n.expression,parent);
      const text=content(n).trim();
      if(text && text!=='…') widgets.push({kind:'text',text,parent});
      return;
    }
    const tag=n.openingElement.name;
    const name=(tag.name||tag.property?.name||'').toLowerCase();
    const props=Object.create(null);
    for(const attr of n.openingElement.attributes) {
      if(!attr.name){partial=true;continue;}
      const v=attr.value?literal(attr.value):true;
      if(v===undefined)partial=true;
      props[attr.name.name]=v;
    }
    const p=props, label=p.label||p.title;
    const add=w=>widgets.push({parent,label,...w});
    const body=()=>String(p.text??p.children??n.children.map(content).join('')).trim();
    switch(name) {
      case 'box':case 'pane':case 'div':case 'section': {
        const id='group-'+widgets.length, start=widgets.length;
        add({kind:'box',id,layout:p.flexDirection==='row'?'row':'column'});
        n.children.forEach(c=>render(c,id));
        if(widgets.length===start+1)widgets.pop();
        break;
      }
      case 'text':case 'markdown':case 'code':case 'diff':case 'span':case 'p':case 'h1':case 'h2':case 'h3': {
        const text=body();
        if(text && text!=='…') add({kind:['markdown','code','diff'].includes(name)?name:'text',text,
          style:name.startsWith('h')?'heading':p.bold?'bold':p.dimColor?'muted':p.italic?'italic':undefined,
          color:typeof p.color==='string'?p.color:undefined});
        break;
      }
      case 'progress': {
        const value=p.value??p.progress;
        if(!Number.isFinite(value)){partial=true;break;}
        const percent=Math.round(100*value/(p.max??(value<=1?1:100)));
        rows.push({label:label||'Progress',value:percent+'%',percent});
        break;
      }
      case 'table': {
        const columns=p.columns||p.headers;
        const values=p.rows||p.data;
        if(!Array.isArray(columns)||!Array.isArray(values)){partial=true;break;}
        const names=columns.map(c=>c?.label??c?.title??c);
        const cells=values.map(r=>Array.isArray(r)?r:columns.map(k=>r?.[k?.key??k]));
        if(cells.some(r=>r.length!==names.length||r.some(v=>!['string','number','boolean'].includes(typeof v)))){partial=true;break;}
        add({kind:'table',columns:names,text:cells.map(r=>r.join('\t')).join('\n')});
        break;
      }
      case 'heatmap':case 'raster': {
        const data=p.values??p.data??p.cells;
        if(!Array.isArray(data)){partial=true;break;}
        const values=data.flat();
        const w=Array.isArray(p.columns)?p.columns.length:p.columns??data[0]?.length;
        if(!Number.isInteger(w)||w<1||w>128||values.length>4096||values.length%w||!values.every(Number.isFinite)){partial=true;break;}
        const labels=n=>Array.from({length:n},(_,i)=>String(i+1));
        add({kind:name,values,columns:Array.isArray(p.columns)?p.columns:labels(w),
          labels:p.labels??(Array.isArray(p.rows)?p.rows:labels(values.length/w))});
        break;
      }
      case 'svg':
        if(!/[{}]/.test(text.slice(n.start,n.end)))add({kind:'svg',text:text.slice(n.start,n.end)});
        else partial=true;
        break;
      case 'image':
        if(typeof p.src==='string' && p.src.startsWith('data:image/png;base64,'))add({kind:'image',text:p.src});
        else partial=true;
        break;
      default:partial=true;n.children.forEach(c=>render(c,parent));
    }
  }
  roots.forEach(n=>render(n,undefined));
  if(!widgets.length&&!rows.length)throw Error('No static widgets found. This mod needs Claude’s runtime. Export its rendered dashboard as HTML or JSON.');
  return {id,title,widgets,rows,note:partial?'Static preview · Dynamic content and plugin hooks were skipped.':'Imported snapshot · Plugin hooks are off.'};
}

// Bound the expanded tree too. A small program can repeat a long literal.
export function dashboardJSON(source, filename, id) {
  let remaining=65536;
  return JSON.stringify(importDashboard(source,filename,id),(_,v)=>{
    remaining-=typeof v==='string'?v.length:1;
    if(remaining<0) throw Error('The converted dashboard exceeds 64 KiB.');
    return v;
  });
}
