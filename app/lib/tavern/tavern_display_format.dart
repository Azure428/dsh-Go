/// Shared synchronous display pipeline for the canvas and a story-reading island.
const tavernDisplayFormatJs = r'''
  function dig(v,path){
    if(!path)return undefined;
    for(var i=0;i<path.length;i++){
      if(v===null||typeof v!=='object'||!Object.prototype.hasOwnProperty.call(v,path[i]))return undefined;
      v=v[path[i]];
    }
    return v;
  }
  function macroPath(p){
    var out=[],ok=true;
    String(p).trim().split('.').forEach(function(seg){
      var m=/^([^\[\]]*)((?:\[\d+\])*)$/.exec(seg);
      if(!m||(m[1]===''&&!m[2])){ok=false;return;}
      if(m[1]!=='')out.push(m[1]);
      m[2].replace(/\[(\d+)\]/g,function(all,n){out.push(+n);return all;});
    });
    return ok&&out.length?out:null;
  }
  function noDollar(v){
    if(Array.isArray(v))return v.map(noDollar);
    if(v&&typeof v==='object'){var o={};for(var k in v)if(k.charAt(0)!=='$')o[k]=noDollar(v[k]);return o;}
    return v;
  }
  function yamlScalar(v){
    if(v===null||v===undefined)return 'null';
    if(typeof v==='number'||typeof v==='boolean')return String(v);
    var s=String(v);
    if(s===''||/^\s|\s$|^[-?:,\[\]{}#&*!|>'"%@`]|: | #|\n|^(true|false|null|yes|no|on|off|~)$|^[-+.]?\d/i.test(s))return JSON.stringify(s);
    return s;
  }
  function yamlValue(v){
    if(Array.isArray(v))return v.length?null:'[]';
    if(v&&typeof v==='object')return Object.keys(v).length?null:'{}';
    return yamlScalar(v);
  }
  function yamlLines(v,pad){
    var lines=[],list=Array.isArray(v);
    function put(head,x){
      var flat=yamlValue(x);
      if(flat!==null){lines.push(head+(list?'':' ')+flat);return;}
      if(list&&!Array.isArray(x)){
        var sub=yamlLines(x,pad+'  ');sub[0]=head+sub[0].slice(pad.length+2);
        lines.push.apply(lines,sub);
      }else{lines.push(head.replace(/ $/,''));lines.push.apply(lines,yamlLines(x,pad+'  '));}
    }
    if(list)v.forEach(function(x){put(pad+'- ',x);});
    else Object.keys(v).forEach(function(k){put(pad+(/^[^\s\-?:,\[\]{}#&*!|>'"%@`][^:#\n]*$/.test(k)&&!/\s$/.test(k)?k:JSON.stringify(k))+':',v[k]);});
    return lines;
  }
  function toYaml(v){var flat=yamlValue(v);return (flat!==null?flat:yamlLines(v,'').join('\n')).replace(/\s+$/,'');}
  function substitudeMacros(text){
    var chat=getVariables({type:'chat'}),global=null;
    return String(text).replace(/\{\{([^{}]*)\}\}/g,function(all,inner){
      var at=inner.indexOf('::'),name=(at<0?inner:inner.slice(0,at)).trim().toLowerCase(),arg=at<0?'':inner.slice(at+2);
      if(name==='user')return getCurrentPersonaName()||'';
      if(name==='char')return getCurrentCharacterName()||'';
      if(name==='lastmessageid')return String(getLastMessageId());
      if(name==='getvar'){var c=chat[arg.trim()];return c===undefined?'':typeof c==='object'?JSON.stringify(c):String(c);}
      if(name==='getglobalvar'){
        if(!global)global=getVariables({type:'global'});
        var g=global[arg.trim()];return g===undefined?'':typeof g==='object'?JSON.stringify(g):String(g);
      }
      if(name==='get_message_variable'||name==='format_message_variable'){
        var v=dig(displayFloor===null?messageVariables():getVariables({type:'message',message_id:displayFloor}),macroPath(arg));
        if(v===undefined)return all;
        if(name==='format_message_variable')return toYaml(noDollar(v));
        if(typeof v==='string')return v;
        return v===null?'null':JSON.stringify(v);
      }
      return all;
    });
  }


  // formatAsTavernRegexedString(text, source, destination, {depth}): the
  // regexes in play for this chat, as the engine last told this page, the
  // way ST runs them for display or for the prompt.
  var placements={user_input:1,ai_output:2,slash_command:3,world_info:5,reasoning:6};
  function regexFrom(s){
    var m=/^\/([\s\S]+)\/([dgimsuvy]*)$/.exec(String(s));
    try{return m?new RegExp(m[1],m[2]):new RegExp(String(s));}catch(e){return null;}
  }
  function trimmed(s,trims){
    [].concat(trims||[]).forEach(function(t){if(t)s=s.split(substitudeMacros(t)).join('');});
    return s;
  }
  function formatAsTavernRegexedString(text,source,destination,o){
    var place=placements[source],depth=o&&typeof o.depth==='number'?o.depth:null,out=String(text);
    if(!place)throw new TypeError('source is one of '+Object.keys(placements).join(', '));
    if(destination!=='display'&&destination!=='prompt')throw new TypeError('destination is display or prompt');
    displayRules().forEach(function(rule){
      var x=rule.raw||{},pl=[].concat(x.placement||[]),legacy=pl.indexOf(0)>=0;
      if(!rule.effective||(!legacy&&pl.indexOf(place)<0))return;
      if(!legacy&&(destination==='display'?!x.markdownOnly:!x.promptOnly))return;
      if(depth!==null&&((typeof x.minDepth==='number'&&x.minDepth>=-1&&depth<x.minDepth)||
        (typeof x.maxDepth==='number'&&x.maxDepth>=0&&depth>x.maxDepth)))return;
      var find=regexFrom(x.substituteRegex?substitudeMacros(x.findRegex||''):x.findRegex||'');
      if(!find)return;
      var replace=String(x.replaceString||'').replace(/\{\{match\}\}/gi,'$0');
      out=out.replace(find,function(){
        var args=[].slice.call(arguments),groups=typeof args[args.length-1]==='object'?args[args.length-1]:{};
        return substitudeMacros(replace.replace(/\$(\d+)|\$<([^>]+)>/g,function(all,n,name){
          var m=n!==undefined?args[+n]:(groups||{})[name];
          return m?trimmed(String(m),x.trimStrings):'';
        }));
      });
    });
    return out;
  }
  var displayFloor=null;
  function displayError(message){
    var e=new Error(message);e.code='unsupportedCapability';e.committed=false;return e;
  }
  // Text, Markdown and simple presentation tags are generated from a fixed
  // vocabulary. Rich HTML requires the browser's native sanitizing parser.
  function displayedHtml(source){
    var raw=false;
    function escape(t){return t.replace(/[&<>"]/g,function(c){return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c];});}
    function textHtml(t){
      return escape(t).replace(/&amp;(?=(?:amp|lt|gt|quot|apos|nbsp|#(?:[0-9]+|x[0-9a-f]+));)/gi,'&');
    }
    function words(t){
      return textHtml(t).replace(/\*\*(?!\s)([^*\n]*?[^*\s])\*\*/g,'<strong>$1</strong>')
        .replace(/(^|[^*\w])\*(?![\s*])([^*\n]*?[^*\s])\*(?![*\w])/g,'$1<em>$2</em>')
        .replace(/(^|[^\w])_(?![\s_])([^_\n]*?[^_\s])_(?!\w)/g,'$1<em>$2</em>')
        .replace(/“[^”\n]*”|「[^」\n]*」|『[^』\n]*』|«[^»\n]*»|＂[^＂\n]*＂|&quot;(?:(?!&quot;)[^\n])*&quot;/g,'<q>$&</q>');
    }
    var markup=/`([^`\n]+)`|<(?:\/?[a-z][\w:.-]*|!--|!doctype)(?:[^<>"']|"[^"]*"|'[^']*')*>/gi;
    var htmlToken=/<(?:\/?[a-z][\w:.-]*|!--|!doctype)(?:[^<>"']|"[^"]*"|'[^']*')*>/gi;
    var basic=/^<(\/?)(span|div|p|br|hr|b|strong|i|em|u|s|del|ins|sub|sup|q|code|pre|kbd|mark|small|blockquote|h[1-6]|ul|ol|li|table|thead|tbody|tfoot|tr|th|td|caption|details|summary|section|article)([ \t]*)(\/?)>$/i;
    function tag(text){
      var m=basic.exec(text);
      if(m&&(!m[4]||(!m[1]&&/^(?:br|hr)$/i.test(m[2]))))return '<'+m[1]+m[2].toLowerCase()+'>';
      raw=true;return text;
    }
    function inline(t,htmlBlock){
      var pos=0,out='';
      var text=htmlBlock?textHtml:words;
      var token=htmlBlock?htmlToken:markup,m;
      token.lastIndex=0;
      while((m=token.exec(t))!==null){
        out+=text(t.slice(pos,m.index));
        if(m[1]!==undefined)out+='<code>'+escape(m[1])+'</code>';
        else out+=tag(m[0]);
        pos=m.index+m[0].length;
      }
      return out+text(t.slice(pos));
    }
    var out=[];
    var block=/^<(div|p|style|script|table|details|section|article|center|ul|ol|blockquote|pre|h[1-6]|hr|img|svg|iframe|form|figure|dsh-[\w-]+)\b/i;
    function paragraph(chunk){
      var t=chunk.trim();if(!t)return;
      if(block.test(t)){out.push(inline(t,true));return;}
      var h=/^(#{1,6})\s+([^\n]*)$/.exec(t);
      if(h){var n=h[1].length;out.push('<h'+n+'>'+inline(h[2])+'</h'+n+'>');}
      else if(t.split('\n').every(function(l){return /^\s*>/.test(l);}))out.push('<blockquote><p>'+inline(t.replace(/^\s*>[ \t]*/gm,'')).replace(/\n/g,'<br>')+'</p></blockquote>');
      else out.push('<p>'+inline(t).replace(/\n/g,'<br>')+'</p>');
    }
    function prose(s){
      var chunks=s.split(/(\n[ \t]*\n)/),start=0,root='',depth=0;
      for(var i=0;i<chunks.length;i+=2){
        var chunk=chunks[i];
        if(!depth){
          start=i;
          var first=block.exec(chunk.trim());
          root=first?first[1].toLowerCase():'';
        }
        if(depth||(i+1<chunks.length&&root&&root!=='hr'&&root!=='img')){
          // The outer element owns internal blank lines, including the space
          // and tabs between them. Nested elements of the same name count.
          htmlToken.lastIndex=0;
          var token;
          while((token=htmlToken.exec(chunk))!==null){
            var name=/^<(\/?)([\w:-]+)/.exec(token[0]);
            if(name&&name[2].toLowerCase()===root)depth=Math.max(0,depth+(name[1]?-1:1));
          }
        }
        if(!depth)paragraph(i===start?chunk:chunks.slice(start,i+1).join(''));
      }
      // An incomplete tag keeps the usual paragraph boundaries.
      if(depth)for(var k=start;k<chunks.length;k+=2)paragraph(chunks[k]);
    }
    var pos=0,s=source.replace(/\r\n/g,'\n');
    // Capture the full opener and its character so a longer closing fence also matches.
    var fence=/^[ ]{0,3}(([`~])\2{2,}(?!\2))([^\n`]*)\n([\s\S]*?)\n?^[ ]{0,3}\1\2*[ \t]*$/gm,f;
    while((f=fence.exec(s))!==null){
      prose(s.slice(pos,f.index));
      var lang=/^[\w-]*/.exec(f[3].trim())[0].toLowerCase();
      out.push('<pre><code'+(lang?' class="language-'+lang+'"':'')+'>'+escape(f[4])+'</code></pre>');
      pos=f.index+f[0].length;
    }
    prose(s.slice(pos));
    var html=out.join('\n');if(!raw)return html;
    var box=document.createElement('div');
    if(typeof box.setHTML!=='function')throw displayError('Raw HTML formatting requires the native HTML sanitizer in this WebView.');
    box.setHTML(html);return box.innerHTML;
  }
  function formatAsDisplayedMessage(text,o){
    var last=getLastMessageId(),id=o&&o.message_id!==undefined?o.message_id:'last';
    if(id==='last')id=last;
    else if(id==='last_user'||id==='last_char')id=lastDisplayRole(id==='last_user'?'user':'assistant');
    else if(Number.isInteger(id)&&id<0)id=last+1+id;
    if(!Number.isInteger(id)||id<0||id>last)throw new RangeError('No such display floor: '+id);
    var m=displayMessage(id);
    if(!m)throw displayError('This island only reads its own, first and latest floors.');
    var previous=displayFloor;displayFloor=id;
    try{
      var expanded=substitudeMacros(text);
      var filtered=formatAsTavernRegexedString(expanded,m.role==='user'?'user_input':'ai_output','display',{depth:last-id});
      return displayedHtml(filtered);
    }finally{displayFloor=previous;}
  }

''';
