-- lua/tuna/workspace/library.lua
--
-- `:Tuna lib` — pull a piece of your own algorithm library into the file you are
-- writing. A competitive programmer keeps a folder of reference implementations and
-- copies from it constantly; doing that by hand means leaving the problem, finding the
-- file, remembering which part of it matters, and pasting it at the right indentation.
--
-- The library is just source files, so nothing has to be maintained in a special
-- format: the pieces worth copying are marked in place with a pair of comments,
--
--     // TUNALIB: binary exp start
--     ll bexp(ll n, ll m) { … }
--     // TUNALIB: binary exp end
--
-- and everything around them (the includes, the `main`, the scratch code they were
-- tested with) is ignored. The marker word is `library.marker`, and the guards are
-- recognized anywhere in a line, so the comment syntax of any language works. The comment
-- block right under a start guard is the snippet's notes: what it does and how it is
-- called, and from a line starting `Complexity:` to the block's end, its complexity.
-- They are read in the picker and never inserted. Any other line inside a snippet carrying
-- the marker is a directive, for tuna or another tool reading the library, and is neither
-- notes nor code: tuna reads `needs <name>` (another snippet this one uses without holding
-- it), shown after the notes, and passes over the rest (`no pdf`, for a printing script).
--
-- Some things worth keeping need no program around them (the pragmas to paste, the right way
-- to take a logarithm): Markdown files in the library hold them as notes, one per heading,
-- prose and code blocks together, inserted a block at a time.
--
-- One picker holds the whole library: every snippet, every note, and every file with no guards
-- in it whole, listed by name. Typing narrows it, matching what you remember
-- of a snippet, its name, its file ("it's in fenwick.cpp"), its notes ("range query") or a
-- piece of its code ("the one with `parent[`"), and the notes, complexity and code under
-- the cursor are shown beside the list, in panes that can be entered and read like a buffer
-- before it is inserted. Only files with the current file's extension are listed (a C++ problem
-- gets the C++ library), and a snippet is pasted below the cursor at the indentation a line
-- typed there would get.

local utils = require("tuna.utils")
local config = require("tuna.config")

local M = {}

---One piece of the library: a guarded snippet, a whole file with no guards, or a note.
---@class tuna.Snippet
---@field name string
---@field lines string[] its code, without its notes; a note's Markdown, its heading left out
---@field first integer the line of its file its code starts on; a note's heading's
---@field note boolean? a note of a Markdown file, inserted a code block at a time
---@field blocks { from: integer, to: integer, lang: string, lines: string[] }[]? a note's code
---  blocks, `from` and `to` its fences' places in `lines`
---@field notes string[] the comment block under its start guard, without the comment leader
---  and without its complexity
---@field complexity string[] the notes from the line starting `Complexity:` to their end, the
---  label left out
---@field needs string[] the snippets its `needs` directives name, in their order
---@field file string? its file, relative to the library root
---@field path string? its file's absolute path
---@field whole boolean? a whole file rather than a guarded snippet
---@field version integer? its place among the snippets of its exact name, when there are several
---@field body string? its code, lowercased with whitespace removed, for searching
---@field said string? its notes, what it needs and its complexity, the same way

--------------------------------------------------------------------------------
-- Scanning
--------------------------------------------------------------------------------

