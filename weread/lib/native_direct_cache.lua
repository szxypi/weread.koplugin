-- Isolated E-Ink-only EPUBs. A cached file is reused only with its own complete
-- receipt; corrupt or interrupted copies are left intact and never overwritten.
local Crypto=require('weread.lib.crypto')
local Identity=require('weread.lib.book_file_identity')
local Protocol=require('weread.lib.protocol')
local NativeProtocol=require('weread.lib.native_position_protocol')
local Path=require('weread.lib.native_direct_path')
local Archive=require('weread.lib.source_archive')
local M={MAX_FILE=128*1024*1024,MAX_COPIES=100,MAX_ENTRIES=2000,MAX_BOOKS=2000}
local CHUNK=65536
local OPERATION='.native-operation'
local RETIRING='.native-cleanup'
local RENDER='OEBPS/text/chapter.xhtml'
local RENDER_LIMIT=8*1024*1024
local ENTRY_LIMIT=16384
local REPAIR_SLOTS=4
local RECOVERY='entry-recovery.txt'
local RECOVERY_LIMIT=ENTRY_LIMIT+512
local RECOVERY_BUDGET=2*M.MAX_FILE
M.RETIRING=RETIRING
M.RECOVERY=RECOVERY

local function fs()
    local ok,lfs=pcall(require,'libs/libkoreader-lfs')
    if not ok then ok,lfs=pcall(require,'lfs') end
    return ok and lfs or nil
end
local function mode(lfs,path)
    return lfs.symlinkattributes and lfs.symlinkattributes(path) or lfs.attributes(path)
end
local function file_stamp(info)
    if info and info.mode=='file' and info.dev and info.ino then
        return ('%.0f:%.0f:%.0f:%.0f:%.0f'):format(info.dev,info.ino,info.size,info.modification,info.change)
    end
end
-- This receipt crosses the worker boundary as strings. The reader checks only
-- stat data when it is about to open an already verified EPUB.
local function open_snapshot(lfs,dir,path)
    local directory=mode(lfs,dir)
    if not directory or directory.mode~='directory' or not directory.dev or not directory.ino
        or mode(lfs,dir..'/'..RETIRING) then return nil end
    local archive=file_stamp(mode(lfs,path))
    local entry=file_stamp(mode(lfs,dir..'/entry.txt'))
    local receipt=file_stamp(mode(lfs,dir..'/receipt.txt'))
    local catalog=mode(lfs,dir..'/catalog.txt')
    if catalog then catalog=file_stamp(catalog) else catalog=false end
    if not archive or not entry or not receipt or catalog==nil then return nil end
    return {directory=('%.0f:%.0f'):format(directory.dev,directory.ino),
        archive=archive,entry=entry,receipt=receipt,catalog=catalog}
end
local function same_open(first,second)
    return type(first)=='table' and second and first.directory==second.directory and first.archive==second.archive
        and first.entry==second.entry and first.receipt==second.receipt and first.catalog==second.catalog
end
local function directory(lfs,parent,name)
    local path=parent..'/'..name
    local attr=mode(lfs,path)
    if not attr then lfs.mkdir(path);attr=mode(lfs,path) end
    if not attr or attr.mode~='directory' then return nil end
    return path
end
local function digest_file(lfs,path,current)
    local attr=mode(lfs,path)
    if not attr or attr.mode~='file' or attr.size<1 or attr.size>M.MAX_FILE then return nil end
    local file=io.open(path,'rb');if not file then return nil end
    local size,chain=0,Crypto.sha256_hex('native-direct-file-v1')
    while true do
        if current and not current() then file:close();return nil end
        local bytes,err=file:read(CHUNK)
        if err then file:close();return nil end
        if not bytes then break end
        size=size+#bytes
        if size>M.MAX_FILE then file:close();return nil end
        chain=Crypto.sha256_hex(chain..Crypto.sha256_hex(bytes))
    end
    if not file:close() or size~=attr.size then return nil end
    return size,Crypto.sha256_hex(chain..':'..tostring(size))
end
local function checked_identity(raw,book_id,version,text_digest)
    local identity=Identity.decode(raw)
    if identity and identity.book_id==book_id and identity.book_version==Identity.version(version)
        and identity.chapter_count==1 and raw:match('\ntext_digest=([a-f0-9]+)\n')==text_digest then return identity end
end
local function matches_source(opf,book_id,uid)
    return type(opf)=='string' and opf:find('<dc:source>'..Protocol.reader_url(book_id,uid)..'</dc:source>',1,true)~=nil
end
local function archive_identity(path,book_id,uid,version,text_digest,text_limit)
    local ok,result,opf,text=pcall(function()
        local wanted={[Identity.PATH]=Identity.MAX_BYTES,['OEBPS/content.opf']=1024*1024,[RENDER]=text_limit}
        local members=Archive.read(path,wanted)
        if members and matches_source(members['OEBPS/content.opf'],book_id,uid) then
            return checked_identity(members[Identity.PATH],book_id,version,text_digest),members['OEBPS/content.opf'],members[RENDER]
        end
    end)
    if ok and result then return result,opf,text end
end
local function archive_members(book,chapter,prepared,text_digest)
    local rendered=require('weread.lib.content').single_chapter_xhtml(book,chapter,prepared.xhtml)
    if #rendered>RENDER_LIMIT then return nil end
    local identity_member={maximum=Identity.MAX_BYTES}
    identity_member.validate=function(raw)
        local identity=checked_identity(raw,book.book_id,prepared.book_version,text_digest)
        identity_member.file_id=identity and identity.file_id
        return identity~=nil
    end
    local wanted={
        [Identity.PATH]=identity_member,
        ['OEBPS/content.opf']={maximum=1024*1024,validate=function(raw)
            return matches_source(raw,book.book_id,chapter.chapterUid)
        end},
        ['mimetype']={maximum=128,bytes='application/epub+zip'},
        [RENDER]={maximum=8*1024*1024,bytes=rendered},
        ['OEBPS/style.css']={maximum=8*1024*1024,bytes=prepared.css},
    }
    for _,asset in ipairs(prepared.assets) do
        if #asset.data>8*1024*1024 then return nil end
        wanted['OEBPS/'..asset.href]={maximum=8*1024*1024,bytes=asset.data}
    end
    return wanted,identity_member
end

local function verify_archive(lfs,path,wanted,expected_size,expected_digest)
    local stamp=file_stamp(mode(lfs,path))
    if not stamp then return nil end
    local size,digest=digest_file(lfs,path)
    if size and (not expected_size or size==expected_size and digest==expected_digest)
        and Archive.verify_members(path,wanted,true) and file_stamp(mode(lfs,path))==stamp then
        return {archive=stamp,size=size,digest=digest}
    end
end


local function sync_file(path)
    local file=io.open(path,'rb');if not file then return false end
    local called,synced=pcall(require('ffi/util').fsyncOpenedFile,file,true)
    local closed=file:close()
    return called and synced==true and closed==true
end

local function sync_directory(path)
    local called,synced=pcall(require('ffi/util').fsyncDirectory,path)
    return called and synced==true
end

local function publish_sidecar(path,bytes)
    local temp=path..'.part'
    local file=io.open(temp,'wb');if not file then return false end
    local written=file:write(bytes) and file:flush()
    local called,synced
    if written then called,synced=pcall(require('ffi/util').fsyncOpenedFile,file,true) end
    local closed=file:close()
    if written and called and synced==true and closed and os.rename(temp,path) then return true end
    os.remove(temp)
    return false
end

local function publish_receipt(dir,key,proof)
    return publish_sidecar(dir..'/receipt.txt',
        'native-direct-v1\ncontent='..key..'\nsize='..tostring(proof.size)..'\ndigest='..proof.digest..'\n')
