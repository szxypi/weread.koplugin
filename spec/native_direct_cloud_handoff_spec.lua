package.path='./?.lua;'..package.path
local checks=0;local function expect(v,m) checks=checks+1;assert(v,m) end
local live=true;local scope={vid='123',epoch=1};local wanted={book_id='42',chapter_uid='38',chapter_idx=3}
local entry={book_id='42',chapter_uid='38',chapter_idx=3,book_version=7,file_id=string.rep('a',64)}
local native,web={},{};local clock=100
local unchanged,location={},{}
local source={};local before={path='/old',open_snapshot={archive='origin'}}
package.preload['weread.lib.native_read_access']=function() return {matches=function() return live end} end
package.preload['weread.lib.source_currentness']=function() return {matches=function() return live end} end
package.preload['weread.lib.native_direct_cloud']=function() return {valid_target=function(v) return v==wanted end} end
package.preload['weread.lib.native_direct_cache']=function() return {
    valid_entry=function(e,id,vid) return e==entry and id=='42' and vid=='123' end,
    open_current=function(_,owner,e,proof)
        assert(owner=='123')
        if e==source then return unchanged.source and proof==before end
        return unchanged.destination and e==entry and proof.open_snapshot.archive=='destination'
    end,
} end
package.preload['weread.lib.source_context']=function() return {
    location=function() return location end,same_location=function(a,b) return a==b end,
} end
package.preload['weread.lib.native_direct_path']=function() return {contains=function(_,path) return path=='/target' end} end
package.preload['weread.lib.book_file_identity']=function() return {read_document=function(doc) return doc.identity end} end
package.preload['weread.ui.cached_chapter_open']=function() return {
    active_file_stamp=function(_,path,stamp)
        return unchanged.reader and path=='/old' and stamp=='origin' and stamp or nil
    end,
} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(s) return s end} end
package.preload['weread.ui.native_home_resume']=function() return {
    for_verified_open=function(path,e,owner,receive,archive)
        assert(path=='/target' and e==entry and owner==scope and archive=='destination')
        return receive
    end,
} end
local H=require('weread.lib.native_direct_cloud_handoff')
local function fixture(before_close)
    live=true;clock=100
    unchanged={reader=true,source=true,destination=true}
    local settings={auth_scope_matches=function(_,value) return value==scope and live end}
    local library={accountKey=function() return 'owner' end}
    local olddoc={file='/old'}
    local view={document=olddoc}
    local ctx={scope=scope,session=1,reader=view,document=olddoc,file='/old',account='owner',location=location,
        native=native,web=web,entry=source,is_current=function() return live end}
    local host={settings=settings,library_db=library,ui=view,_reader_session_gen=1,_native_direct_position=ctx,
        showInfo=function(self,msg) self.notice=msg end}
    local newdoc={file='/target',identity={book_id='42',file_id=entry.file_id,book_version=7}}
    local next_host={settings=settings,library_db=library,ui={document=newdoc}}
    local reader={document=newdoc,weread=next_host};local received=0
    local resolved={entry=entry,target=wanted,path='/target',open_snapshot={archive='destination'},source_proof=before}
    local handoff,guard=H.prepare(host,ctx,resolved,function(h,e,t,n,w)
        assert(h==next_host and e==entry and t==wanted and n==native and w==web);received=received+1;return true
    end,function() return clock end)
    assert(handoff);host._native_direct_position=nil
    assert(guard(false));host.discovery_epoch=1
    if not before_close then assert(guard(true)) end
    return host,reader,handoff,function() return received end,guard
end
local host,reader,handoff,count=fixture();host._reader_session_gen=2
expect(handoff(reader) and count()==1,'valid transfer was lost')
expect(not handoff(reader) and count()==1,'handoff replayed')
host,reader,handoff,count=fixture();expect(host._reader_session_gen==1 and not handoff(reader) and count()==0,'old reader session accepted')
host,reader,handoff,count=fixture();host._reader_session_gen=2;live=false
expect(not handoff(reader) and count()==0,'changed account accepted')
host,reader,handoff,count=fixture();host._reader_session_gen=2;reader.document.identity.file_id=string.rep('b',64)
expect(not handoff(reader) and count()==0,'different file identity accepted')
host,reader,handoff,count=fixture();host._reader_session_gen=2;clock=281
expect(not handoff(reader) and count()==0,'expired handoff accepted')
host,reader,handoff,count=fixture();host._reader_session_gen=2;reader.document.file='/other'
expect(not handoff(reader) and count()==0,'different file accepted')
for _,kind in ipairs({'reader','source','destination'}) do
    local guard
    host,reader,handoff,count,guard=fixture(true);unchanged[kind]=false
    expect(not guard(true) and host.notice,kind..' change passed the final dispatch check')
    host._reader_session_gen=2
    expect(not handoff(reader) and count()==0,kind..' change still delivered a handoff')
end
local guard=select(5,fixture(true));live=false
expect(not guard(true),'changed authorization passed the final dispatch check')
guard=select(5,fixture(true));location={}
expect(not guard(true),'changed reading position passed the final dispatch check')
print('PASS: native cloud handoff is one-use and account/file bound ('..checks..' checks)')
