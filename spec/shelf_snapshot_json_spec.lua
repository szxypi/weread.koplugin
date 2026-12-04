package.path = './?.lua;' .. package.path
local SnapshotJSON = require('weread.lib.shelf_snapshot_json')
local saved_native = package.loaded.rapidjson
local array, object, native_array, native_object = {}, {}, {}, {}
local null, native_null = {}, newproxy()
local sample, standard = '[[],{},null]', '{"id":"9007199254740993"}'
local large, fractional, negative = '{"n":9007199254740993}', '{"n":8.75}', '{"n":-0}'
local legacy_calls, native_calls = 0, 0
local codec = {}
function codec:json_decode(raw)
    legacy_calls = legacy_calls + 1
    if raw == sample then return {setmetatable({}, array), setmetatable({}, object), null} end
    if raw == large then return {n=9007199254740992} end
    if raw == fractional then return {n=8.75} end
    if raw == negative then return {n=-0.0} end
    if raw == 'false' then return false end
    return {fallback=true}
end
package.loaded.rapidjson = {null=native_null, decode=function(raw)
    native_calls = native_calls + 1
    if raw == sample then
        return {setmetatable({}, native_array), setmetatable({}, native_object), native_null}
    elseif raw == standard then
        return setmetatable({
            id='9007199254740993', nested=setmetatable({native_null, setmetatable({}, native_object)}, native_array),
        }, native_object)
    elseif raw == large then
        return setmetatable({n=9007199254740992}, native_object)
    elseif raw == 'false' then
        return false
    end
    error('synthetic native parse failure')
end}
local decode = SnapshotJSON.decoder(codec)
local book = assert(decode(standard,true))
assert(book.id == '9007199254740993' and getmetatable(book) == object)
assert(getmetatable(book.nested) == array and book.nested[1] == null and getmetatable(book.nested[2]) == object)
assert(decode('false',true) == false and legacy_calls == 1)
local before = native_calls
assert(not SnapshotJSON.eligible({n=8.75}) and not SnapshotJSON.eligible({n=-0.0}))
assert(not SnapshotJSON.eligible({{n=100000000000000}}) and not SnapshotJSON.eligible({n=math.huge}))
assert(SnapshotJSON.eligible({n=-99999999999999,nested={false,'17.25','-0'}}))
assert(decode(fractional,false).n == 8.75 and 1 / decode(negative,false).n == -math.huge)
assert(native_calls == before, 'decimal or signed zero used the native path')
assert(decode(large,true).n == 9007199254740992 and decode('legacy',true).fallback and legacy_calls == 5)

package.loaded.rapidjson = {decode=function() error('unavailable') end}
assert(SnapshotJSON.decoder(codec)('legacy').fallback)
package.loaded.rapidjson = saved_native
print('PASS: native shelf JSON types, exact integers and legacy fallback')
