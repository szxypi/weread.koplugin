-- Unit tests for weread/lib/book_reviews.lua.
-- Run from the repo root with a plain Lua interpreter:
--   lua spec/book_reviews_spec.lua

package.path = "./?.lua;" .. package.path
local BookReviews = require("weread.lib.book_reviews")
assert(BookReviews.plain_text("2 < 3, 5 > 4") == "2 < 3, 5 > 4", "plain comparison text was stripped as HTML")
assert(BookReviews.plain_text("<p>Native &amp; text</p><!-- comment --><b>Second</b>") == "Native & text\n\nSecond",
    "native text projection retained HTML tags or comments")

local failures, checks = 0, 0
local current_test

local function eq(got, want, label)
    checks = checks + 1
    if got ~= want then
        failures = failures + 1
        print(string.format("FAIL [%s] %s: got %s, want %s",
            current_test, label, tostring(got), tostring(want)))
    end
end

local function test(name, fn)
    current_test = name
    fn()
end

test("finds loaded reviews by author or body in list order", function()
    local reviews = {
        { author = "Reader [A]", content = "First review" },
        { author = "Another reader", content = "Second review" },
        { author = "", content = "Reply to reader [a]" },
    }
    local matches = BookReviews.filter_items(reviews, "READER [a]")
    eq(#matches, 2, "literal fold matches author and text")
    eq(matches[1], reviews[1], "first match retains identity")
    eq(matches[2], reviews[3], "second match retains order")
    eq(#reviews, 3, "original results remain intact")
    eq(#BookReviews.filter_items(reviews, "missing"), 0, "no matches")
    eq(BookReviews.filter_items(reviews, ""), reviews, "empty filter restores original list")
end)

test("normalizes nested gateway reviews", function()
    local result = BookReviews.normalize_list({
        reviewsCnt = 12,
        reviewsHasMore = 1,
        reviews = {
            {
                idx = 7,
                review = {
                    review = {
                        reviewId = "r1",
                        author = { nick = "读者甲" },
                        content = "第一段<br>第二段 &amp; 尾声",
                        star = 100,
                        createTime = 1700000000,
                        isFinish = 1,
                    },
                },
            },
        },
    })
    eq(result.total_count, 12, "total count")
    eq(result.has_more, true, "has more")
    eq(#result.items, 1, "item count")
    eq(result.items[1].author, "读者甲", "author")
    eq(result.items[1].content, "第一段\n第二段 & 尾声", "plain content")
    eq(result.items[1].rating, 5, "100-point star normalized to 5")
    eq(result.items[1].is_finish, true, "finished")
    eq(result.items[1].idx, 7, "idx")
end)

test("uses html content when plain content is empty", function()
    local item = BookReviews.normalize_item({
        review = {
            review = {
                htmlContent = "<p>很好</p><p>值得读&#33;</p>",
                author = "某读者",
            },
        },
    })
    eq(item.content, "很好\n\n值得读!", "html fallback")
    eq(item.author, "某读者", "string author")
end)

test("truncates previews by UTF-8 characters", function()
    eq(BookReviews.preview("一二三四五", 3), "一二三…", "Chinese preview")
    eq(BookReviews.preview("abc", 3), "abc", "exact preview")
end)

test("formats gateway review ratings on a five-star scale", function()
    eq(BookReviews.normalize_item({ star = 20 }).rating, 1, "20 becomes 1")
    eq(BookReviews.normalize_item({ star = 60 }).rating, 3, "60 becomes 3")
    eq(BookReviews.normalize_item({ star = 100 }).rating, 5, "100 becomes 5")
    eq(BookReviews.format_rating(3), "3.0", "one decimal place")
end)

test("appends pages without duplicating a review and rejects invalid cursors", function()
    local first = BookReviews.append_page(nil, { reviewsHasMore = 1, synckey = 40,
        reviews = { { idx = 5, review = { reviewId = "a" } } } })
    eq(first.max_idx, 5, "first cursor")
    eq(first.synckey, 40, "first sync key")
    local second = BookReviews.append_page(first, { reviewsHasMore = 1, synckey = 41,
        reviews = { { idx = 5, review = { reviewId = "a" } },
                    { idx = 9, review = { reviewId = "b" } } } })
    eq(#second.items, 2, "overlap removed")
    eq(second.max_idx, 9, "next cursor")
    eq(#first.items, 1, "prior page unchanged")
    local cycle = { reviewsHasMore = 1, synckey = 42,
        reviews = { { idx = 5, review = { reviewId = "a" } } } }
    eq(pcall(BookReviews.append_page, second, cycle), false, "cursor cycle rejected")
    eq(pcall(BookReviews.append_page, nil, { reviewsHasMore = 1, reviews = {} }), false, "missing cursor rejected")
    eq(pcall(BookReviews.append_page, nil, { errcode = 1 }), false, "error response rejected")
    local final = BookReviews.append_page(second, { reviewsHasMore = 0, reviews = {} })
    eq(#final.items, 2, "empty final page preserves results")
    eq(final.has_more, false, "final page ends pagination")
end)

test("formats string and millisecond dates", function()
    eq(BookReviews.format_date("2026/7/9 00:00:00"), "2026-07-09", "string date")
    eq(BookReviews.format_date("2026年7月"), "2026年7月", "displayable date text")
    eq(
        BookReviews.format_date(1700000000000),
        os.date("%Y-%m-%d", 1700000000),
        "millisecond timestamp"
    )
end)

if failures > 0 then
    error(string.format("%d/%d checks failed", failures, checks))
end
print(string.format("OK: %d checks", checks))
