-- Dates in the ledger use the offset saved alongside each reading record.
local Protocol=require('weread.lib.readtime_protocol')
local M={DAY_SECONDS=86400,MAX_OFFSET=14*3600}
local month_days={31,28,31,30,31,30,31,31,30,31,30,31}

local function leap(year)
    return year%4==0 and (year%100~=0 or year%400==0)
end

local function days_before_year(year)
    local previous=year-1
    return previous*365+math.floor(previous/4)-math.floor(previous/100)+math.floor(previous/400)
end

local unix_epoch=days_before_year(1970)

function M.midnight(date)
    if type(date)~='string' or #date~=10 then return nil end
    local year,month,day=date:match('^([0-9][0-9][0-9][0-9])%-([0-9][0-9])%-([0-9][0-9])$')
    year,month,day=tonumber(year),tonumber(month),tonumber(day)
    if not year or year<1 or not month_days[month] then return nil end
    local extra=leap(year) and 1 or 0
    if day<1 or day>month_days[month]+(month==2 and extra or 0) then return nil end
    local elapsed=days_before_year(year)-unix_epoch+day-1
    for previous=1,month-1 do elapsed=elapsed+month_days[previous] end
    if month>2 then elapsed=elapsed+extra end
    return elapsed*M.DAY_SECONDS
end

function M.range(first_date,last_date)
    local first=M.midnight(first_date)
    local last=last_date==nil and first or M.midnight(last_date)
    if first and last and first<=last then return first,last+M.DAY_SECONDS end
end

function M.local_stamp(start_time,zone)
    if type(start_time)~='number' or not pcall(Protocol.zone,zone) then return nil end
    local minutes=tonumber(zone:sub(2,3))*60+tonumber(zone:sub(5,6))
    return start_time+minutes*60*(zone:sub(1,1)=='-' and -1 or 1)
end

return M
