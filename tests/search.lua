-- tests/search.lua
--
-- `:Tuna find`: where it looks, what a sidecar makes of a file, how a search orders what
-- it finds, and the picker going where it says.

local t = dofile("tests/harness.lua")
local api = vim.api
local search = require("tuna.workspace.search")
local s = search._test
local recent = require("tuna.workspace.recent")
local sidecar = require("tuna.problem.sidecar")

local function press(keys)
    api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), "x", false)
end

---Write `<dir>/<name>` as the solution of a problem.
local function problem(dir, name, title, group, url)
    vim.fn.mkdir(dir, "p")
    t.write(dir, name, "int main() {}\n")
    sidecar.set_entry(dir .. "/" .. name, "task", { name = title, group = group, url = url })
end

local home = vim.uv.os_homedir()
t.eq("a root stops at the first modifier that changes from problem to problem", {
    s.root_of("$(HOME)/cp/problems/$(JUDGE)/$(PROBLEM)/main.$(FEXT)"),
    s.root_of("$(HOME)/cp/contests/$(JUDGE)/$(CONTEST)/"),
    s.root_of("$(HOME)/cp/round-$(CONTEST)/"),
    s.root_of("$(HOME)/cp/$(FEXT)-solutions/$(PROBLEM).$(FEXT)"),
    s.root_of("~/cp/$(PROBLEM)/"),
    s.root_of("/srv/cp/"),
}, { home .. "/cp/problems", home .. "/cp/contests", home .. "/cp", home .. "/cp", home .. "/cp", "/srv/cp" })
t.eq("and `$(CWD)` and a relative path are the current directory", {
    s.root_of("$(CWD)/$(PROBLEM).$(FEXT)"),
    s.root_of("$(PROBLEM).$(FEXT)"),
}, { vim.fs.normalize(vim.fn.getcwd()), vim.fs.normalize(vim.fn.getcwd()) })

local root = vim.fs.normalize(t.tempdir())
local cf = "https://codeforces.com/contest/7/problem/"
-- One folder per problem, a contest of plain files, and a lone problem.
problem(root .. "/contests/r7/A", "main.cpp", "A. Apples", "Judge - Judge Round 7", cf .. "A")
problem(root .. "/contests/r7/B", "main.cpp", "B. Bananas", "Judge - Judge Round 7", cf .. "B")
problem(root .. "/flat", "A.cpp", "A. Cherries", "Judge - Judge Round 8", "https://x.test/8/A")
problem(root .. "/flat", "B.cpp", "B. Dates", "Judge - Judge Round 8", "https://x.test/8/B")
problem(root .. "/problems/one", "main.cpp", "Elderberries", "Set", "https://x.test/set/1")
-- Two attempts at one problem are no contest, and neither are scattered problems.
problem(root .. "/problems/two", "main.cpp", "Figs", "Figs group", "https://x.test/figs")
problem(root .. "/problems/two", "main2.cpp", "Figs", "Figs group", "https://x.test/figs")
problem(root .. "/a/deep/one", "main.cpp", "Grapes", "Judge - Spread", "https://x.test/s/1")
problem(root .. "/b/two", "main.cpp", "Honey", "Judge - Spread", "https://x.test/s/2")
-- What is not a problem: a task whose file is gone, and a sidecar with no task.
problem(root .. "/gone", "main.cpp", "Gone", nil, "https://x.test/gone")
os.remove(root .. "/gone/main.cpp")
vim.fn.mkdir(root .. "/ran", "p")
t.write(root .. "/ran", "main.cpp", "int main() {}\n")
sidecar.set_entry(root .. "/ran/main.cpp", "results", { passed = 1, total = 1 })
-- Where the walk does not go.
problem(root .. "/node_modules/x", "main.cpp", "Skipped", nil, "https://x.test/skip")
problem(root .. "/.hidden/x", "main.cpp", "Hidden", nil, "https://x.test/hidden")
problem(root .. "/library/x", "main.cpp", "Ignored", nil, "https://x.test/ignored")
vim.fn.mkdir(root .. "/linked", "p")
vim.uv.fs_symlink(root .. "/contests", root .. "/linked/loop")
vim.fn.mkdir(root .. "/broken", "p")
t.write(root .. "/broken", ".tuna.json", "not json")