---The configured library directories, expanded.
---@param cfg table
---@return string[]
local function roots(cfg)
    local spec = (cfg.library or {}).path
    if not spec then
        return {}
    end
    local out = {}
    for _, p in ipairs(type(spec) == "table" and spec or { spec }) do
        local dir = utils.normalize_path(utils.expand_home(p))
        if utils.directory_exists(dir) then
            out[#out + 1] = dir
        end
    end
    return out
end

---Every library file with extension `ext` (or one of a list), as { path, rel, ext } sorted by
---`rel`, in one walk of the library however many extensions are asked for.
---@param cfg table
---@param ext string|string[]
---@return { path: string, rel: string, ext: string }[]
function M.files(cfg, ext)
    local lib = cfg.library or {}
    local wanted = {}
    for _, e in ipairs(type(ext) == "table" and ext or { ext }) do
        wanted[e] = true
    end
    local out = {}
    for _, root in ipairs(roots(cfg)) do
        local ok = pcall(function()
            -- Dot-directories and dotfiles are never library code, at any depth: `vim.fs.dir`
            -- hands `skip` and the loop paths relative to the root, so each is judged by its
            -- own name.
            local function visible(rel)
                return vim.fs.basename(rel):sub(1, 1) ~= "."
            end
            for name, typ in vim.fs.dir(root, { depth = lib.depth, skip = visible }) do
                local own = name:match("%.([^./]+)$")
                if typ == "file" and visible(name) and wanted[own] then
                    out[#out + 1] = { path = root .. "/" .. name, rel = name, ext = own }
                end
            end
        end)
        if not ok then
            utils.notify("library: could not read '" .. root .. "'.", "WARN")
        end
    end
    table.sort(out, function(a, b)
        return a.rel < b.rel
    end)
    return out
end

---Split a snippet's notes at the line starting `Complexity:`, which with every line after it
---is its complexity, without the label: a complexity a formatter wrapped onto several lines is
---still whole, and the picker's pane that shows it is titled with the label already.
---@param snippet table
local function split_complexity(snippet)
    snippet.complexity = {}
    for i, note in ipairs(snippet.notes) do
        if note:find("^Complexity:") then
            snippet.complexity = vim.list_slice(snippet.notes, i)
            snippet.complexity[1] = note:gsub("^Complexity:%s*", "")
            snippet.notes = vim.list_slice(snippet.notes, 1, i - 1)
            return
        end
    end
end

---Parse the guarded snippets out of a file's lines.
---
---A guard is any line containing `<marker>: <name> start` / `<marker>: <name> end`, so
---it works whatever the language's comment syntax is. The guard lines themselves are
---not part of the snippet. An unclosed guard is reported rather than silently swallowed
---— a typo'd `end` would otherwise make a snippet mysteriously reach to end of file.
---
---The lines right under a start guard that begin with the guard's own comment leader (what
---comes before the marker on its line, `//`, `#`, `--`) are the snippet's notes, up to the
---first line that is not one: a blank line ends them.
---
---Any other line inside a guard holding the marker is a directive, `<marker>: <words>`, kept
---out of the notes and the code wherever it stands. A directive outside every guard is
---passed over with the rest of the file.
---@param lines string[]
---@param marker string
---@return tuna.Snippet[] snippets, string? warning
function M.parse(lines, marker)
    -- The marker is a word of the user's, matched as written: one holding a character a
    -- pattern reads (`MY-LIB`) would otherwise match nothing, or more than itself.
    marker = vim.pesc(marker)
    local open_pat = "^(.-)" .. marker .. ":%s*(.-)%s+start%s*$"
    local close_pat = marker .. ":%s*(.-)%s+end%s*$"
    local directive_pat = marker .. ":%s*(.-)%s*$"
    local out, current, unclosed = {}, nil, nil
    -- The comment leader of the open guard while its notes are being read, nil once they end.
    local leader
    for i, line in ipairs(lines) do
        local trimmed = vim.trim(line)
        local lead, opened = trimmed:match(open_pat)
        local closed = trimmed:match(close_pat)
        local directive = current and not opened and not closed and trimmed:match(directive_pat)
        if closed and current and current.name == closed then
            split_complexity(current)
            out[#out + 1] = current
            current = nil
        elseif opened then
            if current then
                unclosed = current.name -- a new guard before the previous one closed
            end
            current = { name = opened, lines = {}, first = i + 1, notes = {}, needs = {} }
            leader = vim.trim(lead)
            leader = leader ~= "" and leader or nil
        elseif directive then
            local need = directive:match("^[Nn][Ee][Ee][Dd][Ss]%s+(.+)$")
            if need then
                current.needs[#current.needs + 1] = need
            end
            -- Among the notes, or above the code, the code still starts after it.
            if #current.lines == 0 then
                current.first = i + 1
            end
        elseif current then
            if leader and trimmed:sub(1, #leader) == leader then
                current.notes[#current.notes + 1] = (trimmed:sub(#leader + 1):gsub("^ ", ""))
                current.first = i + 1
            else
                leader = nil
                current.lines[#current.lines + 1] = line
            end
        end
    end
    if current then
        unclosed = current.name
    end
    return out, unclosed and ("unclosed '" .. unclosed .. "' guard") or nil
end

---The snippets of one library file, warning about an unclosed guard in it. The picker reads
---every file once, when it opens, so the warning comes once however often it is searched.
---@param file { path: string, rel: string }
---@param cfg table
---@return tuna.Snippet[] snippets
---@return string[] lines the file's own, for one listed whole
local function snippets_of(file, cfg)
    local lines = vim.split(utils.read_file(file.path) or "", "\n", { plain = true })
    local snips, warning = M.parse(lines, (cfg.library or {}).marker or "TUNALIB")
    if warning then
        utils.notify(("library: %s in %s."):format(warning, file.rel), "WARN")
    end
    for _, s in ipairs(snips) do
        s.file = file.rel
        s.path = file.path
    end
    return snips, lines
end

---The fence a line opens or closes a code block with, ``` or ~~~ (three or more), and what
---follows it: a block's info string, whose first word is its language.
---@param line string
---@return string? fence, string info
local function fence_of(line)
    local fence, info = line:match("^%s*(```+)%s*(.-)%s*$")
    if not fence then
        fence, info = line:match("^%s*(~~~+)%s*(.-)%s*$")
    end
    return fence, info or ""
end

---The code blocks of `lines`, each `{ from, to, lang, lines }`: the lines of its two fences
---(`to` the last line for one left open), the first word of its info string lowercased, and
---what is between them. A block closes on a fence of its own character, at least as long, with
---nothing after it, as Markdown closes one.
---@param lines string[]
---@return { from: integer, to: integer, lang: string, lines: string[] }[] blocks
---@return boolean unclosed
local function blocks_of(lines)
    local out, open = {}, nil
    for i, line in ipairs(lines) do
        local fence, info = fence_of(line)
        if open then
            local same = fence and fence:sub(1, 1) == open.fence:sub(1, 1) and #fence >= #open.fence
            if same and info == "" then
                open.to = i
                out[#out + 1] = open
                open = nil
            else
                open.lines[#open.lines + 1] = line
            end
        elseif fence then
            local lang = (info:match("^%S*") or ""):lower()
            open = { from = i, fence = fence, lang = lang, lines = {} }
        end
    end
    if open then
        open.to = #lines
        out[#out + 1] = open
    end
    for _, b in ipairs(out) do
        b.fence = nil
    end
    return out, open ~= nil
end

---The notes of a Markdown file's lines. Each heading of the shallowest level holding two or more
---starts one, named by its text, holding everything up to the next heading of that level or a
---shallower one (deeper headings included). A shallower heading is the file's title, or a
---part's, passed over with what it holds before the next note: `# Tips` over `## log2` and
---`## pragmas` is two notes, as are `# log2` and `# pragmas` alone. A file whose every level
---holds one heading is one note, named by the shallowest, and a file with no heading is one
---note, unnamed here (the caller names it after its file). A line holding `<marker>:` outside a
---code block is a directive, as in a snippet, written in an HTML comment so Markdown shows
---nothing of it; a `#` inside a block, or one with no text after it, starts no note. A note's
---name leaves out the backticks of its heading's inline code.
---@param lines string[]
---@param marker string
---@return { name: string?, first: integer, lines: string[], needs: string[], blocks: table[] }[]
---  notes
---@return string? warning
function M.parse_notes(lines, marker)
    local blocks, unclosed = blocks_of(lines)
    -- Which lines are inside a block (its fences included), where `#` is code.
    local coded = {}
    for _, b in ipairs(blocks) do
        for i = b.from, b.to do
            coded[i] = true
        end
    end
    local headings, per_level = {}, {}
    for i, line in ipairs(lines) do
        local hashes, text = line:match("^ ? ? ?(#+)%s+(.-)%s*$")
        -- A name is said and searched as plain text: `log2` in a heading names the note log2.
        text = text and text:gsub("%s+#+$", ""):gsub("`", "")
        if not coded[i] and hashes and #hashes <= 6 and text ~= "" then
            headings[#headings + 1] = { at = i, level = #hashes, name = text }
            per_level[#hashes] = (per_level[#hashes] or 0) + 1
        end
    end
    -- The shallowest level of two or more, else, every level holding one, the shallowest.
    local top
    for level = 1, 6 do
        if (per_level[level] or 0) >= 2 then
            top = level
            break
        end
    end
    for level = 1, 6 do
        if not top and per_level[level] then
            top = level
        end
    end
    local starts, ends = {}, {}
    for _, h in ipairs(headings) do
        if h.level == top then
            starts[#starts + 1] = h
        end
        -- A note ends at the next heading of its level or a shallower one.
        if h.level <= (top or 0) then
            ends[#ends + 1] = h.at
        end
    end
    if #starts == 0 then
        starts = { { at = 0 } }
    end
    ---The last line of the note starting on line `at`.
    local function stop_of(at)
        for _, e in ipairs(ends) do
            if e > at then
                return e - 1
            end
        end
        return #lines
    end

    local directive_pat = vim.pesc(marker) .. ":%s*(.-)%s*$"
    local out = {}
    for _, h in ipairs(starts) do
        local stop = stop_of(h.at)
        local body, needs = {}, {}
        for i = h.at + 1, stop do
            local words = not coded[i] and lines[i]:match(directive_pat)
            if words then
                local need = words:gsub("%s*%-%->$", ""):match("^[Nn][Ee][Ee][Dd][Ss]%s+(.+)$")
                if need then
                    needs[#needs + 1] = need
                end
            else
                body[#body + 1] = lines[i]
            end
        end
        while body[1] and vim.trim(body[1]) == "" do
            table.remove(body, 1)
        end
        while body[#body] and vim.trim(body[#body]) == "" do
            table.remove(body)
        end
        out[#out + 1] = {
            name = h.name,
            first = math.max(h.at, 1),
            lines = body,
            needs = needs,
            blocks = (blocks_of(body)),
        }
    end
    return out, unclosed and "unclosed code block" or nil
end

---The notes of one Markdown file of the library, as entries of the picker, warning about a code
---block left open in it.
---@param file { path: string, rel: string }
---@param cfg table
---@return tuna.Snippet[]
local function notes_of_file(file, cfg)
    local lines = vim.split(utils.read_file(file.path) or "", "\n", { plain = true })
    local notes, warning = M.parse_notes(lines, (cfg.library or {}).marker or "TUNALIB")
    if warning then
        utils.notify(("library: %s in %s."):format(warning, file.rel), "WARN")
    end
    local out = {}
    for _, n in ipairs(notes) do
        if n.name or #n.lines > 0 then
            out[#out + 1] = {
                name = n.name or file.rel,
                whole = n.name == nil or nil,
                note = true,
                file = file.rel,
                path = file.path,
                first = n.first,
                lines = n.lines,
                blocks = n.blocks,
                needs = n.needs,
                notes = {},
                complexity = {},
            }
        end
    end
    return out
end

--------------------------------------------------------------------------------
-- Insertion
--------------------------------------------------------------------------------

---Strip the snippet's own indentation and apply `indent`, so a helper stored at top level
---lands correctly inside a function (and vice versa). Blank lines stay blank rather than
---collecting trailing whitespace.
---@param lines string[]
---@param indent string
---@return string[]
local function reindent(lines, indent)
    local base
    for _, l in ipairs(lines) do
        if vim.trim(l) ~= "" then
            local lead = l:match("^[ \t]*")
            if not base or #lead < #base then
                base = lead
            end
        end
    end
    base = base or ""
    local out = {}
    for i, l in ipairs(lines) do
        if vim.trim(l) == "" then
            out[i] = ""
        else
            out[i] = indent .. (l:sub(1, #base) == base and l:sub(#base + 1) or vim.trim(l))
        end
    end
    return out
end

---The indentation, in columns, the current buffer's own rules give line `lnum`, the one a line
---typed there would get: `indentexpr`, else `cindent`, else `lisp`, else the line above's, as
---`autoindent` copies it. Not the cursor line's: a block's opening line, or a blank line inside
---it, has none, where what goes under it belongs a level deeper.
---@param lnum integer
---@return integer
local function indent_for(lnum)
    local cols = -1
    if vim.bo.indentexpr ~= "" then
        vim.v.lnum = lnum
        local ok, got = pcall(vim.api.nvim_eval, vim.bo.indentexpr)
        cols = ok and tonumber(got) or -1
    elseif vim.bo.cindent then
        cols = vim.fn.cindent(lnum)
    elseif vim.bo.lisp then
        cols = vim.fn.lispindent(lnum)
    end
    if cols < 0 then
        local above = vim.fn.prevnonblank(lnum - 1)
        cols = above > 0 and vim.fn.indent(above) or 0
    end
    return cols
end

---`cols` of indentation as the current buffer writes it: spaces, or tabs then spaces.
---@param cols integer
---@return string
local function indent_text(cols)
    if vim.bo.expandtab then
        return string.rep(" ", cols)
    end
    local ts = vim.bo.tabstop
    return string.rep("\t", math.floor(cols / ts)) .. string.rep(" ", cols % ts)
end

---Insert a snippet below the cursor, at the indentation a line typed there would get, and
---leave the cursor on its first line.
---@param snippet tuna.Snippet
---@param bufnr integer
function M.insert(snippet, bufnr)
    local win = vim.fn.bufwinid(bufnr)
    local row = win ~= -1 and vim.api.nvim_win_get_cursor(win)[1] or vim.api.nvim_buf_line_count(bufnr)

    -- Trim blank lines at either end: where the snippet sits is the caller's business.
    local lines = vim.deepcopy(snippet.lines)
    while lines[1] and vim.trim(lines[1]) == "" do
        table.remove(lines, 1)
    end
    while lines[#lines] and vim.trim(lines[#lines]) == "" do
        table.remove(lines)
    end
    if #lines == 0 then
        utils.notify("library: '" .. snippet.name .. "' is empty.", "WARN")
        return
    end

    -- In place first, then indented: a C rule reads the line it indents (a `}`, a label).
    local body = reindent(lines, "")
    vim.api.nvim_buf_set_lines(bufnr, row, row, false, body)
    -- On the line it measures, where `indentexpr` expects the cursor (some read `line('.')`).
    local function measure()
        return indent_text(indent_for(row + 1))
    end
    local indent
    if win ~= -1 then
        vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
        indent = vim.api.nvim_win_call(win, measure)
    else
        indent = vim.api.nvim_buf_call(bufnr, measure)
    end
    vim.api.nvim_buf_set_lines(bufnr, row, row + #body, false, reindent(body, indent))
    if win ~= -1 then
        pcall(vim.api.nvim_win_set_cursor, win, { row + 1, #indent })
    end
    utils.notify(
        ("library: inserted '%s'%s (%d line%s)."):format(
            snippet.name,
            snippet.file and (" from " .. snippet.file) or "",
            #lines,
            #lines == 1 and "" or "s"
        ),
        "INFO"
    )
end

--------------------------------------------------------------------------------
-- Pickers
--------------------------------------------------------------------------------

---A snippet's notes as the picker shows them: what it needs closes them, so the prose reads
---first and the snippets to fetch with it are where the eye lands before the code.
---@param e tuna.Snippet
---@return string[]
local function notes_of(e)
    local out = vim.list_extend({}, e.notes)
    for _, name in ipairs(e.needs) do
        out[#out + 1] = "needs " .. name
    end
    return out
end

---What the picker's panes show for `e`: a snippet's notes, complexity and code, or a note in
---the pane of its own, what it needs closing it as it closes a snippet's notes. Each leaves out
---(`false`) the panes of the other kind.
---@param e tuna.Snippet
---@return table[]
local function panes_of(e)
    local title = e.whole and e.file or (e.file .. ":" .. e.first)
    if e.note then
        local lines = vim.list_extend({}, e.lines)
        if #e.needs > 0 and #lines > 0 then
            lines[#lines + 1] = ""
        end
        lines = vim.list_extend(lines, notes_of(e))
        return { false, false, false, { title = title, lines = lines } }
    end
    return {
        { lines = notes_of(e) },
        { lines = e.complexity },
        { title = title, lines = e.lines },
        false,
    }
end

---What `<CR>` inserts of `e`, pressed in preview pane `pane` on line `lnum`, or in the search or
---the list (both nil): a snippet whole from anywhere; of a note, the code block under the cursor
---in its pane, or from the search and the list its only block. Nothing (a note with no block, or
---several, or the cursor on its prose) leaves the picker open, as it was.
---@param e tuna.Snippet
---@param pane integer?
---@param lnum integer?
---@return tuna.Snippet?
local function pick(e, pane, lnum)
    if not e.note then
        return e
    end
    local block
    if pane then
        for _, b in ipairs(e.blocks) do
            if lnum and lnum >= b.from and lnum <= b.to then
                block = b
            end
        end
    elseif #e.blocks == 1 then
        block = e.blocks[1]
    end
    return block and { name = e.name, file = e.file, lines = block.lines } or nil
end

---Whether note `e` is for a buffer of extension `ext` (filetype `ft`): unless every one of its
---code blocks names another language, so a C++ problem is never offered a Python note. A block
---naming none, and a note of prose alone, are for every language. A block's language is read as
---an extension too (`cc`, `py`), as a fence names one either way.
---@param e tuna.Snippet
---@param ext string
---@param ft string
---@return boolean
local function speaks(e, ext, ft)
    if #e.blocks == 0 then
        return true
    end
    for _, b in ipairs(e.blocks) do
        local lang = b.lang
        if lang == "" or lang == ext or lang == ft then
            return true
        end
        if vim.filetype.match({ filename = "x." .. lang }) == ft then
            return true
        end
    end
    return false
end

---The picker's panes beside the list: the notes, the complexity and the code, coloured as the
---language of `ext`, each following the entry under the cursor. The complexity has a pane of
---its own, so it is in the same place for every entry and long notes never push it out of
---view. The notes and complexity panes are as tall as the longest of theirs in the library,
---so they do not jump from entry to entry, and neither is drawn when nothing in the library
---has one. A note has a pane of its own, the column's height, shown instead of the three. The
---picker's size is `library.width`/`height`, else the runner UI's (`popup_ui`).
---@param ext string extension whose language colours the code
---@param all tuna.Snippet[]
---@param cfg table
---@return table preview
local function preview_opts(ext, all, cfg)
    local cols, rows = utils.get_ui_size()
    return {
        beside = {
            width = math.floor(cols * (cfg.library.width or cfg.popup_ui.width) + 0.5),
            height = math.floor(rows * (cfg.library.height or cfg.popup_ui.height) + 0.5),
        },
        panes = {
            { title = "notes", fit = true, wrap = true },
            { title = "complexity", fit = true, wrap = true, readout = true },
            { filetype = vim.filetype.match({ filename = "x." .. ext }) or ext, selectable = true },
            -- A note's pane, over the three: Markdown, wrapped, for the whole picker, so moving
            -- between snippets and notes only hides and shows windows.
            { filetype = "markdown", alone = true, wrap = true, selectable = true },
        },
        content = function(idx)
            return panes_of(all[idx])
        end,
    }
end

---The current file's extension — the library is language-specific, so a C++ problem
---never offers Python snippets.
---@param bufnr integer
---@return string?
local function buffer_ext(bufnr)
    local name = vim.api.nvim_buf_get_name(bufnr)
    local ext = name ~= "" and vim.fn.fnamemodify(name, ":e") or ""
    return ext ~= "" and ext or nil
end

---Resolve the config and the buffer's extension, and check the library is configured.
---@param bufnr integer
---@return table? cfg, string? ext
local function picker_context(bufnr)
    config.load_buffer_config(bufnr)
    local cfg = config.get_buffer_config(bufnr)
    local ext = buffer_ext(bufnr)
    if not ext then
        utils.notify("library: this buffer has no file extension, so no library to match it.", "WARN")
        return nil
    end
    if #roots(cfg) == 0 then
        utils.notify("library: set `library.path` to your snippet directory first.", "WARN")
        return nil
    end
    return cfg, ext
end

---Everything insertable in the library for `ext`, sorted by name: every guarded snippet,
---and every file with no guards as a single whole-file entry, so a library that hasn't
---been marked up yet can still be picked from. Each entry carries its `body` for the
---search, and entries of one exact name their `version`, in file and line order, so a
---snippet keeps its number from one opening to the next.
---@param cfg table
---@param ext string
---@return tuna.Snippet[]
local function catalogue(cfg, ext)
    local all = {}
    local ft = vim.filetype.match({ filename = "x." .. ext }) or ext
    -- One walk for the source files and the Markdown ones, which are notes whatever the
    -- buffer's language and never read as source, a `.md` buffer's included.
    for _, f in ipairs(M.files(cfg, { ext, "md" })) do
        if f.ext == "md" then
            for _, n in ipairs(notes_of_file(f, cfg)) do
                if speaks(n, ext, ft) then
                    all[#all + 1] = n
                end
            end
        else
            local snips, lines = snippets_of(f, cfg)
            if #snips > 0 then
                vim.list_extend(all, snips)
            else
                all[#all + 1] = {
                    name = f.rel,
                    file = f.rel,
                    path = f.path,
                    first = 1,
                    whole = true,
                    notes = {},
                    complexity = {},
                    needs = {},
                    lines = lines,
                }
            end
        end
    end
    -- A `needs` naming nothing in the library is a snippet renamed from under it, or a typo,
    -- said once as the picker opens. Names are matched in any case, as they are searched.
    local named = {}
    for _, e in ipairs(all) do
        named[e.name:lower()] = true
    end
    for _, e in ipairs(all) do
        for _, name in ipairs(e.needs) do
            if not named[name:lower()] then
                local said = "library: '%s' in %s needs '%s', and nothing in the library has that"
                    .. " name."
                utils.notify(said:format(e.name, e.file, name), "WARN")
            end
        end
    end
    -- Lowercase and without whitespace, so a search for code matches however it was
    -- spaced: `bit[idx]+=delta` finds a line written with spaces around the operators, and
    -- `range query` notes wrapped between the two words.
    local function key(lines)
        return (table.concat(lines, "\n"):lower():gsub("%s+", ""))
    end
    for _, e in ipairs(all) do
        if e.note then
            -- A note's prose is what it says, its blocks its code.
            local code, prose, coded = {}, {}, {}
            for _, b in ipairs(e.blocks) do
                vim.list_extend(code, b.lines)
                for i = b.from, b.to do
                    coded[i] = true
                end
            end
            for i, l in ipairs(e.lines) do
                if not coded[i] then
                    prose[#prose + 1] = l
                end
            end
            e.body = key(code)
            e.said = key(vim.list_extend(prose, notes_of(e)))
        else
            e.body = key(e.lines)
            e.said = key(vim.list_extend(notes_of(e), e.complexity))
        end
    end
    table.sort(all, function(a, b)
        if a.name ~= b.name then
            return a.name < b.name
        end
        if a.file ~= b.file then
            return a.file < b.file
        end
        return a.first < b.first
    end)
    for i, e in ipairs(all) do
        local before, after = all[i - 1], all[i + 1]
        if before and before.name == e.name then
            e.version = before.version + 1
        elseif after and after.name == e.name then
            e.version = 1
        end
    end
    return all
end

---The entries a search shows, in order, as indices into `all`. Nothing typed shows them
---all. Otherwise the entries whose name and file fuzzy-match come first, best match
---first, the words typed matched in any order; then the entries whose notes contain what
---was typed; then those whose code does. Fuzzy matching stops at the name and file: a
---body is thousands of characters, in which nearly anything typed is scattered somewhere,
---so it would match every entry.
---@param all tuna.Snippet[]
---@param query string
---@return integer[]
local function rank(all, query)
    local out = {}
    local needle = query:lower():gsub("%s+", "")
    if needle == "" then
        for i = 1, #all do
            out[i] = i
        end
        return out
    end
    local keyed = {}
    for i, e in ipairs(all) do
        keyed[i] = { text = e.name .. " " .. e.file, idx = i }
    end
    local taken = {}
    for _, k in ipairs(vim.fn.matchfuzzy(keyed, vim.trim(query:lower()), { key = "text" })) do
        out[#out + 1] = k.idx
        taken[k.idx] = true
    end
    for _, field in ipairs({ "said", "body" }) do
        for i, e in ipairs(all) do
            if not taken[i] and e[field]:find(needle, 1, true) then
                out[#out + 1] = i
                taken[i] = true
            end
        end
    end
    return out
end

---`:Tuna lib` — search the library and insert what is picked.
---@param bufnr integer? defaults to the current buffer
function M.open(bufnr)
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    local restore = vim.api.nvim_get_current_win()
    local cfg, ext = picker_context(bufnr)
    if not (cfg and ext) then
        return
    end

    local all = catalogue(cfg, ext)
    if #all == 0 then
        utils.notify("library: no ." .. ext .. " files in the library.", "WARN")
        return
    end

    -- Listed by name alone, so the list stays narrow beside the panes: the code pane's title
    -- names the file, a whole-file entry is named after its file, and a search still matches
    -- file names.
    local items = vim.tbl_map(function(e)
        return e.name
    end, all)
    local tags = {}
    for i, e in ipairs(all) do
        tags[i] = e.version and ("(%d)"):format(e.version) or nil
    end

    require("tuna.ui.widgets").menu(
        items,
        "library",
        function(_, picked)
            M.insert(picked, bufnr)
        end,
        restore,
        nil,
        preview_opts(ext, all, cfg),
        {
            search = function(query)
                return rank(all, query)
            end,
            tags = tags,
            choose = function(idx, pane, lnum)
                return pick(all[idx], pane, lnum)
            end,
        }
    )
end

M._test = { rank = rank, catalogue = catalogue, pick = pick }

return M
