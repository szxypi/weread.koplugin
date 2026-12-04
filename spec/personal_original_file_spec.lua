package.path = './?.lua;' .. package.path
local Upload = require('weread.lib.personal_upload')
local path = '/books/Large original.epub'
local size = Upload.MAX_BYTES + 1
local info = {mode='file', dev=1, ino=2, size=size, modification=3, change=4}
local lfs = {symlinkattributes=function(candidate) if candidate == path then return info end end}

assert(not Upload.capture(path, lfs), 'cloud upload must reject a file above its size limit')
local original = assert(Upload.capture_original(path, lfs), 'large local originals must remain readable')
assert(original.path == path and original.size == size and Upload.matches(original, lfs))
info.size = size + 1
assert(not Upload.matches(original, lfs), 'a file changed after selection')
info.mode = 'link'
assert(not Upload.capture_original(path, lfs), 'local originals must identify a regular file')
info.mode, info.size = 'file', 0
assert(not Upload.capture_original(path, lfs), 'empty files are not readable originals')
info.size = math.huge
assert(not Upload.capture_original(path, lfs), 'file size must be a finite exact integer')
print('PASS: local original identity supports large files independently of upload size')