require("tuna").setup({
    downloaded_problems_path = root .. "/$(PROBLEM)/main.$(FEXT)",
    downloaded_contests_directory = root .. "/$(CONTEST)",
    recent = { ignored_directories = { root .. "/library" } },
})
vim.cmd.edit(vim.fn.fnameescape(root .. "/flat/A.cpp"))

---The window of the picker's pane titled `title`.
local function pane(title)
    for _, w in ipairs(api.nvim_list_wins()) do
        local t = api.nvim_win_get_config(w).title
        if type(t) == "table" and vim.trim(t[1][1]) == title then
            return w
        end
    end
end

---The buffer the picker's problems are in, or another list's.
local function list_buffer(title)
    local w = pane(title or "problems")
    return w and api.nvim_win_get_buf(w)
end

---The rows the picker lists, its problems or another list's.
local function listed_rows(title)
    local buf = list_buffer(title)
    return buf and api.nvim_buf_get_lines(buf, 0, -1, false) or {}
end

---Wait for the walk to fill the picker.
local function filled()
    vim.wait(2000, function()
        return (listed_rows()[1] or "") ~= ""
    end, 5)
end

---Open the picker and wait for its rows.
local function open_picker()
    search.open(api.nvim_get_current_buf())
    filled()
end

-- `:Tuna find` is what opens it.
vim.cmd("Tuna find")
filled()
t.ok(":Tuna find opens the picker", list_buffer() ~= nil)
vim.cmd.stopinsert()
api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)

---Dismiss the picker, typing or not.
local function close_picker()
    vim.cmd.stopinsert()
    press("<Esc>")
end

-- The picker is up before the walk is over, typing, and what was typed meanwhile narrows the
-- rows when they arrive.
search.open(api.nvim_get_current_buf())
t.eq("the picker is up when the command returns", { vim.bo.filetype, listed_rows() }, { "tuna", { "" } })
api.nvim_buf_set_lines(0, 0, -1, false, { "bananas" })
filled()
t.eq("what is typed before the rows arrive narrows them", { listed_rows("contests"), listed_rows() }, { { "" }, { "B. Bananas" } })
close_picker()

-- Rows arrive for the opening that asked for them, not whatever is open by then.
local widgets = require("tuna.ui.widgets")
local first = widgets.menu({}, "A first menu", function() end, api.nvim_get_current_win(), nil, nil, {
    search = function()
        return {}
    end,
})
widgets.menu({ "other" }, "Another menu", function() end, api.nvim_get_current_win())
widgets.menu_items(first, { "late" })
t.eq("rows for a menu since replaced leave the next one alone", api.nvim_buf_get_lines(0, 0, -1, false), { "other" })
press("<Esc>")

open_picker()
local listed = { listed_rows("contests"), listed_rows() }
t.eq(
    "the box typed in is titled find, problems listed over contests, and nothing is titled go to",
    { pane("find") ~= nil, pane("go to"), pane("search"), api.nvim_win_get_position(pane("problems"))[1] < api.nvim_win_get_position(pane("contests"))[1] },
    { true, nil, nil, true }
)
---The window whose cursorline marks the selection.
local function selected_list()
    for _, title in ipairs({ "problems", "contests" }) do
        local w = pane(title)
        if w and vim.wo[w].cursorline then
            return title, api.nvim_win_get_cursor(w)[1]
        end
    end
