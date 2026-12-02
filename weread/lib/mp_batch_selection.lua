-- Account-local selection intent. Only bounded article identities are saved.
local Crypto=require('weread.lib.crypto')
local M={MAX_SELECTED=10};M.__index=M

local function hash(value)
    return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil
end
local function valid_keys(keys)
    if type(keys)~='table' or #keys<1 or #keys>M.MAX_SELECTED then return false end
    local seen,count={},0
    for index,key in pairs(keys) do
        if type(index)~='number' or index%1~=0 or index<1 or index>#keys or not hash(key) or seen[key] then return false end
        seen[key]=true;count=count+1
    end
    return count==#keys
end
local function valid(value)
    if type(value)~='table' or value.schema~=1 or type(value.revision)~='number' or value.revision%1~=0
        or value.revision<1 or value.revision>9007199254740991 then return false end
    for key in pairs(value) do
        if key~='schema' and key~='revision' and key~='target' and key~='keys' then return false end
    end
    return value.keys==nil and value.target==nil or hash(value.target) and valid_keys(value.keys)
end
function M.new(library,account,id,root)
    if not account or type(id)~='string' or #id>27 or not id:match('^MP_WXS_[1-9]%d*$')
        or type(root)~='string' or root=='' or #root>3500 or root:find('[%z%c]') then return nil end
    return setmetatable({library=library,account=account,name='mp-article-batch:'..id,
        target=Crypto.sha256_hex(root)},M)
end
function M:read()
    if self.library:accountKey()~=self.account then return nil,false end
    local ok,value=pcall(self.library.getProfileState,self.library,self.name)
    if not ok or self.library:accountKey()~=self.account or value~=nil and not valid(value) then return nil,false end
    return value,true
end
function M:lock()
    if self.library:accountKey()~=self.account then return nil end
    local path=self.library:databasePath()
    if not path then return nil end
    local called,lease=pcall(function()
        return require('weread.lib.file_lease').open(path..'.mp-batch',{create=true,empty=true})
    end)
    if not called or not lease then return nil end
    if self.library:accountKey()~=self.account then lease:release();return nil end
    return lease
end
function M:replace(lease,previous,keys)
    if not lease:owns() or self.library:accountKey()~=self.account or previous~=nil and not valid(previous)
        or keys~=nil and not valid_keys(keys) then return nil end
    local next_value={schema=1,revision=previous and previous.revision+1 or 1}
    if keys then next_value.target,next_value.keys=self.target,keys end
    if not valid(next_value) then return nil end
    local ok,changed=pcall(self.library.compareProfileState,self.library,self.name,previous,next_value,true)
    if ok and changed and self.library:accountKey()==self.account then return next_value end
end
return M
