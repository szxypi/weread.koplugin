package.path = "./?.lua;" .. package.path

local scheduled={}
package.preload['ui/uimanager']=function() return {
    scheduleIn=function(_,delay,task) scheduled[task]=delay end,
    unschedule=function(_,task) scheduled[task]=nil end,
} end
package.preload['weread.ui.shelf_popup']=function() return {
    redraw=function(view,callback) if view._shelf_popup then view._shelf_redraw=callback else callback() end end,
} end
package.preload['weread.lib.plugin_util']=function()
    return {tr=function(value) return value end,T=function(_,index,label) return index..'. '..label end}
end
local folds=0
package.loaded['ffi/utf8proc']={
    count=function(value) return #value,not value:find('\255',1,true) end,
    lowercase=function(value)
        folds=folds+1
        value=value:gsub('ＦＯＯ','foo'):gsub('É','é'):gsub('\226\128\139','')
        return value:lower()
    end,
}
local ChapterSearch=require('weread.ui.chapter_search')
local Search=require('weread.lib.shelf_search')
local rows={{title='ＦＯＯ ÉLAN %'}, {title='ＦＯＯ ÉLAN %'}, {title='ÉLAN foo'},
    {title=''}, {title='a\0b'}, {title='\255x'}, {title=42,author='foo'}, {}}
local filter=ChapterSearch.title_filter(rows,'Untitled chapter')
assert(filter('')==nil and folds==0,'clearing or opening the unfiltered list normalized titles')
local matches,counts=filter('foo　Élan')
assert(table.concat(matches,',')=='1,2,3' and counts[rows[1].title]==2)
assert(ChapterSearch.label(rows[1].title,2,counts)=='2. '..rows[1].title)
local before=folds
assert(table.concat(filter('chapter untitled'),',')=='4' and folds==before+1,
    'another search did not reuse the title normalization from its catalog')
assert(table.concat(filter('%'),',')=='1,2')
assert(table.concat(filter('A\0B'),',')=='5')
assert(table.concat(filter('\255'),',')=='6')
assert(#filter('\226\128\139')==0,'an ignorable-only query matched everything')
assert(#filter('foo absent')==0 and #filter('42')==0,'search expanded beyond the chapter title')
local copies={{title='First copy',chapter_uid='38'},{title='Second copy',chapterUid='38'},
    {title='Another chapter',chapter_uid='138'},{chapter_uid='38'}}
assert(table.concat(ChapterSearch.title_filter(copies,nil,true)('38'),',')=='1,2',
    'chapter ID search lost an exact copy or matched part of another ID')
assert(#ChapterSearch.title_filter(copies)('38')==0,'title-only search matched a chapter ID')
rows[1].title='Edited'
assert(table.concat(filter('edited'),',')=='1','a changed title kept an obsolete normalization')
local new_filter=ChapterSearch.title_filter({{title='ÉLAN foo'}})
before=folds
assert(#new_filter('foo')==1 and folds==before+2,'another catalog used the old catalog cache')
local limited=Search.cached_fold(2,4)
before=folds
assert(limited('abc')=='abc' and limited('abc')=='abc' and folds==before+2,
    'a value exceeding the byte budget was retained')
assert(limited('a')=='a' and limited('b')=='b')
before=folds
assert(limited('a')=='a' and limited('b')=='b' and folds==before,'budgeted folds were not retained')

local many={}
for index=1,200 do many[index]={title=(index==3 or index==198) and 'The same ÉLAN' or 'Chapter '..index} end
local sliced=ChapterSearch.title_filter(many)
local actual_clock=os.clock
local elapsed=0
rawset(os,'clock',function() elapsed=elapsed+.008;return elapsed end)
local host={showBusy=function(self,_label,cancel) self.busy_message={cancel=cancel} end,
    closeBusy=function(self) self.busy_message=nil end}
local view={}
local live=true
local applied
local function submit(query)
    ChapterSearch.submit(host,view,query,function() return live end,sliced,function(name,indices,title_counts)
        applied={query=name,indices=indices,counts=title_counts}
    end)
    return host._chapter_title_search
end
local job=assert(submit('Élan'))
assert(not applied and not host.busy_message and scheduled[job.step]==.002 and scheduled[job.notice]==.35)
job.step()
assert(not applied and host._chapter_title_search==job)
job.notice();host.busy_message.cancel();job.step()
assert(not next(scheduled) and not applied and not host._chapter_title_search and not host.busy_message)
local older=assert(submit('Chapter 1'))
job=assert(submit('Élan'));older.step()
view._shelf_popup={}
for _i=1,3 do job.step() end
assert(not applied and view._shelf_redraw,'completed filter changed a covered menu')
view._shelf_popup=nil;view._shelf_redraw()
assert(applied.query=='Élan' and table.concat(applied.indices,',')=='3,198' and applied.counts['The same ÉLAN']==2)
assert(not next(scheduled),'successful filter left scheduled work')
job=assert(submit('Chapter 1'));live=false;job.step()
assert(not host._chapter_title_search and not next(scheduled) and applied.query=='Élan')
live=true;job=assert(submit('Chapter 1'));host._weread_suspended=true;job.step()
assert(not host._chapter_title_search and not next(scheduled) and applied.query=='Élan')
host._weread_suspended=nil
job=assert(submit('Chapter 2'));submit('');job.step()
assert(applied.query=='' and not applied.indices and not next(scheduled),'clearing restored a pending filter')
rawset(os,'clock',actual_clock)
print('chapter_search_spec: literal, Unicode, multiword, duplicates and catalog lifetime passed')