end
---The preview's panes, top to bottom: the files over the source.
local function preview_panes()
    local col = api.nvim_win_get_position(pane("find"))[2]
    local found = {}
    for _, w in ipairs(api.nvim_list_wins()) do
        if api.nvim_win_get_config(w).relative ~= "" and api.nvim_win_get_position(w)[2] > col then
            found[#found + 1] = w
        end
    end
    table.sort(found, function(a, b)
        return api.nvim_win_get_position(a)[1] < api.nvim_win_get_position(b)[1]
    end)
    return found
end
-- A recent contest ranks first, and still the selection starts on the problems.
t.eq("nothing typed, the selection starts on the top list", { selected_list() }, { "problems", 1 })
local panes_now = preview_panes()
t.eq("a problem's files are listed over its source, which is coloured", {
    #panes_now,
    api.nvim_buf_get_lines(api.nvim_win_get_buf(panes_now[1]), 0, -1, false),
    vim.bo[api.nvim_win_get_buf(panes_now[2])].syntax,
}, { 2, { "A.cpp" }, "cpp" })
-- From the first problem up past the top, round to the last problem.
press("<Up>")
t.eq("the list keys go round within the problems", { selected_list() }, { "problems", #listed[2] })
close_picker()
t.eq("every problem, its attempts one row, and contest and nothing else, what is recent first, then by path", listed, {
    { "Judge Round 8", "Judge Round 7" },
    { "A. Cherries", "Grapes", "Honey", "A. Apples", "B. Bananas", "B. Dates", "Elderberries", "Figs" },
})

local rows = {
    { name = "A. Apples", group = "Round 7", text = "A. Apples Round 7" },
    { name = "B. Bananas", group = "Round 7", text = "B. Bananas Round 7" },
    { name = "A. Cherries", group = "Round 8", text = "A. Cherries Round 8" },
    { name = "Round 7", contest = "Round 7", text = "Round 7" },
}
t.eq("nothing typed shows every row", s.rank(rows, "  "), { 1, 2, 3, 4 })
t.eq("a search matches the name", s.rank(rows, "bananas"), { 2 })
t.eq("and the contest, in either case and word order", s.rank(rows, "CHERR 8"), { 3 })
t.eq("a contest's own row ranks first for its name", s.rank(rows, "round 7")[1], 4)
t.eq("what matches nothing shows nothing", s.rank(rows, "zzz"), {})
local tagged_rows = {
    { name = "Dynamic Paths", group = "Round 7", text = "Dynamic Paths Round 7", tags = {} },
    { name = "Dp on trees", group = "Round 7", text = "Dp on trees Round 7", tags = {} },
    { name = "Boxes", group = "Round 8", text = "Boxes Round 8 interval DP", tags = { "interval DP" } },
    { name = "Coins", group = "Round 8", text = "Coins Round 8 dp greedy", tags = { "dp", "greedy" } },
}
local by_tag = s.rank(tagged_rows, "dp")
local tagged_next = { by_tag[2], by_tag[3] }
table.sort(tagged_next)
t.eq("a row tagged with what is typed comes before names it scatters over, after a name it starts", { by_tag[1], tagged_next, by_tag[4] }, { 2, { 3, 4 }, 1 })
t.eq("whatever matches the name better", s.rank(tagged_rows, "greedy dp")[1], 4)
t.eq("a word typed lifts a tag only where it starts a word of it", s.rank({
    { name = "Sum", group = "2263", text = "Sum 2263 math", tags = { "math" } },
    { name = "A. Arrays", group = "2263", text = "A. Arrays 2263", tags = {} },
}, "2263 a")[1], 2)
t.eq("a name the words typed start comes before a tag one of them starts", s.rank({
    { name = "I. Antennas", group = "Southwestern Regional", text = "I. Antennas Southwestern Regional segment tree", tags = { "segment tree" } },
    { name = "K. Tree Heist", group = "Subregional", text = "K. Tree Heist Subregional", tags = {} },
}, "tree heist")[1], 2)
t.eq("a word starting a word of its contest lifts a row too", s.rank({
    { name = "Tree", group = "Southwest Invitational Series", text = "Tree Southwest Invitational Series", tags = {} },
    { name = "Tree Heist", group = "Swiss Subregional", text = "Tree Heist Swiss Subregional", tags = {} },
}, "swiss tree")[1], 2)
t.eq("and of names alike, the one with fewer words besides those typed", s.rank({
    { name = "B. Cut by GCD", group = "Round 4", text = "B. Cut by GCD Round 4", tags = {} },
    { name = "C. GCD Treasury", group = "Round 5", text = "C. GCD Treasury Round 5", tags = {} },
    { name = "D. GCD", group = "Subregional", text = "D. GCD Subregional gcd range queries", tags = { "gcd", "range queries" } },
}, "gcd"), { 3, 2, 1 })

-- A group naming its judge twice reads as the contest, and is still found by the judge.
local round = "Codeforces - Codeforces Round 9"
local cfg = require("tuna.config").get_buffer_config(api.nvim_get_current_buf())
local named = s.catalogue({
    {
        dir = "/r9",
        names = { ["A.cpp"] = true, ["B.cpp"] = true },
        content = vim.json.encode({
            task = {
                ["A.cpp"] = { name = "A. Ink", group = round, url = "https://x.test/9/A" },
                ["B.cpp"] = { name = "B. Jam", group = round, url = "https://x.test/9/B" },
            },
        }),
    },
}, cfg)
t.eq(
    "a problem's row is its name alone, its contest saying the judge once",
    vim.tbl_map(function(r)
        return { r.name, r.label }
    end, named),
    { { "Codeforces Round 9" }, { "A. Ink", "Codeforces Round 9" }, { "B. Jam", "Codeforces Round 9" } }
)
t.eq("the contest is entered under that name", named[1].contest, "Codeforces Round 9")
t.eq("a search still matches the whole group", #s.rank(named, "codeforces - codeforces"), 3)

-- Problems made one by one for a judge name no contest, so none is listed for them.
t.eq("problems sharing a judge and naming no contest are listed as no contest", vim.tbl_map(function(r)
    return r.name
end, s.catalogue({
    {
        dir = "/kattis",
        names = { ["Foo.cpp"] = true, ["Bar.cpp"] = true },
        content = vim.json.encode({
            task = { ["Foo.cpp"] = { name = "Foo", group = "kattis" }, ["Bar.cpp"] = { name = "Bar", group = "kattis" } },
        }),
    },
}, cfg)), { "Bar", "Foo" })

-- A contest made by hand has no URLs: its problems are told apart by their names.
local by_hand = s.catalogue({
    {
        dir = "/onsite",
        names = { ["A.cpp"] = true, ["A2.cpp"] = true, ["B.cpp"] = true },
        content = vim.json.encode({
            task = {
                ["A.cpp"] = { name = "A", group = "onsite - final" },
                ["A2.cpp"] = { name = "A", group = "onsite - final" },
                ["B.cpp"] = { name = "B", group = "onsite - final" },
            },
        }),
    },
}, cfg)
t.eq(
    "problems made by hand are a contest, a second attempt one row with its problem",
    vim.tbl_map(function(r)
        return r.name
    end, by_hand),
    { "onsite - final", "A", "B" }
)

-- A problem is one row however many attempts it has, and its tags are those of every file of it.
local subsets = { name = "Good Subsets", group = "Round 5", url = "https://x.test/5/G" }
local shared = s.catalogue({
    {
        dir = "/p",
        names = { ["main.cpp"] = true, ["main2.cpp"] = true, ["gen.py"] = true, ["brute.py"] = true },
        content = vim.json.encode({
            task = { ["main2.cpp"] = subsets, ["main.cpp"] = subsets, ["old.cpp"] = subsets },
            tags = {
                ["main.cpp"] = { "binary search" },
                ["main2.cpp"] = { "binary search", "dp" },
                ["gen.py"] = { "count subsets" },
                ["gone.py"] = { "never" },
            },
        }),
    },
    {
        dir = "/flat",
        names = { ["A.cpp"] = true, ["B.cpp"] = true, ["C.cpp"] = true, ["gen.py"] = true },
        content = vim.json.encode({
            task = {
                ["A.cpp"] = { name = "A. Ink", group = "Judge - Judge Round 6", url = "https://x.test/6/A" },
                ["B.cpp"] = { name = "B. Jam", group = "Judge - Judge Round 6", url = "https://x.test/6/B" },
            },
            tags = { ["gen.py"] = { "random" }, ["C.cpp"] = { "dp" } },
        }),
    },
    {
        dir = "/named",
        names = { ["main.cpp"] = true, ["main2.cpp"] = true },
        content = vim.json.encode({
            task = {
                ["main.cpp"] = { url = "https://x.test/named" },
                ["main2.cpp"] = { name = "Named Late", group = "Round 4", url = "https://x.test/named" },
            },
        }),
    },
    {
        dir = "/left",
        names = { ["gen.py"] = true },
        content = vim.json.encode({
            task = { ["main.cpp"] = { name = "Leftover", url = "https://x.test/left" } },
            tags = { ["gen.py"] = { "trees" } },
        }),
    },
}, cfg)
local by_name = {}
for _, r in ipairs(shared) do
    by_name[r.name] = by_name[r.name] or {}
    table.insert(by_name[r.name], r)
end
local good = (by_name["Good Subsets"] or {})[1] or {}
t.eq("a problem's attempts are one row", #(by_name["Good Subsets"] or {}), 1)
t.eq("listing its files there, solutions first, then its helpers, each with its tags", good.files, {
    { name = "main.cpp", tags = { "binary search" } },
    { name = "main2.cpp", tags = { "binary search", "dp" } },
    { name = "brute.py", tags = {} },
    { name = "gen.py", tags = { "count subsets" } },
})
t.eq("found by each tag once", good.tags, { "binary search", "dp", "count subsets" })
t.eq("and opening its conventional solution", good.path, "/p/main.cpp")
t.eq("a helper tagged in a folder of several problems is each one's, a solution of none of them no one's", {
    by_name["A. Ink"][1].tags,
    by_name["B. Jam"][1].tags,
    by_name["Judge Round 6"] ~= nil,
}, { { "random" }, { "random" }, true })
t.eq("an attempt with no name or contest takes another's", {
    (by_name["Named Late"] or {})[1] and by_name["Named Late"][1].label,
    by_name["main.cpp"],
}, { "Round 4", nil })
t.eq("with `tag_lines` 0 no stored tag is found", s.catalogue(
    { { dir = "/p", names = { ["main.cpp"] = true }, content = vim.json.encode({ task = { ["main.cpp"] = subsets }, tags = { ["main.cpp"] = { "dp" } } }) } },
    vim.tbl_deep_extend("force", cfg, { search = { tag_lines = 0 } })
)[1].tags, {})
t.eq("a problem whose solution is gone is still found by another file, which picking it opens", {
    (by_name["Leftover"] or {})[1] and by_name["Leftover"][1].path,
}, { "/left/gen.py" })

-- A problem is found by the files it has: a name, a name without its extension, a role.
local scaffolded = s.catalogue({
    {
        dir = "/one",
        names = { ["main.cpp"] = true, ["main2.cpp"] = true, ["gen.cpp"] = true, ["gen"] = true, ["1.in"] = true },
        content = vim.json.encode({ task = { ["main.cpp"] = { name = "Kiwis", group = "Round 3", url = "https://x.test/3/K" } } }),
    },
    {
        dir = "/many",
        names = { ["A.cpp"] = true, ["B.cpp"] = true, ["C.cpp"] = true },
        content = vim.json.encode({
            task = {
                ["A.cpp"] = { name = "A. Limes", group = "Judge - Judge Round 2", url = "https://x.test/2/A" },
                ["B.cpp"] = { name = "B. Mangoes", group = "Judge - Judge Round 2", url = "https://x.test/2/B" },
            },
        }),
    },
    {
        dir = "/alone",
        names = { ["gen.cpp"] = true },
        content = vim.json.encode({ task = { ["main.cpp"] = { name = "Nectarines", url = "https://x.test/n" } } }),
    },
}, cfg)
local kiwis = vim.iter(scaffolded):find(function(r)
    return r.name == "Kiwis"
end) or {}
t.eq("a solution with no task of its own is the folder's one problem's, and builds and testcases are no file of it", vim.tbl_map(function(e)
    return e.name
end, kiwis.files or {}), { "main.cpp", "main2.cpp", "gen.cpp" })
t.eq("in a folder of several problems it is none of theirs", vim.tbl_map(function(r)
    return { r.name, #(r.files or {}) }
end, vim.tbl_filter(function(r)
    return r.label == "Judge Round 2"
end, scaffolded)), { { "A. Limes", 1 }, { "B. Mangoes", 1 } })
t.eq("and an untagged helper left alone lists no problem", vim.iter(scaffolded):any(function(r)
    return r.name == "Nectarines"
end), false)
local function found(query)
    return vim.tbl_map(function(i)
        return scaffolded[i].name
    end, s.rank(scaffolded, query))
end
t.eq("a search finds a problem by a file's name, its name without the extension and its role", {
    found("main2.cpp"),
    found("main2"),
    found("generator"),
    found("GEN kiwis"),
}, { { "Kiwis" }, { "Kiwis" }, { "Kiwis" }, { "Kiwis" } })
t.eq("a word naming a file lifts its problem over names it scatters over", { found("main")[1], s.rank({
    { name = "Green Zeta", group = "Round 1", text = "Green Zeta Round 1", named = {} },
    { name = "Zeta", group = "Round 9", text = "Zeta Round 9", named = { gen = true } },
}, "gen zeta")[1] }, { "Kiwis", 2 })
t.eq("never a part of a file's name, nor its letters scattered", { found("gener"), found("gen.c"), found("mn2cp") }, { {}, {}, {} })

local shown = s.panes_of(good, { "dp" }, function()
    return { "int main() {}" }
end)
local dimmed = vim.tbl_map(function(h)
    return shown[1].lines[h.line + 1]:sub(h.col + 1, h.end_col)
end, shown[1].highlights)
t.eq("beside it, its files and their tags over the source, under its contest", {
    shown[1].title,
    shown[1].lines,
    shown[2].title,
    shown[2].lines,
}, { "Round 5", { "main.cpp: binary search", "main2.cpp: binary search, dp", "brute.py", "gen.py: count subsets" }, "/p/main.cpp", { "int main() {}" } })
t.eq("the tags the search matches drawn as text, the others dimmed", dimmed, { "binary search", "binary search, ", "count subsets" })
local unmatched = s.panes_of(good, {}, function()
    return {}
end, 1)[1]
t.eq("the commas between tags dimmed with them, so none reads as part of a match", vim.tbl_map(function(h)
    return unmatched.lines[h.line + 1]:sub(h.col + 1, h.end_col)
end, unmatched.highlights), { "binary search", "binary search, dp", "count subsets" })
local read = false
t.eq("the files alone are given without reading the source", #s.panes_of(good, {}, function()
    read = true
    return {}
end, 1), 1)
t.eq("so nothing is read", read, false)
local contest = by_name["Judge Round 6"][1]
t.eq("a contest's problems with their tags, over the solution entering it opens", {
    s.panes_of(contest, {}, function()
        return {}
    end)[1].lines,
    s.panes_of(contest, {}, function()
        return {}
    end)[2].title,
}, { { "A. Ink: random", "B. Jam: random" }, "/flat/A.cpp" })

-- Picking goes there, the directory moving with it.
local function pick(query, expect)
    open_picker()
    api.nvim_buf_set_lines(0, 0, -1, false, { query })
    local quiet = vim.notify
    vim.notify = function() end
    vim.cmd.stopinsert()
    press("<CR>")
    vim.notify = quiet
    vim.wait(500, function()
        return api.nvim_buf_get_name(0) == expect
    end, 5)
    return api.nvim_buf_get_name(0), vim.fs.normalize(vim.fn.getcwd())
end
local file, cwd = pick("bananas", root .. "/contests/r7/B/main.cpp")
t.eq("picking a problem opens it", file, root .. "/contests/r7/B/main.cpp")
t.eq("and moves there", cwd, root .. "/contests/r7/B")
file, cwd = pick("round 8", root .. "/flat/A.cpp")
t.eq("picking a contest opens a problem in it", file, root .. "/flat/A.cpp")
t.eq("and moves to the contest", cwd, root .. "/flat")

-- `:Tuna go` takes no other word, and a word it does not know goes nowhere.
local go_said, go_from = {}, api.nvim_buf_get_name(0)
local go_quiet = vim.notify
vim.notify = function(msg)
    go_said[#go_said + 1] = msg
end
vim.cmd("Tuna go search")
vim.notify = go_quiet
t.eq("a word :Tuna go does not know is said and goes nowhere", { api.nvim_buf_get_name(0), table.concat(go_said, " "):find("unknown target 'search'", 1, true) ~= nil }, { go_from, true })

-- Tags: written in the header, copied into the sidecar, found by a search.
local tags = require("tuna.problem.tags")
t.eq("a tags line is a comma list, in any comment, each tag once", tags.parse({
    "// contest: Round 7",
    "// tags: binary search,  greedy ",
    "# tag: dp",
    "/* tags: graphs, greedy */",
    "// hashtags: not one",
}, cfg), { "binary search", "greedy", "dp", "graphs" })
local lines = {}
for i = 1, cfg.search.tag_lines do
    lines[i] = "int x" .. i .. ";"
end
lines[#lines + 1] = "// tags: too late"
t.eq("only the header's lines are read", tags.parse(lines, cfg), {})
t.eq("in any case, after any comment's opening and before its end, and never in code", tags.parse({
    "-- Tags: Segment Tree -}",
    '"""tags: dp"""',
    "(* tag: parity *)",
    "def f(my_tags: list):",
    "tags: list[str] = []",
}, cfg), { "Segment Tree", "dp", "parity" })
local warned = {}
local quiet_notify = vim.notify
vim.notify = function(msg)
    warned[#warned + 1] = msg
end
local broken_cfg = vim.tbl_deep_extend("force", cfg, { search = { tags = "tags: [" } })
local parsed = { pcall(tags.parse, { "// tags: dp" }, broken_cfg) }
tags.parse({ "// tags: dp" }, broken_cfg)
vim.notify = quiet_notify
t.eq("a broken pattern reads no tags and says so once", { parsed, #warned }, { { true, {} }, 1 })
t.eq("and none with the pattern off", tags.parse({ "// tags: dp" }, vim.tbl_deep_extend("force", cfg, { search = { tags = false } })), {})

local tagged = root .. "/contests/r7/A/main.cpp"
vim.cmd.edit(vim.fn.fnameescape(tagged))
api.nvim_buf_set_lines(0, 0, 0, false, { "// tags: binary search, greedy" })
vim.cmd("silent write")
t.eq("writing a file copies its tags into the sidecar", sidecar.get_entry(tagged, "tags"), { "binary search", "greedy" })
t.eq("found by a search", (function()
    local found = {}
    open_picker()
    api.nvim_buf_set_lines(0, 0, -1, false, { "greedy" })
    press("<Down><Up>")
    found = { listed_rows("contests"), listed_rows() }
    close_picker()
    return found
end)(), { { "" }, { "A. Apples" } })
vim.cmd.edit(vim.fn.fnameescape(tagged))
api.nvim_buf_set_lines(0, 0, 1, false, {})
vim.cmd("silent write")
t.eq("and a write without them takes them out", sidecar.read(root .. "/contests/r7/A").tags, nil)
vim.cmd("silent bwipeout!")
t.write(root .. "/contests/r7/B", "main.cpp", "// tag: two pointers\nint main() {}\n")
vim.cmd.edit(vim.fn.fnameescape(root .. "/contests/r7/B/main.cpp"))
t.eq("tags written elsewhere are copied when the file is read", sidecar.get_entry(root .. "/contests/r7/B/main.cpp", "tags"), { "two pointers" })
vim.cmd("silent bwipeout!")
t.write(root .. "/contests/r7/B", "gen.py", "# tags: count subsets\nprint(1)\n")
vim.cmd.edit(vim.fn.fnameescape(root .. "/contests/r7/B/gen.py"))
t.eq("any file beside a sidecar has its tags copied", sidecar.get_entry(root .. "/contests/r7/B/gen.py", "tags"), { "count subsets" })
vim.cmd("silent bwipeout!")
t.eq("its problem found by them, once", (function()
    open_picker()
    api.nvim_buf_set_lines(0, 0, -1, false, { "count subsets" })
    press("<Down><Up>")
    local found = listed_rows()
    close_picker()
    return found
end)(), { "B. Bananas" })
local setup_now = vim.deepcopy(require("tuna.config").current_setup)
require("tuna").setup({
    downloaded_problems_path = setup_now.downloaded_problems_path,
    downloaded_contests_directory = setup_now.downloaded_contests_directory,
    recent = setup_now.recent,
    search = { tags = false },
})
local before_off = require("tuna.utils").read_file(root .. "/contests/r7/B/.tuna.json")
t.write(root .. "/contests/r7/B", "gen.py", "# tags: other\nprint(1)\n")
vim.cmd.edit(vim.fn.fnameescape(root .. "/contests/r7/B/gen.py"))
vim.cmd("silent write")
t.eq("with tags off nothing is copied", require("tuna.utils").read_file(root .. "/contests/r7/B/.tuna.json"), before_off)
vim.cmd("silent bwipeout!")
require("tuna").setup({
    downloaded_problems_path = setup_now.downloaded_problems_path,
    downloaded_contests_directory = setup_now.downloaded_contests_directory,
    recent = setup_now.recent,
})
local loose = vim.fs.normalize(t.tempdir())
t.write(loose, "main.cpp", "// tags: dp\nint main() {}\n")
vim.cmd.edit(vim.fn.fnameescape(loose .. "/main.cpp"))
vim.cmd("silent write")
t.eq("a file with no sidecar is left without one", vim.uv.fs_stat(loose .. "/.tuna.json"), nil)
vim.cmd("silent bwipeout!")
vim.fn.delete(loose, "rf")
vim.cmd.edit(vim.fn.fnameescape(root .. "/flat/A.cpp"))

-- What it says when there is nothing to show, and when it stopped short.
-- A picker closed for having nothing to show leaves insert mode, which clears the command line:
-- what the walk has to say comes after that, or it is gone before it can be read.
local said, open_when_said, mode_when_said = {}, {}, {}
local quiet = vim.notify
vim.notify = function(msg)
    said[#said + 1] = msg
    open_when_said[#open_when_said + 1] = list_buffer() ~= nil
    mode_when_said[#mode_when_said + 1] = api.nvim_get_mode().mode
end
local function search_with(opts)
    said = {}
    require("tuna").setup(opts)
    search.open(api.nvim_get_current_buf())
    vim.wait(1000, function()
        return #said > 0
    end, 5)
    return table.concat(said, " ")
end
local empty = vim.fs.normalize(t.tempdir())
t.has("with nothing under the roots it says what is listed", search_with({
    downloaded_problems_path = empty .. "/$(PROBLEM).$(FEXT)",
    downloaded_contests_directory = empty .. "/$(CONTEST)",
}), "only problems downloaded or submitted")
vim.wait(100, function()
    return not list_buffer()
end, 5)
t.eq("and closes the picker", list_buffer(), nil)
t.eq("saying so once it has closed", open_when_said[#open_when_said], false)
t.has("a walk stopped by its budget says so", search_with({
    downloaded_problems_path = root .. "/$(PROBLEM)/main.$(FEXT)",
    downloaded_contests_directory = root .. "/$(CONTEST)",
    search = { max_entries = 1 },
}), "stopped after 1 entries")
-- A tree of its own: its one problem's folder is listed first, and the budget runs out on the
-- folders after it, which are what a walk cut short leaves out.
local short = vim.fs.normalize(t.tempdir())
problem(short .. "/a", "main.cpp", "Kiwis", nil, "https://x.test/kiwis")
for i = 1, 20 do
    vim.fn.mkdir(("%s/z%02d"):format(short, i), "p")
end
t.has("a walk stopped short that still found rows says so", search_with({
    downloaded_problems_path = short .. "/$(PROBLEM)/main.$(FEXT)",
    downloaded_contests_directory = short .. "/$(CONTEST)",
    search = { max_entries = 5 },
}), "stopped after 5 entries")
t.eq("at once, its picker left open", open_when_said[#open_when_said], true)
close_picker()

-- Typing, as the picker opens from a key: closed, its notice waits for insert mode to end.
local empty_paths = {
    downloaded_problems_path = empty .. "/$(PROBLEM).$(FEXT)",
    downloaded_contests_directory = empty .. "/$(CONTEST)",
}
require("tuna").setup(empty_paths)
said, mode_when_said = {}, {}
function _G.tuna_search_now()
    search.open(api.nvim_get_current_buf())
end
function _G.tuna_until_closed()
    vim.wait(1000, function()
        return list_buffer() == nil
    end, 5)
end
press("<Cmd>lua tuna_search_now()<CR><Cmd>lua tuna_until_closed()<CR>")
vim.wait(1000, function()
    return #said > 0
end, 5)
t.eq("a picker closed while typing says why once insert mode is left", { #said, mode_when_said[1] }, { 1, "n" })

-- One already dismissed says it at once, whatever mode another float or buffer is in.
said, mode_when_said = {}, {}
local widgets = require("tuna.ui.widgets")
function _G.tuna_search_then_other()
    search.open(api.nvim_get_current_buf())
    widgets.menu({ "other" }, "another", function() end, nil, nil, nil, {
        search = function()
            return { 1 }
        end,
    })
end
function _G.tuna_until_said()
    vim.wait(1000, function()
        return #said > 0
    end, 5)
end
press("<Cmd>lua tuna_search_then_other()<CR><Cmd>lua tuna_until_said()<CR>")
t.eq("one already replaced says it at once, not when some other typing ends", { #said, mode_when_said[1] }, { 1, "i" })
for _, w in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_is_valid(w) and api.nvim_win_get_config(w).relative ~= "" then
        pcall(api.nvim_win_close, w, true)
    end
end
vim.cmd.stopinsert()
vim.notify = quiet

vim.fn.delete(root, "rf")
vim.fn.delete(empty, "rf")
vim.fn.delete(short, "rf")
t.report()