end
local function safe_text(value)
    return type(value)=='string' and #value<=2048 and not value:find('[%z%c]')
        and Protocol.utf8_substr(value,#value)==value
end
local function hash(value)
    return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil
end
local function valid_source_files(files)
    if type(files)~='table' or #files<1 or #files>64 then return false end
    local seen,count,bytes={},0,0
    for index,file in pairs(files) do
        if not NativeProtocol.integer(index,1,#files) or type(file)~='string' or #file>1024
            or not safe_text(file) or file:sub(1,1)=='/' or file:find('\\',1,true) or file:find('//',1,true)
            or file:match('^[%a][%w+%.%-]*:') or not file:lower():match('%.x?html?$')
            or ('/'..file..'/'):find('/./',1,true) or ('/'..file..'/'):find('/../',1,true) or seen[file] then return false end
        seen[file]=true;count=count+1;bytes=bytes+#file+6
        if bytes>8192 then return false end
    end
    return count==#files
end
local function same_source_files(first,second)
    if first==second then return true end
    if not first or not second or #first~=#second then return false end
    for index,file in ipairs(first) do if second[index]~=file then return false end end
    return true
end
local function entry_payload(entry)
    local fields={entry.source_catalog_sha256 and 'native-direct-entry-v2' or 'native-direct-entry-v1',
        'owner='..entry.owner,'book='..entry.book_id,'chapter='..entry.chapter_uid,
        'version='..tostring(entry.book_version),'index='..(entry.chapter_idx and tostring(entry.chapter_idx) or '-'),
        'title='..entry.title,'missing='..tostring(entry.missing_images),'text='..entry.text_digest,
        'source='..entry.source_sha256}
    if entry.source_catalog_sha256 then
        fields[#fields+1]='source_catalog='..entry.source_catalog_sha256
        for _,file in ipairs(entry.source_files or {}) do fields[#fields+1]='file='..file end
    end
    fields[#fields+1]=''
    return table.concat(fields,'\n')
end
local function valid_entry(entry,book_id,account)
    return type(entry)=='table' and type(entry.book_id)=='string' and entry.book_id==book_id
        and hash(entry.owner) and (account==nil or type(account)=='string' and NativeProtocol.id(account)==account
            and entry.owner==Crypto.sha256_hex('native-direct-account\0'..account))
        and NativeProtocol.id(entry.book_id)==entry.book_id and type(entry.chapter_uid)=='string'
        and NativeProtocol.id(entry.chapter_uid)==entry.chapter_uid
        and NativeProtocol.integer(entry.book_version,0,2147483647)
        and (entry.chapter_idx==nil or NativeProtocol.integer(entry.chapter_idx,0,1000000))
        and safe_text(entry.title) and NativeProtocol.integer(entry.missing_images,0,64)
        and hash(entry.text_digest) and hash(entry.source_sha256) and hash(entry.key)
        and (entry.source_files==nil and entry.source_catalog_sha256==nil
            or hash(entry.source_catalog_sha256) and (entry.source_files==nil or valid_source_files(entry.source_files)))
        and NativeProtocol.integer(entry.copy,0,M.MAX_COPIES-1)
        and (entry.catalog_sha256==nil and entry.catalog_order==nil and entry.catalog_count==nil
                and entry.catalog_prev==nil and entry.catalog_next==nil
            or hash(entry.catalog_sha256) and NativeProtocol.integer(entry.catalog_count,1,20000)
                and NativeProtocol.integer(entry.catalog_order,1,entry.catalog_count)
                and (entry.catalog_order==1 and entry.catalog_prev==nil
                    or entry.catalog_order>1 and type(entry.catalog_prev)=='string'
                        and NativeProtocol.id(entry.catalog_prev)==entry.catalog_prev and entry.catalog_prev~=entry.chapter_uid)
                and (entry.catalog_order==entry.catalog_count and entry.catalog_next==nil
                    or entry.catalog_order<entry.catalog_count and type(entry.catalog_next)=='string'
                        and NativeProtocol.id(entry.catalog_next)==entry.catalog_next and entry.catalog_next~=entry.chapter_uid)
                and (not entry.catalog_prev or not entry.catalog_next or entry.catalog_prev~=entry.catalog_next))
end
M.valid_entry=valid_entry

-- Catalogue sidecars may be absent on older copies. Their content key still
-- binds the saved edition when both copies share it.
function M.same_edition(first,second)
    if first.book_id~=second.book_id or first.book_version~=second.book_version then return false end
    local catalog=first.source_catalog_sha256 or first.catalog_sha256
    local other=second.source_catalog_sha256 or second.catalog_sha256
    if first.catalog_sha256 and first.catalog_sha256~=catalog
        or second.catalog_sha256 and second.catalog_sha256~=other then return false end
    if catalog and other then return catalog==other end
    return first.key==second.key
end

local function read_file(lfs,path,limit)
    local attr=mode(lfs,path)
    if not attr or attr.mode~='file' or attr.size<1 or attr.size>limit then return nil end
    local file=io.open(path,'rb');if not file then return nil end
    local raw,err=file:read(limit+1);local closed=file:close()
    return not err and closed and raw and #raw==attr.size and raw or nil
end
-- Native-only bytes are a local draft aid, never proof of Web coordinates.
-- An interrupted write is rejected by its hash and never overwritten.
local RAW_SOURCE='native-source.txt'
local PLAIN_SOURCE='native-plain-source.txt'
M.PLAIN_SOURCE=PLAIN_SOURCE
local function save_raw(lfs,dir,entry,prepared,lease,current)
    local raw=prepared.source_raw
    local limit=require('weread.lib.source_coordinates').MAX_BYTES
    if not lease or not lease:owns() or not current() or type(raw)~='string' or #raw<1 or #raw>limit
        or Crypto.sha256_hex(raw)~=entry.source_sha256 then return end
    local path=dir..'/'..(prepared.source_is_text==true and PLAIN_SOURCE or RAW_SOURCE)
    if mode(lfs,path) then return end
    local ffi=require('ffi');require('ffi/posix_h')
    if ffi.os~='Linux' and ffi.os~='OSX' then return end
    local flags=require('bit').bor(ffi.C.O_WRONLY,ffi.C.O_CREAT,ffi.C.O_CLOEXEC,
        ffi.os=='OSX' and 0x800 or 0x80,ffi.os=='OSX' and 0x100 or 0x20000)
    local fd=tonumber(ffi.C.open(path,flags,ffi.cast('int',384)))
    if fd<0 then return end
    local offset=0
    while offset<#raw and lease:owns() and current() do
        local n=tonumber(ffi.C.write(fd,ffi.cast('const char*',raw)+offset,#raw-offset))
        if n>0 then offset=offset+n elseif n>=0 or ffi.errno()~=ffi.C.EINTR then break end
    end
    if offset==#raw then ffi.C.fsync(fd) end
    ffi.C.close(fd)
end
function M.read_raw_source(file,entry,format)
    if type(file)~='string' or type(entry)~='table' or not hash(entry.source_sha256) then return nil end
    if format~=nil and format~='txt' then return nil end
    local dir=file:match('^(.*)/[^/]+$');local lfs=fs()
    if not lfs or not dir then return nil end
    local parent=mode(lfs,dir)
    if not parent or parent.mode~='directory' then return nil end
    local name=format=='txt' and PLAIN_SOURCE or RAW_SOURCE
    local raw=read_file(lfs,dir..'/'..name,require('weread.lib.source_coordinates').MAX_BYTES)
    local after=mode(lfs,dir)
    if not after or after.mode~='directory' or after.dev~=parent.dev or after.ino~=parent.ino
        or not raw or Crypto.sha256_hex(raw)~=entry.source_sha256 then return nil end
    return raw
end
local function decode_entry(raw,key,copy,book_id,account,chapter_set)
    if not raw or #raw>ENTRY_LIMIT then return nil end
    local payload,checksum=raw:match('^(.-)entry_digest=([a-f0-9]+)\n$')
    if not payload or not hash(checksum) then return nil end
    local schema,owner,book,uid,version,index,title,missing,text_digest,source,extra=payload:match('^native%-direct%-entry%-v([12])\nowner=([a-f0-9]+)\nbook=([^\n]+)\nchapter=([^\n]+)\nversion=(%d+)\nindex=([^\n]+)\ntitle=([^\n]*)\nmissing=(%d+)\ntext=([a-f0-9]+)\nsource=([a-f0-9]+)\n(.*)$')
    if not book or not version or not missing or index~='-' and not index:match('^%d+$')
        or chapter_set and chapter_set[uid]~=true then return nil end
    if Crypto.sha256_hex(payload)~=checksum then return nil end
    local entry={owner=owner,book_id=book,chapter_uid=uid,book_version=tonumber(version),
        chapter_idx=index~='-' and tonumber(index) or nil,title=title,missing_images=tonumber(missing),
        text_digest=text_digest,source_sha256=source,key=key,copy=copy}
    if schema=='2' then
        local digest,files=extra:match('^source_catalog=([a-f0-9]+)\n(.*)$')
        if not hash(digest) then return nil end
        entry.source_catalog_sha256=digest
        if files~='' then
            entry.source_files={}
            for file in files:gmatch('file=([^\n]+)\n') do entry.source_files[#entry.source_files+1]=file end
        end
    end
    if not valid_entry(entry,book_id or entry.book_id,account) or entry_payload(entry)~=payload then return nil end
    return entry
end
local function read_entry(lfs,dir,key,copy,book_id,account)
    return decode_entry(read_file(lfs,dir..'/entry.txt',ENTRY_LIMIT),key,copy,book_id,account)
end
local function encoded_entry(entry)
    local payload=entry_payload(entry)
    return payload..'entry_digest='..Crypto.sha256_hex(payload)..'\n'
end

local function read_recovery(lfs,dir,key,copy,book_id,account,chapter_set)
    local raw=read_file(lfs,dir..'/'..RECOVERY,RECOVERY_LIMIT)
    local body,checksum
    if raw then body,checksum=raw:match('^(.-)recovery_digest=([a-f0-9]+)\n$') end
    if not body or not hash(checksum) or Crypto.sha256_hex(body)~=checksum then return end
    local saved_key,saved_copy,archive,encoded=body:match(
        '^native%-direct%-recovery%-v1\ncontent=([a-f0-9]+)\ncopy=(%d+)\narchive=([a-f0-9]+)\n(.+)$')
    if saved_key~=key or saved_copy~=tostring(copy) or not hash(archive) then return end
    local entry=decode_entry(encoded,key,copy,book_id,account,chapter_set)
    if entry then return entry,archive end
end

local function publish_recovery(lfs,dir,entry,archive)
    local path=dir..'/'..RECOVERY
    if mode(lfs,path) or mode(lfs,path..'.part') then return end
    local body=('native-direct-recovery-v1\ncontent=%s\ncopy=%d\narchive=%s\n'):format(entry.key,entry.copy,archive)
        ..encoded_entry(entry)
    if publish_sidecar(path,body..'recovery_digest='..Crypto.sha256_hex(body)..'\n') then
        sync_directory(dir)
    end
end
local function ref_payload(entry)
    return table.concat({'native-direct-catalog-v1','owner='..entry.owner,'book='..entry.book_id,
        'chapter='..entry.chapter_uid,'content='..entry.key,'catalog='..entry.catalog_sha256,
        'order='..tostring(entry.catalog_order),'count='..tostring(entry.catalog_count),
        'previous='..(entry.catalog_prev or '-'),'next='..(entry.catalog_next or '-'),''},'\n')
end
local function read_ref(lfs,dir,entry)
    local raw=read_file(lfs,dir..'/catalog.txt',1024)
    if not raw then return nil end
    local payload,digest=raw:match('^(.-)catalog_digest=([a-f0-9]+)\n$')
    if not payload or not hash(digest) or Crypto.sha256_hex(payload)~=digest then return nil end
    local owner,book,uid,key,catalog,order,count,previous,next_uid=payload:match('^native%-direct%-catalog%-v1\nowner=([a-f0-9]+)\nbook=([^\n]+)\nchapter=([^\n]+)\ncontent=([a-f0-9]+)\ncatalog=([a-f0-9]+)\norder=(%d+)\ncount=(%d+)\nprevious=([^\n]+)\nnext=([^\n]+)\n$')
    if owner~=entry.owner or book~=entry.book_id or uid~=entry.chapter_uid or key~=entry.key then return nil end
    local result={owner=owner,book_id=book,chapter_uid=uid,key=key,catalog_sha256=catalog,
        catalog_order=tonumber(order),catalog_count=tonumber(count),catalog_prev=previous~='-' and previous or nil,
        catalog_next=next_uid~='-' and next_uid or nil}
    if not hash(catalog) or not NativeProtocol.integer(result.catalog_count,1,20000)
        or not NativeProtocol.integer(result.catalog_order,1,result.catalog_count)
        or (result.catalog_order==1)~=(result.catalog_prev==nil)
        or (result.catalog_order==result.catalog_count)~=(result.catalog_next==nil)
        or result.catalog_prev and (NativeProtocol.id(result.catalog_prev)~=result.catalog_prev or result.catalog_prev==uid)
        or result.catalog_next and (NativeProtocol.id(result.catalog_next)~=result.catalog_next or result.catalog_next==uid)
        or result.catalog_prev and result.catalog_next and result.catalog_prev==result.catalog_next
        or ref_payload(result)~=payload then return nil end
    return result
end
local function attach_ref(entry,ref)
    if ref then
        entry.catalog_sha256,entry.catalog_order,entry.catalog_count=ref.catalog_sha256,ref.catalog_order,ref.catalog_count
        entry.catalog_prev,entry.catalog_next=ref.catalog_prev,ref.catalog_next
    end
    return entry
end
local function publish_ref(lfs,dir,entry)
    if not entry.catalog_sha256 then return true end
    local existing=read_ref(lfs,dir,entry)
    if existing then return ref_payload(existing)==ref_payload(entry) end
    if mode(lfs,dir..'/catalog.txt') or mode(lfs,dir..'/catalog.txt.part') then return false end
    local payload=ref_payload(entry)
    if not publish_sidecar(dir..'/catalog.txt',payload..'catalog_digest='..Crypto.sha256_hex(payload)..'\n') then return false end
    local saved=read_ref(lfs,dir,entry)
    return saved~=nil and ref_payload(saved)==payload
end
local function publish_entry(lfs,dir,entry,account,prepare)
    local existing=read_entry(lfs,dir,entry.key,entry.copy,entry.book_id,account)
    if existing then
        if existing.chapter_uid==entry.chapter_uid and existing.book_version==entry.book_version
            and existing.text_digest==entry.text_digest and existing.source_sha256==entry.source_sha256
            and existing.title==entry.title and existing.missing_images==entry.missing_images
            and (not existing.source_catalog_sha256 or existing.source_catalog_sha256==entry.source_catalog_sha256)
            and same_source_files(existing.source_files,entry.source_files) and prepare(true) then return existing end
        return nil
    end
    local path=dir..'/entry.txt'
    if mode(lfs,path) or mode(lfs,path..'.part') or not prepare(false) then return false end
    local payload=entry_payload(entry)
    if not publish_sidecar(path,encoded_entry(entry)) then return false end
    if not sync_directory(dir) then os.remove(path);return false end
    local saved=read_entry(lfs,dir,entry.key,entry.copy,entry.book_id,account)
    return saved and entry_payload(saved)==payload and saved or nil
end

local function published_copy(lfs,dir,path,proof,reused,saved,reference,file_id,account)
    local snapshot=open_snapshot(lfs,dir,path)
    if not snapshot or snapshot.archive~=proof.archive or snapshot.receipt~=proof.receipt then return nil,'storage' end
    local checked=read_entry(lfs,dir,saved.key,saved.copy,saved.book_id,account)
    if not checked or entry_payload(checked)~=entry_payload(saved) then return nil,'storage' end
    if reference.catalog_sha256 then
        local ref=read_ref(lfs,dir,checked)
        if not ref or ref_payload(ref)~=ref_payload(reference) then return nil,'storage' end
    end
    if not same_open(snapshot,open_snapshot(lfs,dir,path)) then return nil,'storage' end
    saved.file_id=file_id
    return {path=path,reused=reused,book_version=saved.book_version,source_sha256=saved.source_sha256,
        missing_images=saved.missing_images,file_id=file_id,saved_entry=attach_ref(saved,reference),open_snapshot=snapshot}
end
local function owned_account_dir(settings,root,owner)
    local lfs=fs()
    if not lfs then return nil end
    local account_dir=root..'/'..owner
    for _,path in ipairs({settings.data_dir,root,account_dir}) do
        local attr=mode(lfs,path)
        if not attr or attr.mode~='directory' then return nil end
    end
    return lfs,account_dir
end
local function owned_book_dir(settings,root,owner,book_hash)
    local lfs,account_dir=owned_account_dir(settings,root,owner)
    if not lfs then return nil end
    local book_dir=account_dir..'/'..book_hash
    local attr=mode(lfs,book_dir)
    if attr and attr.mode=='directory' then return lfs,book_dir end
end
local function existing_book_dir(settings,account,book_id)
    local root=Path.root(settings)
    if not root or type(account)~='string' or NativeProtocol.id(account)~=account
        or type(book_id)~='string' or NativeProtocol.id(book_id)~=book_id then return nil end
    return owned_book_dir(settings,root,Crypto.sha256_hex('native-direct-account\0'..account),
        Crypto.sha256_hex('native-direct-book\0'..book_id))
end
function M.book_directory(settings,account,book_id)
    local _,path=existing_book_dir(settings,account,book_id)
    return path
end
function M.acquire(settings,account,book_id)
    local _,path=existing_book_dir(settings,account,book_id)
    if not path then return nil,'absent' end
    return require('weread.lib.file_lease').open(path..'/'..OPERATION,{create=true,empty=true})
end
local function name_of(entry)
    return entry.key..(entry.copy==0 and '' or '-'..tostring(entry.copy))
end
local function filename(book_id,uid)
    return 'wr-chapter-'..Crypto.sha256_hex(book_id..'\0'..uid)..'.epub'
end

local function open_current(lfs,book_dir,book_id,entry,opened)
    local dir=book_dir..'/'..name_of(entry)
    local path=dir..'/'..filename(book_id,entry.chapter_uid)
    return opened.path==path and same_open(opened.open_snapshot,open_snapshot(lfs,dir,path))
end

function M.open_current(settings,account,entry,opened)
    local book_id=type(entry)=='table' and entry.book_id
    if not book_id or not valid_entry(entry,book_id,account) or type(opened)~='table' then return false end
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    return lfs~=nil and open_current(lfs,book_dir,book_id,entry,opened)
end
local function is_chapter_file(attr)
    return attr and attr.mode=='file' and attr.size>0 and attr.size<=M.MAX_FILE
end

local function matching_receipt(lfs,dir,key)
    local receipt=read_file(lfs,dir..'/receipt.txt',256)
    local saved,size,digest
    if receipt then saved,size,digest=receipt:match('^native%-direct%-v1\ncontent=([a-f0-9]+)\nsize=(%d+)\ndigest=([a-f0-9]+)\n$') end
    local bytes=tonumber(size)
    if saved==key and NativeProtocol.integer(bytes,1,M.MAX_FILE) and tostring(bytes)==size and hash(digest) then
        return bytes,digest
    end
end

local function verified(lfs,dir,path,key,wanted)
    local receipt_path=dir..'/receipt.txt'
    local stamp=file_stamp(mode(lfs,receipt_path))
    if not stamp then return end
    local size,digest=matching_receipt(lfs,dir,key)
    if not size then return end
    local proof=verify_archive(lfs,path,wanted,size,digest)
    if proof and file_stamp(mode(lfs,receipt_path))==stamp then
        proof.receipt=stamp
        return proof
    end
end

local function recovery_context(settings,current,accept)
    return {settings=settings,current=current,remaining=RECOVERY_BUDGET,copies=32,recent={},accept=accept}
end

local function index_bytes(lfs,path,info)
    if not file_stamp(info) or info.size>ENTRY_LIMIT or info.nlink and info.nlink~=1 then return nil end
    local file=require('weread.lib.personal_upload_file').open{path=path,identity=info}
    if not file then return nil end
    local ok,raw=pcall(file.read,file,ENTRY_LIMIT+1)
    file:close()
    raw=raw or ''
    local after=mode(lfs,path)
    if ok and #raw==info.size and file_stamp(after)==file_stamp(info)
        and (not after.nlink or after.nlink==1) then return raw end
end

-- A complete prior staging file can be reused after a shutdown. Keep
-- unknown or partial occupants and cap both backup and staging slots.
local function recovery_file(lfs,dir,prefix,suffix,raw,current)
    local Lease=require('weread.lib.file_lease')
    for index=1,REPAIR_SLOTS do
        if not current() then return nil end
        local path=dir..'/'..prefix..index..suffix
        local info=mode(lfs,path)
        if not info then
            local created=Lease.open(path,{create=true,exclusive=true})
            if created then
                if created:write(raw) then return created,true end
                created:remove()
                created:release()
                return nil
            end
        elseif info.mode=='file' and info.size==#raw and (not info.nlink or info.nlink==1) then
            local existing=Lease.open(path)
            if existing then
                if existing:read(ENTRY_LIMIT)==raw and sync_file(path) and existing:read(ENTRY_LIMIT)==raw then
                    return existing
                end
                existing:release()
            end
        end
    end
end

local function replace_corrupt_entry(lfs,dir,index,previous,raw,entry,account,current)
    local backup=recovery_file(lfs,dir,'entry-corrupt-','.txt',raw,current)
    if not backup then return nil end
    local staged,created,replaced
    local encoded=encoded_entry(entry)
    local ok,saved=pcall(function()
        if not sync_directory(dir) or not current() then return nil end
        staged,created=recovery_file(lfs,dir,'entry-repair-','.txt.part',encoded,current)
        if not staged or staged:read(ENTRY_LIMIT)~=encoded or backup:read(ENTRY_LIMIT)~=raw
            or index_bytes(lfs,index,previous)~=raw or not current() then return nil end
        replaced=os.rename(staged.path,index)
        if not replaced or not sync_directory(dir) then return nil end
        local actual=read_entry(lfs,dir,entry.key,entry.copy,entry.book_id,account)
        return actual and entry_payload(actual)==entry_payload(entry) and actual or nil
    end)
    if staged then
        if created and not replaced and staged:read(ENTRY_LIMIT)==encoded then staged:remove() end
        staged:release()
    end
    backup:release()
    return ok and saved or nil
end

local function legacy_recovery(lfs,book_dir,dir,book_id,account,key,copy,repair)
    if not book_id then
        local catalog=read_file(lfs,dir..'/catalog.txt',1024)
        book_id=catalog and catalog:match('\nbook=([^\n]+)\n')
    end
    if not book_id or NativeProtocol.id(book_id)~=book_id or type(repair.settings.get_book)~='function'
        or book_dir:match('[^/]+$')~=Crypto.sha256_hex('native-direct-book\0'..book_id) then return end
    local entry=repair.recent[book_id]
    if entry==nil then
        local book=repair.settings:get_book(book_id)
        local owner=Crypto.sha256_hex('weread-library:'..account):sub(1,20)
        local saved=type(book)=='table' and book.native_home_resume
        entry=false
        if type(saved)=='table' and type(saved.at)=='number' and saved.at==book.home_recent_at
            and tostring(book.book_id or book.bookId)==book_id
            and (book.bookId==nil or tostring(book.bookId)==book_id)
            and book.home_recent_account==owner and (not book._library_account_key or book._library_account_key==owner)
            and valid_entry(saved.entry,book_id,account) and hash(saved.entry.file_id) then
            entry=saved.entry
        end
        repair.recent[book_id]=entry
    end
    if entry and entry.key==key and entry.copy==copy then return entry end
end

local function repair_entry(lfs,book_dir,dir,key,copy,book_id,account,repair,chapter_set)
    local index,receipt,recovery=dir..'/entry.txt',dir..'/receipt.txt',dir..'/'..RECOVERY
    local check_limit=repair.report or repair.watch_limit
    if mode(lfs,index..'.part') or not check_limit and repair.copies==0 or repair.current()~=true then return end
    local previous=mode(lfs,index)
    local raw,index_stamp
    if previous then
        raw=index_bytes(lfs,index,previous)
        if raw==nil then return end
        -- A valid checksum can belong to another book, account, or filter.
        -- Unknown schema versions can belong to a newer plugin.
        local schema=raw:match('^native%-direct%-entry%-v(%d+)')
        local payload,checksum=raw:match('^(.-)entry_digest=([a-f0-9]+)\n$')
        if schema and schema~='1' and schema~='2'
            or payload and hash(checksum) and Crypto.sha256_hex(payload)==checksum then return end
        index_stamp=file_stamp(previous)
    end
    local receipt_stamp=file_stamp(mode(lfs,receipt))
    local size,digest=matching_receipt(lfs,dir,key)
    if not receipt_stamp or not size or not check_limit and size>repair.remaining then return end
    local recovery_info=mode(lfs,recovery)
    local recovery_stamp=file_stamp(recovery_info)
    local entry
    if recovery_info then
        local bound
        entry,bound=read_recovery(lfs,dir,key,copy,book_id,account,chapter_set)
        if not recovery_stamp or bound~=digest then return end
    else
        entry=legacy_recovery(lfs,book_dir,dir,book_id,account,key,copy,repair)
    end
    if not entry or chapter_set and chapter_set[entry.chapter_uid]~=true
        or book_dir:match('[^/]+$')~=Crypto.sha256_hex('native-direct-book\0'..entry.book_id) then return end
    -- Classify a proven unrelated copy before spending the archive verification
    -- budget or reporting that the active edition could not be fully searched.
    if repair.accept then
        local accepted=repair.accept(entry,dir)
        if not accepted then return nil,accepted==false end
    end
    local exhausted=repair.copies==0 or size>repair.remaining
    if exhausted and not repair.watch_limit then return end
    local path=dir..'/'..filename(entry.book_id,entry.chapter_uid)
    local file=mode(lfs,path)
    local archive_stamp=file_stamp(file)
    local slot_directory=mode(lfs,dir)
    if not archive_stamp or file.size~=size or not slot_directory or slot_directory.mode~='directory' then return end
    if exhausted then repair.deferred=true;return end
    local lease=M.acquire(repair.settings,account,entry.book_id)
    if not lease then return end
    local function current()
        local fresh=mode(lfs,dir)
        local now_recovery=mode(lfs,recovery)
        local now_index=mode(lfs,index)
        return repair.current()==true and lease:owns() and fresh and fresh.mode=='directory'
            and fresh.dev==slot_directory.dev and fresh.ino==slot_directory.ino
            and not mode(lfs,dir..'/'..RETIRING) and not mode(lfs,index..'.part')
            and (index_stamp and file_stamp(now_index)==index_stamp or not previous and not now_index)
            and file_stamp(mode(lfs,path))==archive_stamp and file_stamp(mode(lfs,receipt))==receipt_stamp
            and (recovery_info and file_stamp(now_recovery)==recovery_stamp or not recovery_info and not now_recovery)
    end
    local ok,saved=pcall(function()
        if not current() then return end
        repair.remaining=repair.remaining-size
        repair.copies=repair.copies-1
        local actual_bytes,actual_digest=digest_file(lfs,path,repair.current)
        if actual_bytes~=size or actual_digest~=digest then return end
        local identity=archive_identity(path,entry.book_id,entry.chapter_uid,entry.book_version,entry.text_digest)
        if not identity or entry.file_id and identity.file_id~=entry.file_id
            or repair.file_id and identity.file_id~=repair.file_id or not current() then return end
        if previous then
            if not sync_file(path) or not sync_file(receipt) or not current() then return end
            return replace_corrupt_entry(lfs,dir,index,previous,raw,entry,account,current)
        end
        return publish_entry(lfs,dir,entry,account,function()
            return current() and sync_file(path) and sync_file(receipt) and sync_directory(dir) and current()
        end)
    end)
    lease:release()
    return ok and saved or nil
end

-- Cleanup keeps unknown sidecars intact. Recognize only a recovery record
-- bound to this published entry and receipt.
function M.recovery_matches(settings,account,entry)
    if type(entry)~='table' or not valid_entry(entry,entry.book_id,account) then return false end
    local lfs,parent=existing_book_dir(settings,account,entry.book_id)
    if not lfs then return false end
    local dir=parent..'/'..name_of(entry)
    local recovered,archive=read_recovery(lfs,dir,entry.key,entry.copy,entry.book_id,account)
    local _,digest=matching_receipt(lfs,dir,entry.key)
    return recovered~=nil and archive==digest and entry_payload(recovered)==entry_payload(entry)
end

-- A bounded, account-scoped hint for shelf badges and filters. It is not an
-- opening receipt: selected chapters still pass the complete Cache.open check.
local function presence_path(book_dir)
    local parent,book_hash=book_dir:match('^(.*)/([^/]+)$')
    return parent and hash(book_hash) and parent..'/.native-presence-'..book_hash or nil,parent
end
local function receipt_matches_file(lfs,dir,entry,file)
    if not is_chapter_file(file) then return false end
    return matching_receipt(lfs,dir,entry.key)==file.size
end
local function candidate_present(lfs,book_dir,entry)
    local dir=book_dir..'/'..name_of(entry)
    local attr=mode(lfs,dir)
    if not attr or attr.mode~='directory' then return false end
    if mode(lfs,dir..'/'..RETIRING) then return false end
    local file=mode(lfs,dir..'/'..filename(entry.book_id,entry.chapter_uid))
    return receipt_matches_file(lfs,dir,entry,file)
end
local function presence_copy(lfs,book_dir)
    local marker=presence_path(book_dir)
    local raw=marker and read_file(lfs,marker,256)
    local key,copy
    if raw then key,copy=raw:match('^native%-presence%-v1\nkey=([a-f0-9]+)\ncopy=(%d+)\n$') end
    local numeric=copy and tonumber(copy)
    if hash(key) and NativeProtocol.integer(numeric,0,M.MAX_COPIES-1) and tostring(numeric)==copy then return key,numeric end
end
local function presence_entry(lfs,book_dir,book_id,account,key,copy)
    if not key then return nil end
    local dir=book_dir..'/'..key..(copy==0 and '' or '-'..tostring(copy))
    local attr=mode(lfs,dir)
    local entry=attr and attr.mode=='directory' and read_entry(lfs,dir,key,copy,book_id,account)
    if entry and candidate_present(lfs,book_dir,entry) then return entry end
end
local function marker_present(lfs,book_dir,book_id,account,verified_entry)
    local key,copy=presence_copy(lfs,book_dir)
    if verified_entry and key==verified_entry.key and copy==verified_entry.copy then return true end
    return presence_entry(lfs,book_dir,book_id,account,key,copy)~=nil
end
local function save_presence_unsafe(settings,account,book_id,entry,current)
    if type(current)~='function' or current()~=true or not valid_entry(entry,book_id,account) then return false end
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if not lfs then return false end
    local marker,parent=presence_path(book_dir)
    local owner=parent and mode(lfs,parent)
    if not marker or not owner or owner.mode~='directory' then return false end
    local ok,output=pcall(function() return require('weread.lib.notes_export_file').create(parent,'native-presence','json') end)
    if not ok or not output then return false end
    local raw='native-presence-v1\nkey='..entry.key..'\ncopy='..tostring(entry.copy)..'\n'
    local complete=false
    local wrote,result=pcall(function()
        local written=output:write(raw) and output:accept(#raw)
        local fresh=mode(lfs,parent)
        if not written or current()~=true or not fresh or fresh.mode~='directory'
            or fresh.dev~=owner.dev or fresh.ino~=owner.ino or not output:owns() then return false end
        complete=os.rename(output.path,marker)==true
        return complete
    end)
    if not complete then pcall(output.abort,output) end
    return wrote and result==true
end
local function save_presence(...)
    local ok,result=pcall(save_presence_unsafe,...)
    return ok and result==true
end

local function read_list_entry(lfs,book_dir,name,book_id,account,selected_file,chapter_set,repair)
    local key,suffix=name:match('^([a-f0-9]+)%-(%d+)$')
    if not key then key=name;suffix='0' end
    local copy=tonumber(suffix)
    if not hash(key) or not copy or tostring(copy)~=suffix or copy>=M.MAX_COPIES
        or copy==0 and name~=key then return nil end
    local dir=book_dir..'/'..name
    local attr=mode(lfs,dir)
    -- The filename can rule out unrelated copies, but the entry must still
    -- identify the requested chapter.
    if not attr or attr.mode~='directory'
        or selected_file and not is_chapter_file(mode(lfs,dir..selected_file))
        or mode(lfs,dir..'/'..RETIRING) then return nil end
    local entry=read_entry(lfs,dir,key,copy,book_id,account)
    if entry and chapter_set and chapter_set[entry.chapter_uid]~=true then return nil end
    if not entry and repair then
        local unrelated
        entry,unrelated=repair_entry(lfs,book_dir,dir,key,copy,book_id,account,repair,chapter_set)
        if repair.report and not entry and not unrelated
            and (mode(lfs,dir..'/receipt.txt') or mode(lfs,dir..'/'..RECOVERY)) then repair.incomplete=true end
    end
    return entry,dir
end

-- Downloaded books only need one usable copy. Check the directory limit
-- before reading entries, then stop at the first match without loading its catalog.
local function find_presence(lfs,book_dir,account,book_id,current,book_hash,repair)
    local ok,entry=pcall(function()
        if current()~=true then return false end
        local names={}
        for name in lfs.dir(book_dir) do
            if name~='.' and name~='..' and name~=OPERATION then
                if #names>=M.MAX_ENTRIES then return false end
                names[#names+1]=name
                if #names%32==0 and current()~=true then return false end
            end
        end
        if current()~=true then return false end
        local unindexed=repair and {}
        local function first_usable(candidates,recover)
            for index,name in ipairs(candidates) do
                if index%32==0 and current()~=true then return end
                local entry,dir=read_list_entry(lfs,book_dir,name,book_id,account,nil,nil,recover)
                if entry and (not book_hash or Crypto.sha256_hex('native-direct-book\0'..entry.book_id)==book_hash)
                    and candidate_present(lfs,book_dir,entry) then return entry end
                if unindexed and not recover and dir and not entry then unindexed[#unindexed+1]=name end
                if recover and recover.deferred and recover.copies==0 then return end
            end
        end
        -- A usable indexed chapter already establishes the download status.
        -- Save the shared recovery budget for books with no usable index.
        local indexed=first_usable(names)
        if indexed or not unindexed or current()~=true then return indexed end
        return first_usable(unindexed,repair)
    end)
    return ok and entry or nil
end

local function repair_presence(lfs,book_dir,settings,account,book_id,current,repair)
    local entry=find_presence(lfs,book_dir,account,book_id,current,nil,repair)
    if not entry then return end
    save_presence(settings,account,book_id,entry,current)
    if current()==true then return entry end
end

-- The second result identifies an account-owned directory that a background
-- inventory can check. Visible shelf rows only read the existing marker.
function M.present(settings,account,book_id,repair_current,allow_read)
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if not lfs or allow_read and allow_read()~=true then return false end
    if marker_present(lfs,book_dir,book_id,account) then return true end
    if type(repair_current)~='function' then return false,true end
    local repair=recovery_context(settings,repair_current)
    return repair_presence(lfs,book_dir,settings,account,book_id,repair_current,repair)~=nil,true
end

local function presence_snapshot(lfs,book_dir,entry)
    local dir=book_dir..'/'..name_of(entry)
    return open_snapshot(lfs,dir,dir..'/'..filename(entry.book_id,entry.chapter_uid))
end

function M.presence_recovery(settings,account,current)
    local repair=recovery_context(settings,current)
    return function(book_id)
        local lfs,book_dir=existing_book_dir(settings,account,book_id)
        if not lfs or current()~=true then return end
        local key,copy=presence_copy(lfs,book_dir)
        local entry=presence_entry(lfs,book_dir,book_id,account,key,copy)
            or repair_presence(lfs,book_dir,settings,account,book_id,current,repair)
        if not entry or current()~=true then return end
        local snapshot=presence_snapshot(lfs,book_dir,entry)
        if snapshot then return {key=entry.key,copy=entry.copy,chapter_uid=entry.chapter_uid,snapshot=snapshot} end
    end
end

-- The presence marker is a disposable shortcut. A worker can still prove
-- which indexed copy it inspected when the marker is unavailable.
function M.matches_presence(settings,account,book_id,proof,current)
    if type(proof)~='table' or not hash(proof.key) or not NativeProtocol.integer(proof.copy,0,M.MAX_COPIES-1)
        or type(proof.chapter_uid)~='string' or NativeProtocol.id(proof.chapter_uid)~=proof.chapter_uid then return false end
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if not lfs or current()~=true then return false end
    local entry=presence_entry(lfs,book_dir,book_id,account,proof.key,proof.copy)
    if not entry or entry.chapter_uid~=proof.chapter_uid then return false end
    return same_open(proof.snapshot,presence_snapshot(lfs,book_dir,entry)) and current()==true or false
end

-- Return one candidate per account-owned directory. A full inventory also
-- repairs missing presence markers. The second result distinguishes an empty
-- inventory from a scan that could not finish. The third reports book
-- candidates whose index repair reached this scan's verification budget.
function M.list_books(settings,account,known,current)
    local root=Path.root(settings)
    if not root or type(account)~='string' or NativeProtocol.id(account)~=account
        or known~=nil and type(known)~='table' or type(current)~='function' or current()~=true then return {},false end
    local lfs,account_dir=owned_account_dir(settings,root,Crypto.sha256_hex('native-direct-account\0'..account))
    if not lfs then return {},true end
    local excluded={}
    for id in pairs(known or {}) do excluded[Crypto.sha256_hex('native-direct-book\0'..id)]=true end
    local repair=recovery_context(settings,current)
    local ok,entries,deferred=pcall(function()
        local names={}
        local visited=0
        for name in lfs.dir(account_dir) do
            visited=visited+1
            if visited>M.MAX_BOOKS*3 or visited%32==0 and current()~=true then return nil end
            if hash(name) and not excluded[name] then
                if #names>=M.MAX_BOOKS then return nil end
                names[#names+1]=name
            end
        end
        local rows,more={},false
        for index,book_hash in ipairs(names) do
            if index%32==0 and current()~=true then return nil end
            local book_dir=account_dir..'/'..book_hash
            local attr=mode(lfs,book_dir)
            if attr and attr.mode=='directory' then
                local key,copy=presence_copy(lfs,book_dir)
                local entry=presence_entry(lfs,book_dir,nil,account,key,copy)
                if not entry or Crypto.sha256_hex('native-direct-book\0'..entry.book_id)~=book_hash then
                    repair.watch_limit,repair.deferred=not more,nil
                    entry=find_presence(lfs,book_dir,account,nil,current,book_hash,repair)
                    if not entry and repair.deferred then more=true end
                    if entry and not known then save_presence(settings,account,entry.book_id,entry,current) end
                end
                if entry then rows[#rows+1]=entry end
            end
        end
        if current()==true then return rows,more end
    end)
    return ok and entries or {},ok and entries~=nil,ok and entries~=nil and deferred==true
end

local function display_field(opf,field)
    return Protocol.xml_display_text(opf:match('<dc:'..field..'>([^<]*)</dc:'..field..'>'))
end

function M.book_metadata(settings,account,entry,current)
    if type(entry)~='table' or not valid_entry(entry,entry.book_id,account)
        or type(current)~='function' or current()~=true then return nil end
    local lfs,book_dir=existing_book_dir(settings,account,entry.book_id)
    if not lfs or not candidate_present(lfs,book_dir,entry) then return nil end
    local path=book_dir..'/'..name_of(entry)..'/'..filename(entry.book_id,entry.chapter_uid)
    local _,opf=archive_identity(path,entry.book_id,entry.chapter_uid,entry.book_version,entry.text_digest)
    if not opf or current()~=true then return nil end
    return {bookId=entry.book_id,title=display_field(opf,'title'),author=display_field(opf,'creator')}
end

local function scan_list_entries(lfs,book_dir,account,book_id,current,selected_file,chapter_set,visit,repair)
    if type(current)~='function' or current()~=true then return false end
    local count=0
    for name in lfs.dir(book_dir) do
        if name~='.' and name~='..' and name~=OPERATION then
            count=count+1
            if count>M.MAX_ENTRIES or count%32==0 and current()~=true then return false end
            local entry,dir=read_list_entry(lfs,book_dir,name,book_id,account,selected_file,chapter_set,repair)
            if entry then visit(entry,dir) end
        end
    end
    return current()==true
end

function M.link_catalog(settings,account,source,current)
    local book_id=source.book_id
    if not valid_entry(source,book_id,account) or not source.source_files then return end
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if not lfs then return end
    local chapters,by_uid={},{}
    local source_seen=false
    local function same_manifest(entry)
        return entry.source_files and entry.book_version==source.book_version
            and entry.source_catalog_sha256==source.source_catalog_sha256
    end
    local function is_source(entry)
        return entry.key==source.key and entry.copy==source.copy and entry_payload(entry)==entry_payload(source)
    end
    -- A missing row can hide both a destination and a conflicting path
    -- claim. Reconstruct only entries from the source's verified catalog.
    local repair=recovery_context(settings,current,function(entry)
        return same_manifest(entry) and (entry.chapter_uid~=source.chapter_uid or is_source(entry))
    end)
    local ok,complete=pcall(scan_list_entries,lfs,book_dir,account,book_id,current,nil,nil,function(entry)
        if not same_manifest(entry) or not candidate_present(lfs,book_dir,entry) then return end
        local uid=entry.chapter_uid
        if uid==source.chapter_uid then
            if is_source(entry) then source_seen=true end
            return
        end
        local previous=by_uid[uid]
        if not previous then
            local files={}
            for index,file in ipairs(entry.source_files) do files[index]=file end
            previous={chapterUid=uid,files=files,copies={entry}}
            by_uid[uid]=previous;chapters[#chapters+1]=previous
        elseif not same_source_files(previous.files,entry.source_files) then
            -- Retain conflicting claims so a different UID cannot take their paths.
            if not previous.conflict then
                previous.conflict={}
                for _,file in ipairs(previous.files) do previous.conflict[file]=true end
            end
            previous.copies=nil
            for _,file in ipairs(entry.source_files) do
                if not previous.conflict[file] then
                    previous.files[#previous.files+1]=file;previous.conflict[file]=true
                end
            end
        elseif previous.copies then
            previous.copies[#previous.copies+1]=entry
        end
    end,repair)
    if not ok or not complete or not source_seen or #chapters==0 then return end
    chapters[#chapters+1]={chapterUid=source.chapter_uid,files=source.source_files}
    return chapters,function(uid)
        local row=by_uid[uid]
        if not row or not row.copies then return {} end
        table.sort(row.copies,function(a,b)
            if a.missing_images~=b.missing_images then return a.missing_images<b.missing_images end
            if a.key~=b.key then return a.key<b.key end
            return a.copy<b.copy
        end)
        for _,entry in ipairs(row.copies) do attach_ref(entry,read_ref(lfs,book_dir..'/'..name_of(entry),entry)) end
        return row.copies
    end
end

-- Catalog badges only need chapter IDs and a matching receipt and file size.
-- Do not load outline data, change the presence marker or open EPUB content.
function M.saved_chapter_ids(settings,account,book_id,current)
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if not lfs then return {} end
    local ids,seen={},{}
    local ok,complete=pcall(scan_list_entries,lfs,book_dir,account,book_id,current,nil,nil,function(entry)
        local uid=entry.chapter_uid
        if not seen[uid] and candidate_present(lfs,book_dir,entry) then
            seen[uid]=true;ids[#ids+1]=uid
        end
    end)
    return ok and complete and ids or nil
end

-- List bounded metadata only; a selected file is fully checked by open(). A
-- full listing also returns whether it found a copy, even if its marker failed to save.
-- A missing publication marker can be rebuilt after archive verification.
-- A single chapter uses its filename; a set is matched against entry records.
-- Filters for a download task use the catalog reference and require a receipt
-- with the matching file size before showing a saved chapter.
-- Callers can restrict recovery using the indexed identity and catalog reference.
function M.list(settings,account,book_id,current,selection,matches,repair_options)
    local chapter_uid=type(selection)=='string' and selection
    local chapter_set=type(selection)=='table' and selection
    if selection~=nil and not chapter_set and (not chapter_uid or NativeProtocol.id(chapter_uid)~=chapter_uid) then
        return nil
    end
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if not lfs then return {} end
    local selected_file=chapter_uid and '/'..filename(book_id,chapter_uid)
    local repair_matches=repair_options and repair_options.matches
    local repair=recovery_context(settings,current,repair_matches and function(entry,dir)
        local ref=read_ref(lfs,dir,entry)
        return repair_matches(entry,ref and ref.catalog_sha256,ref)
    end)
    repair.report=repair_options~=nil
    local ok,result,available,incomplete=pcall(function()
        local rows={}
        local complete=scan_list_entries(lfs,book_dir,account,book_id,current,selected_file,chapter_set,function(entry,dir)
            if not chapter_uid or entry.chapter_uid==chapter_uid then
                local file=mode(lfs,dir..(selected_file or '/'..filename(book_id,entry.chapter_uid)))
                if is_chapter_file(file) then
                    attach_ref(entry,read_ref(lfs,dir,entry))
                    if not matches or matches(entry) and receipt_matches_file(lfs,dir,entry,file) then rows[#rows+1]=entry end
                end
            end
        end,repair)
        if not complete then return nil end
        table.sort(rows,function(a,b)
            if matches and a.catalog_order~=b.catalog_order then return (a.catalog_order or math.huge)<(b.catalog_order or math.huge) end
            if a.chapter_idx~=b.chapter_idx then return (a.chapter_idx or 1000001)<(b.chapter_idx or 1000001) end
            if a.title~=b.title then return a.title<b.title end
            if a.chapter_uid~=b.chapter_uid then return a.chapter_uid<b.chapter_uid end
            if a.book_version~=b.book_version then return a.book_version>b.book_version end
            if a.key~=b.key then return a.key<b.key end
            return a.copy<b.copy
        end)
        -- A full listing can repair the badge from any usable chapter.
        -- Opening a verified result can also repair its presence marker.
        local present
        if selection==nil and not matches then
            present=M.present(settings,account,book_id)
            if not present then
                if current()~=true then return nil end
                for index,entry in ipairs(rows) do
                    if index%32==0 and current()~=true then return nil end
                    if candidate_present(lfs,book_dir,entry) then
                        present=true;save_presence(settings,account,book_id,entry,current);break
                    end
                end
            end
        end
        if current()~=true then return nil end
        return rows,present,repair.incomplete
    end)
    if ok then return result,available,incomplete end
end

local function reserved_room(capacity,lfs,book_dir)
    if capacity.book_dir~=book_dir or not capacity.lease:owns() then return nil end
    local owner=mode(lfs,book_dir)
    if owner and owner.mode=='directory' and owner.dev==capacity.dev and owner.ino==capacity.ino then
        return capacity.room
    end
end

-- Count every directory entry, including damaged copies and staging files.
function M.remaining(settings,account,book_id,current,capacity)
    if type(current)~='function' or current()~=true then return nil end
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if capacity then return reserved_room(capacity,lfs,book_dir) end
    if not lfs then return M.MAX_ENTRIES end
    local ok,count=pcall(function()
        local total=0
        for name in lfs.dir(book_dir) do
            if name~='.' and name~='..' and name~=OPERATION then
                total=total+1
                if total>M.MAX_ENTRIES then return nil end
                -- A capacity scan reads names only. Check authorization at
                -- intervals and before returning the count to the downloader.
                if total%32==0 and current()~=true then return nil end
            end
        end
        return current()==true and total or nil
    end)
    return ok and count and M.MAX_ENTRIES-count or nil
end

-- The batch owns the same lease used by individual saves and cleanup.
-- Count once after acquiring it, then charge each newly created slot.
function M.begin_capacity(settings,account,book_id,current)
    local lease,reason=M.acquire(settings,account,book_id)
    if not lease then return nil,reason end
    local ok,capacity=pcall(function()
        local lfs,book_dir=existing_book_dir(settings,account,book_id)
        if not lfs or lease.path~=book_dir..'/'..OPERATION then return nil end
        local owner=mode(lfs,book_dir)
        if not owner or owner.mode~='directory' then return nil end
        local scope={book_dir=book_dir,lease=lease,dev=owner.dev,ino=owner.ino}
        scope.room=M.remaining(settings,account,book_id,current)
        if reserved_room(scope,lfs,book_dir)~=nil then return scope end
    end)
    if ok and capacity then return capacity end
    lease:release()
    return nil,'unavailable'
end

local function receipt_digest(lfs,dir,path,entry)
    local size,digest=matching_receipt(lfs,dir,entry.key)
    if not size then return nil end
    local actual_size,actual_digest=digest_file(lfs,path)
    if actual_size==size and actual_digest==digest then return digest end
end

local function same_file(first,actual)
    return first and actual and first.mode=='file' and actual.mode=='file' and first.dev~=nil and first.ino~=nil
        and actual.dev==first.dev and actual.ino==first.ino and actual.size==first.size
        and actual.modification==first.modification and actual.change==first.change
end

-- The caller supplies the entry read from this exact account directory.
local function verify_open(settings,account,lfs,book_dir,dir,entry,current,text_limit,read_only)
    local path=dir..'/'..filename(entry.book_id,entry.chapter_uid)
    local file_info=mode(lfs,path)
    local digest=receipt_digest(lfs,dir,path,entry)
    if not digest then return nil end
    local identity,opf,text=archive_identity(path,entry.book_id,entry.chapter_uid,entry.book_version,entry.text_digest,text_limit)
    if not identity or not same_file(file_info,mode(lfs,path)) or text_limit and type(text)~='string'
        or current()~=true or mode(lfs,dir..'/'..RETIRING) then return nil end
    if not read_only and not marker_present(lfs,book_dir,entry.book_id,account,entry) then
        save_presence(settings,account,entry.book_id,entry,current)
    end
    return {path=path,book_version=entry.book_version,source_sha256=entry.source_sha256,
        missing_images=entry.missing_images,file_id=identity.file_id},text,digest,opf
end

local function open_entry(settings,account,book_id,entry,current,read_catalog,recover_missing)
    if not valid_entry(entry,book_id,account) or type(current)~='function' or current()~=true then return nil end
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if not lfs then return nil end
    local dir=book_dir..'/'..name_of(entry);local attr=mode(lfs,dir)
    if not attr or attr.mode~='directory' or mode(lfs,dir..'/'..RETIRING) then return nil end
    local path=dir..'/'..filename(book_id,entry.chapter_uid)
    local snapshot=open_snapshot(lfs,dir,path)
    local actual=snapshot and read_entry(lfs,dir,entry.key,entry.copy,book_id,account)
    if not actual and recover_missing and hash(entry.file_id) then
        local payload=entry_payload(entry)
        local repair=recovery_context(settings,current,function(candidate) return entry_payload(candidate)==payload end)
        repair.file_id=entry.file_id
        if repair_entry(lfs,book_dir,dir,entry.key,entry.copy,book_id,account,repair) then
            snapshot=open_snapshot(lfs,dir,path)
            actual=snapshot and read_entry(lfs,dir,entry.key,entry.copy,book_id,account)
        end
    end
    if not actual or entry_payload(actual)~=entry_payload(entry) then return nil end
    local ref
    if entry.catalog_sha256 or read_catalog then ref=read_ref(lfs,dir,actual) end
    if entry.catalog_sha256 and (not ref or ref_payload(ref)~=ref_payload(entry)) then return nil end
    return lfs,book_dir,dir,actual,ref,snapshot
end

-- Callers that also need the chapter identity can take the verified entry
-- from this same check, including the catalog reference it compared.
function M.open(settings,account,book_id,entry,current,with_entry,bind_rendered,recover_missing)
    local lfs,book_dir,dir,actual,ref,snapshot=open_entry(settings,account,book_id,entry,current,with_entry,recover_missing)
    if not lfs then return nil end
    local opened,rendered=verify_open(settings,account,lfs,book_dir,dir,actual,current,bind_rendered and RENDER_LIMIT or nil)
    if not opened or not same_open(snapshot,open_snapshot(lfs,dir,opened.path)) then return nil end
    opened.open_snapshot=snapshot
    if bind_rendered then opened.render_sha256=Crypto.sha256_hex(rendered) end
    if with_entry then
        actual.file_id=opened.file_id
        return opened,attach_ref(actual,ref)
    end
    return opened
end

-- Coverage works with indexed copies only, including missing archives. It
-- must not recover publication records or update the download presence badge.
function M.coverage_entries(settings,account,book_id,current)
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if not lfs then return {} end
    local entries={}
    local ok,complete=pcall(scan_list_entries,lfs,book_dir,account,book_id,current,nil,nil,function(entry,dir)
        entries[#entries+1]=attach_ref(entry,read_ref(lfs,dir,entry))
    end)
    if ok and complete then return entries end
end

function M.check_saved(settings,account,book_id,entry,current,for_reading)
    local lfs,book_dir,dir,actual,ref,snapshot=open_entry(settings,account,book_id,entry,current,true)
    if not lfs then
        local fs_,root=existing_book_dir(settings,account,book_id)
        local path=root and root..'/'..name_of(entry)..'/'..filename(book_id,entry.chapter_uid)
        return path and mode(fs_,path) and 1 or 0
    end
    if ref and (entry.catalog_sha256~=ref.catalog_sha256
        or actual.source_catalog_sha256 and ref.catalog_sha256~=actual.source_catalog_sha256) then return 1 end
    local opened,_,_,opf=verify_open(settings,account,lfs,book_dir,dir,actual,current,nil,true)
    if not opened or not same_open(snapshot,open_snapshot(lfs,dir,opened.path)) then return 1 end
    local receipt={path=opened.path,open_snapshot=snapshot,key=actual.key,copy=actual.copy,chapter_uid=actual.chapter_uid}
    if for_reading then
        actual.file_id=opened.file_id
        receipt.entry=attach_ref(actual,ref)
        receipt.opf_hash=Crypto.sha256_hex(opf)
    end
    return 2,receipt
end

-- The worker has already checked the bytes. Only compare file metadata here.
function M.checked_saved_current(settings,account,book_id,receipts)
    if #receipts==0 then return true end
    local lfs,book_dir=existing_book_dir(settings,account,book_id)
    if not lfs then return false end
    for _,receipt in ipairs(receipts) do
        if not hash(receipt.key) or not NativeProtocol.integer(receipt.copy,0,M.MAX_COPIES-1)
            or type(receipt.chapter_uid)~='string' or NativeProtocol.id(receipt.chapter_uid)~=receipt.chapter_uid
            or not open_current(lfs,book_dir,book_id,receipt,receipt) then return false end
    end
    return true
end

-- Reuse the original bytes from another downloaded copy while leaving the
-- reader bound to its existing EPUB and catalog entry.
function M.read_sibling_source(settings,account,entry,current)
    if type(entry)~='table' or not valid_entry(entry,entry.book_id,account) then return nil end
    local book,uid=entry.book_id,entry.chapter_uid
    local _,book_dir=existing_book_dir(settings,account,book)
    if not book_dir then return nil end
    local entries=M.list(settings,account,book,current,uid,function(candidate)
        return (candidate.key~=entry.key or candidate.copy~=entry.copy)
            and candidate.book_version==entry.book_version and candidate.source_sha256==entry.source_sha256
    end)
    local name=filename(book,uid)
    for _,candidate in ipairs(entries or {}) do
        if current()~=true then return nil end
        local path=book_dir..'/'..name_of(candidate)..'/'..name
        local raw,format=M.read_raw_source(path,candidate),'web_xhtml'
        if not raw then raw,format=M.read_raw_source(path,candidate,'txt'),'web_txt' end
        if raw then
            local opened=M.open(settings,account,book,candidate,current)
            if opened and opened.path==path and current()==true then return raw,format end
        end
    end
end

local function search_entry(settings,account,entry,current)
    local book_id=type(entry)=='table' and entry.book_id
    local lfs,book_dir,dir,actual,ref,snapshot=open_entry(settings,account,book_id,entry,current,
        book_id and entry.source_catalog_sha256~=nil)
    if ref and actual.source_catalog_sha256 and ref.catalog_sha256~=actual.source_catalog_sha256 then return nil end
    return lfs,book_dir,dir,actual,ref,snapshot
end

-- Recheck the original EPUB bytes and sidecars after text or DOM matching.
-- The search has already decoded and matched those bytes.
function M.recheck_search(settings,account,entry,opened,current)
    if type(opened)~='table' or not hash(opened.archive_digest) then return false end
    local lfs,_,dir,actual,_,snapshot=search_entry(settings,account,entry,current)
    if not lfs or not same_open(opened.open_snapshot,snapshot) then return false end
    local path=dir..'/'..filename(actual.book_id,actual.chapter_uid)
    return path==opened.path and receipt_digest(lfs,dir,path,actual)==opened.archive_digest
        and same_open(snapshot,open_snapshot(lfs,dir,path)) and current()==true
end

-- Verify the saved text before reading it and bind the result to the file
-- and sidecars that will be checked again after scanning and before opening.
function M.open_search(settings,account,entry,current)
    local lfs,book_dir,dir,actual,ref,snapshot=search_entry(settings,account,entry,current)
    if not lfs then return nil end
    local limit=require('weread.lib.source_coordinates').MAX_BYTES
    local opened,text,digest=verify_open(settings,account,lfs,book_dir,dir,actual,current,limit)
    if not opened or not same_open(snapshot,open_snapshot(lfs,dir,opened.path)) then return nil end
    opened.open_snapshot,opened.archive_digest=snapshot,digest
    local pinned=attach_ref(actual,ref)
    local function recheck()
        return M.recheck_search(settings,account,pinned,opened,current)
    end
    return opened,text,recheck
end

-- Resolve an open file back to a verified, account-bound chapter. Only a
-- caller holding the open reader's identity and file stamp can rebuild its index.
function M.identify(settings,account,path,current,with_snapshot,bind_rendered,opening)
    local root=Path.root(settings)
    if not root or type(path)~='string' or path:sub(1,#root+1)~=root..'/'
        or type(account)~='string' or NativeProtocol.id(account)~=account
        or type(current)~='function' or current()~=true then return nil end
    local owner,book_hash,name,file=path:sub(#root+2):match('^([^/]+)/([^/]+)/([^/]+)/([^/]+)$')
    if owner~=Crypto.sha256_hex('native-direct-account\0'..account) or not hash(book_hash) then return nil end
    local key,suffix=name:match('^([a-f0-9]+)%-(%d+)$')
    if not key then key=name;suffix='0' end
    local copy=tonumber(suffix)
    if not hash(key) or not copy or tostring(copy)~=suffix or copy>=M.MAX_COPIES
        or copy==0 and name~=key then return nil end
    local lfs,book_dir=owned_book_dir(settings,root,owner,book_hash)
    if not lfs then return nil end
    local dir=book_dir..'/'..name
    local attr=mode(lfs,dir)
    if not attr or attr.mode~='directory' or mode(lfs,dir..'/'..RETIRING) then return nil end
    local snapshot=with_snapshot and open_snapshot(lfs,dir,path)
    local entry=(not with_snapshot or snapshot) and read_entry(lfs,dir,key,copy,nil,account)
    if with_snapshot and not entry and type(opening)=='table' then
        local book_id=NativeProtocol.id(opening.book_id)
        local stamp=file_stamp(mode(lfs,path))
        -- Access-time updates may change ctime after the reader opens the file.
        local opened=type(opening.stamp)=='string' and opening.stamp:match('^(.+):')
        if not book_id or not hash(opening.file_id) or not stamp or not opened or stamp:match('^(.+):')~=opened
            or book_hash~=Crypto.sha256_hex('native-direct-book\0'..book_id) then return nil end
        local repair=recovery_context(settings,function()
            return current()==true and file_stamp(mode(lfs,path))==stamp
        end,function(candidate)
            return candidate.book_version==opening.book_version and filename(book_id,candidate.chapter_uid)==file
        end)
        repair.file_id=opening.file_id
        if repair_entry(lfs,book_dir,dir,key,copy,book_id,account,repair) then
            snapshot=open_snapshot(lfs,dir,path)
            entry=snapshot and read_entry(lfs,dir,key,copy,nil,account)
        end
    end
    if not entry or book_hash~=Crypto.sha256_hex('native-direct-book\0'..entry.book_id)
        or file~=filename(entry.book_id,entry.chapter_uid) then return nil end
    local ref=read_ref(lfs,dir,entry)
    local opened,rendered=verify_open(settings,account,lfs,book_dir,dir,entry,current,bind_rendered and RENDER_LIMIT or nil)
    if not opened or with_snapshot and not same_open(snapshot,open_snapshot(lfs,dir,path)) then return nil end
    opened.open_snapshot=snapshot
    entry.file_id=opened.file_id
    return attach_ref(entry,ref),with_snapshot and opened or nil,bind_rendered and Crypto.sha256_hex(rendered) or nil
end

function M.document_render_matches(document,digest)
    if not document or not hash(digest) then return false end
    local ok,rendered=pcall(function() return document:getDocumentFileContent(RENDER) end)
    return ok and type(rendered)=='string' and #rendered>0 and #rendered<=RENDER_LIMIT
        and Crypto.sha256_hex(rendered)==digest
end

local function matches_reminder(entry,record)
    return entry and entry.book_id==record.book_id and entry.chapter_uid==record.chapter_uid
        and entry.book_version==record.version and entry.key==record.key and entry.source_sha256==record.source_sha256
end

-- Check the bound copy first. Its siblings are only interchangeable if the
-- reminder recorded the same rendered XHTML, not just the same source text.
function M.open_reminder(settings,account,record,current)
    if type(record)~='table' or not hash(record.key) or not NativeProtocol.integer(record.copy,0,M.MAX_COPIES-1)
        or type(record.chapter_uid)~='string' or NativeProtocol.id(record.chapter_uid)~=record.chapter_uid
        or type(current)~='function' or current()~=true then return end
    local lfs,book_dir=existing_book_dir(settings,account,record.book_id)
    if not lfs then return end
    local dir=book_dir..'/'..name_of(record)
    local path=dir..'/'..filename(record.book_id,record.chapter_uid)
    if hash(record.file_id) and not read_entry(lfs,dir,record.key,record.copy,record.book_id,account) then
        local repair=recovery_context(settings,current,function(candidate) return matches_reminder(candidate,record) end)
        repair.file_id=record.file_id
        repair_entry(lfs,book_dir,dir,record.key,record.copy,record.book_id,account,repair)
    end
    local has_render=hash(record.render_sha256)
    local entry,opened,digest=M.identify(settings,account,path,current,true,has_render)
    if matches_reminder(entry,record) and entry.file_id==record.file_id and (not has_render or digest==record.render_sha256) then
        return entry,opened
    end
    if not has_render then return end
    local rows=M.list(settings,account,record.book_id,current,record.chapter_uid,function(candidate)
        return candidate.copy~=record.copy and matches_reminder(candidate,record)
    end)
    for _,candidate in ipairs(rows or {}) do
        local alternate,matched=M.open(settings,account,record.book_id,candidate,current,true,true)
        if alternate and alternate.file_id==record.file_id and alternate.render_sha256==record.render_sha256 then
            return matched,alternate
        end
    end
end
local function content_key(account,book,chapter,prepared,source_files)
    local parts={'native-direct-content-v1',account,prepared.book_id,prepared.chapter_uid,
        tostring(prepared.book_version),prepared.catalog_sha256,prepared.reading_catalog_sha256,
        prepared.source_sha256,Crypto.sha256_hex(prepared.xhtml),Crypto.sha256_hex(prepared.css),
        book.title,book.author,chapter.title,tostring(prepared.missing_images)}
    if source_files then
        parts[#parts+1]='native-source-files-v1'
        for _,file in ipairs(source_files) do parts[#parts+1]=file end
    end
    local seen,count,total={},0,0
    if #prepared.assets>2048 then return nil end
    for index in pairs(prepared.assets) do
        if type(index)~='number' or index%1~=0 or index<1 or index>#prepared.assets then return nil end
        count=count+1
    end
    if count~=#prepared.assets then return nil end
    for _,asset in ipairs(prepared.assets) do
        if type(asset)~='table' or type(asset.href)~='string'
            or seen[asset.href] or type(asset.data)~='string' or #asset.data==0
            or type(asset.media_type)~='string' then return nil end
        local digest,extension=asset.href:match('^images/eink%-([a-f0-9]+)%.([a-z]+)$')
        local allowed={['image/png']='png',['image/jpeg']='jpg',['image/gif']='gif',['image/webp']='webp'}
        if not digest or #digest~=64 or digest~=Crypto.sha256_hex(asset.data) or allowed[asset.media_type]~=extension then return nil end
        total=total+#asset.data;if total>64*1024*1024 then return nil end
        seen[asset.href]=true
        parts[#parts+1]=asset.href;parts[#parts+1]=asset.media_type;parts[#parts+1]=digest
    end
    return Crypto.sha256_hex(table.concat(parts,'\0'))
end

function M.publish(settings,account,book,chapter,prepared,current,capacity)
    local function live()
        if type(current)~='function' then return false end
        local ok,value=pcall(current)
        return ok and value==true
    end
    if type(settings)~='table' or type(account)~='string' or NativeProtocol.id(account)~=account
        or type(book)~='table' or type(chapter)~='table' or type(prepared)~='table'
        or not live() or not safe_text(book.title) or not safe_text(book.author)
        or not safe_text(chapter.title) or book.book_id~=prepared.book_id or chapter.chapterUid~=prepared.chapter_uid
        or chapter.chapterIdx~=nil and not NativeProtocol.integer(chapter.chapterIdx,0,1000000)
        or not (chapter.catalog_order==nil and chapter.catalog_count==nil
                and chapter.catalog_prev==nil and chapter.catalog_next==nil
            or NativeProtocol.integer(chapter.catalog_count,1,20000)
                and NativeProtocol.integer(chapter.catalog_order,1,chapter.catalog_count)
                and (chapter.catalog_order==1 and chapter.catalog_prev==nil
                    or chapter.catalog_order>1 and type(chapter.catalog_prev)=='string'
                        and NativeProtocol.id(chapter.catalog_prev)==chapter.catalog_prev and chapter.catalog_prev~=chapter.chapterUid)
                and (chapter.catalog_order==chapter.catalog_count and chapter.catalog_next==nil
                    or chapter.catalog_order<chapter.catalog_count and type(chapter.catalog_next)=='string'
                        and NativeProtocol.id(chapter.catalog_next)==chapter.catalog_next and chapter.catalog_next~=chapter.chapterUid)
                and (not chapter.catalog_prev or not chapter.catalog_next or chapter.catalog_prev~=chapter.catalog_next))
        or type(book.book_id)~='string' or NativeProtocol.id(book.book_id)~=book.book_id
        or type(chapter.chapterUid)~='string' or NativeProtocol.id(chapter.chapterUid)~=chapter.chapterUid
        or not NativeProtocol.integer(prepared.book_version,0,2147483647)
        or not NativeProtocol.integer(prepared.missing_images,0,64)
        or not hash(prepared.catalog_sha256) or not hash(prepared.reading_catalog_sha256) or not hash(prepared.source_sha256)
        or prepared.source_channel~='eink' or prepared.coordinate_source_authoritative~=false
        or type(prepared.xhtml)~='string' or #prepared.xhtml==0 or #prepared.xhtml>8*1024*1024
        or type(prepared.css)~='string' or #prepared.css>8*1024*1024 or type(prepared.assets)~='table' then
        return nil,'invalid'
    end
    local lfs=fs();local root=Path.root(settings)
    local source_files=valid_source_files(prepared.source_files) and prepared.source_files or nil
    local key=content_key(account,book,chapter,prepared,source_files)
    if not lfs or not root or not key then return nil,'storage' end
    local book_dir,lease
    if capacity then
        book_dir=M.book_directory(settings,account,book.book_id)
        local room=reserved_room(capacity,lfs,book_dir)
        if not room or room<1 then return nil,live() and 'storage' or 'session_changed' end
        lease=capacity.lease
    else
        local parent=mode(lfs,settings.data_dir)
        if not parent or parent.mode~='directory' then return nil,'storage' end
        root=directory(lfs,settings.data_dir:gsub('/+$',''),'native-reader-v1')
        local account_dir=root and directory(lfs,root,Crypto.sha256_hex('native-direct-account\0'..account))
        book_dir=account_dir and directory(lfs,account_dir,Crypto.sha256_hex('native-direct-book\0'..book.book_id))
        if not book_dir then return nil,'storage' end
        local reason
        lease,reason=M.acquire(settings,account,book.book_id)
        if not lease and reason~='unsupported' then return nil,live() and 'storage' or 'session_changed' end
    end
    local function can_publish()
        return live() and (not capacity or reserved_room(capacity,lfs,book_dir)~=nil)
    end
    local ok,first,second=pcall(function()
    local chapter_file=filename(book.book_id,chapter.chapterUid)
    local text_digest=Crypto.sha256_hex(prepared.xhtml)
    local wanted,identity_member=archive_members(book,chapter,prepared,text_digest)
    if not wanted then return nil,'storage' end
    local function finish_copy(dir,path,entry,proof,reused)
        -- Lists use entry.txt as the publication marker. Persist its EPUB,
        -- receipt, catalog, and ancestor directories before creating it.
        local saved=publish_entry(lfs,dir,entry,account,function(existing_entry)
            if reused and not existing_entry and (not sync_file(path) or not sync_file(dir..'/receipt.txt')) then return false end
            if not publish_ref(lfs,dir,entry) then return false end
            pcall(save_raw,lfs,dir,entry,prepared,lease,can_publish)
            if not sync_directory(dir) or not sync_directory(book_dir) then return false end
            if not capacity or not capacity.parents_synced then
                local owner_dir=book_dir:match('^(.*)/[^/]+$')
                local data_dir=root:match('^(.*)/[^/]+$')
                local parent=data_dir:match('^(.*)/[^/]+$') or '.'
                if not sync_directory(owner_dir) or not sync_directory(root) or not sync_directory(data_dir)
                    or not sync_directory(parent=='' and '/' or parent) then return false end
                if capacity then capacity.parents_synced=true end
            end
            -- Filesystems with whole-second timestamps can miss a same-size
            -- edit while the receipt is being published. Recheck the bytes
            -- before exposing a newly written archive in the offline list.
            if not reused then
                local size,digest=digest_file(lfs,path)
                if size~=proof.size or digest~=proof.digest then return false end
            end
            return can_publish()
        end)
        if not saved or not can_publish() then return nil end
        local result=published_copy(lfs,dir,path,proof,reused,saved,entry,identity_member.file_id,account)
        if result then
            if lease and lease:owns() and can_publish() then
                pcall(publish_recovery,lfs,dir,saved,proof.digest)
            end
            save_presence(settings,account,book.book_id,entry,can_publish)
        end
        return result
    end
    for index=0,M.MAX_COPIES-1 do
        if not live() then return nil,'session_changed' end
        if capacity and reserved_room(capacity,lfs,book_dir)==nil then return nil,'storage' end
        local dir=book_dir..'/'..key..(index==0 and '' or '-'..index)
        local created=lfs.mkdir(dir)
        if created and capacity then capacity.room=capacity.room-1 end
        local attr=mode(lfs,dir)
        if not attr or attr.mode~='directory' then return nil,'storage' end
        -- A power loss after the last cleanup marker was removed can leave an
        -- empty owned slot. rmdir never removes a slot containing any data.
        if not created and lease and lease:owns() and lfs.rmdir(dir) then
            created=lfs.mkdir(dir);attr=mode(lfs,dir)
            if not created or not attr or attr.mode~='directory' then return nil,'storage' end
        end
        local path=dir..'/'..chapter_file
        local entry={owner=Crypto.sha256_hex('native-direct-account\0'..account),
            book_id=book.book_id,chapter_uid=chapter.chapterUid,book_version=prepared.book_version,
            chapter_idx=chapter.chapterIdx,title=chapter.title,missing_images=prepared.missing_images,
            text_digest=text_digest,source_sha256=prepared.source_sha256,key=key,copy=index,
            source_files=source_files,source_catalog_sha256=prepared.reading_catalog_sha256}
        if chapter.catalog_order then
            entry.catalog_sha256,entry.catalog_order,entry.catalog_count=prepared.reading_catalog_sha256,
                chapter.catalog_order,chapter.catalog_count
            entry.catalog_prev,entry.catalog_next=chapter.catalog_prev,chapter.catalog_next
        end
        if not created then
            local proof=not mode(lfs,dir..'/'..RETIRING) and verified(lfs,dir,path,key,wanted)
            if proof and can_publish() then
                local reused=finish_copy(dir,path,entry,proof,true)
                if reused then return reused end
            end
        else
            local local_book={book_id=book.book_id,title=book.title,author=book.author,
                bookVersion=prepared.book_version,cache_dir=dir}
            local local_chapter={chapterUid=chapter.chapterUid,title=chapter.title,chapterIdx=chapter.chapterIdx}
            local function guard()
                local directory_now=mode(lfs,dir)
                if not can_publish() or not directory_now or directory_now.mode~='directory'
                    or directory_now.dev~=attr.dev or directory_now.ino~=attr.ino then
                    error('native_direct/session_changed',0)
                end
                return true
            end
            local ok,epub_path=pcall(require('weread.lib.content').save_chapter_epub,settings,local_book,local_chapter,
                prepared.xhtml,prepared.assets,prepared.css,Identity.capture(local_book),nil,nil,guard)
            if not ok or epub_path~=path or not can_publish() then return nil,live() and 'storage' or 'session_changed' end
            local proof=verify_archive(lfs,path,wanted)
            if proof and sync_file(path) and can_publish() and publish_receipt(dir,key,proof) then
                proof.receipt=file_stamp(mode(lfs,dir..'/receipt.txt'))
                local result=proof.receipt and can_publish() and finish_copy(dir,path,entry,proof,false)
                if result then return result end
            end
            return nil,live() and 'storage' or 'session_changed'
        end
    end
    return nil,'storage'
    end)
    if lease and not capacity then lease:release() end
    if not ok then return nil,live() and 'storage' or 'session_changed' end
    return first,second
end
return M
