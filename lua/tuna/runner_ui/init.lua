-- lua/tuna/runner_ui/init.lua
--
-- The runner UI: six panes over as many buffers (the "Run" status, the testcase
-- selector, and the Output, Expected Output, Input and Errors detail panes), kept in sync with
-- the runner's `tcdata`, with the inline testcase editing, the gates that settle an unsaved
-- edit or a testcase gone from disk, the diff, the zoom and the key legend.
--
-- Where the windows go is delegated to an interface module, `popup` (floats) or `split`
-- (native splits), selected by `runner_ui.interface`. The UI owns the buffers and hands the
-- interface a checked grid to place windows for; everything else here only touches
-- `windows[name].bufnr/winid`, and a pane the row's grid leaves out has no window.

local api = vim.api
local utils = require("tuna.utils")
local surface = require("tuna.ui.surface")
local diff = require("tuna.run.diff")
local layout_util = require("tuna.runner_ui.layout")
local SKIP = require("tuna.run.core").SKIP

local M = {}

-- The buffers behind the build step's panes, in the order its sources take them. They are
-- the detail panes' own: the build step shows no stdout, answer or input, so they are free
-- there, and borrowing them means the build step never makes a buffer of its own. Nothing a
-- user reads or writes names them on that row: the grid places a `build` cell, the titles
-- name the source, and the zoom keys zoom what is actually there (`zoom_opens`).
local BUILD_PANES = { "se", "so", "eo", "si" }

-- The action that zooms each detail pane on a testcase row. A mode may give a pane another on
-- the rows where it shows something else (`zoom_actions`, run-all's verdicts). The keys and,
-- with `runner_ui.show_title_keys`, the titles both read `zoom_opens`, so the two cannot
-- disagree.
local ZOOM_ACTIONS = { so = "zoom_stdout", eo = "zoom_expected", si = "zoom_input", se = "zoom_stderr" }

-- Every zoom key bound, each zooming the pane the row on screen gives its action, if any.
local ZOOM_KEYS = { "zoom_stdout", "zoom_expected", "zoom_input", "zoom_stderr", "zoom_verdicts" }

-- On the build step each source is opened by the key of the pane its program is about when a
-- testcase runs: the solution by its errors, the generator and the interactor by the input
-- (they are what writes it), the bruteforce by the answer (it writes that), the checker by the
-- output (it judges it). No run holds two sources on one key, so every pane there has its own.
local BUILD_ACTIONS = {
    solution = "zoom_stderr",
    generator = "zoom_input",
    interactor = "zoom_input",
    bruteforce = "zoom_expected",
    checker = "zoom_stdout",
}

---Bind `fn` to `key` in `mode` on buffer `buf`, without waiting for a longer key. Through the API
---directly, past `vim.keymap.set`'s handling of its arguments: a board binds hundreds of keys
---every time it opens.
---@param mode string
---@param buf integer
---@param key string
---@param fn function
local function bind(mode, buf, key, fn)
    api.nvim_buf_set_keymap(buf, mode, key, "", { callback = fn, nowait = true, noremap = true })
end

---Whether `layout` places the selector.
---@param layout table|string
---@return boolean
local function holds_selector(layout)
    if type(layout) == "string" then
        return layout == "tc"
    end
    for _, entry in ipairs(layout) do
        if holds_selector(entry[2]) then
            return true
        end
    end
    return false
end

---`layout` without the panes in `blank`: a level they empty goes with them, and a nested level
---left with one entry is that entry. The room they had goes to what is left beside them, shared
---by ratio, and never to the selector, which keeps its width and the Run pane's however many
---panes a row shows.
---@param layout table|string
---@param blank table<string, boolean>
---@param nested boolean? below the top level, which stays a list
---@return table|string|nil
local function leave_out(layout, blank, nested)
    if type(layout) == "string" then
        return not blank[layout] and layout or nil
    end
    local out, freed = {}, 0
    for _, entry in ipairs(layout) do
        local child = leave_out(entry[2], blank, true)
        if child then
            out[#out + 1] = { entry[1], child }
        else
            freed = freed + entry[1]
        end
    end
    local takers = 0
    for _, entry in ipairs(out) do
        takers = takers + (holds_selector(entry[2]) and 0 or entry[1])
    end
    if freed > 0 and takers > 0 then
        for _, entry in ipairs(out) do
            if not holds_selector(entry[2]) then
                entry[1] = entry[1] + freed * entry[1] / takers
            end
        end
    end
    if nested and #out == 1 then
        return out[1][2]
    end
    return #out > 0 and out or nil
end

---Split the grid's `build` cell into `panes`, one above the other, leaving the rest of the
---grid alone. A single pane takes the cell whole.
---@param layout table|string
---@param panes string[]
---@return table|string
local function stack_into(layout, panes)
    if type(layout) == "string" then
        if layout ~= "build" then
            return layout
        end
        if #panes == 1 then
            return panes[1]
        end
        local stack = {}
        for _, name in ipairs(panes) do
            stack[#stack + 1] = { 1, name }
        end
        return stack
    end
    local out = {}
    for i, entry in ipairs(layout) do
        out[i] = { entry[1], stack_into(entry[2], panes) }
    end
    return out
end

-- How wide the selector's label and verdict columns are while the pane holds them, and so the
-- most a verdict takes there.
local SELECTOR_WIDE = 10

---Give the selector the room it needs: a grid may give `tc` the share `fit` instead of a ratio,
---which becomes the ratio that lays it out `need.width` cells wide where its level divides
---width, `need.height` rows tall where it divides height (`size` the room this level divides),
---so the panes beside it share whatever the selector does not need.
---@param layout table|string
---@param need { width: integer, height: integer } the selector's size, borders included
---@param size { width: integer, height: integer } the room this level divides
---@param across boolean whether this level divides width (else height)
---@return table|string
local function fit_grid(layout, need, size, across)
    if type(layout) == "string" then
        return layout
    end
    local sum, count = 0, 0
    for _, entry in ipairs(layout) do
        if type(entry[1]) == "number" then
            sum, count = sum + entry[1], count + 1
        end
    end
    local room = across and size.width or size.height
    local want = across and need.width or need.height
    local ratios, total = {}, 0
    for i, entry in ipairs(layout) do
        local ratio = entry[1]
        if ratio == "fit" then
            if count == 0 then
                ratio = 1
            elseif room > want then
                ratio = want * sum / (room - want)
            else
                ratio = sum / count
            end
        end
        ratios[i], total = ratio, total + ratio
    end
    local out = {}
    for i, entry in ipairs(layout) do
        local share = math.floor(room * ratios[i] / total + 0.5)
        local inner = across and { width = share, height = size.height } or { width = size.width, height = share }
        out[i] = { ratios[i], fit_grid(entry[2], need, inner, not across) }
    end
    return out
end

-- Which runner each pane buffer belongs to (`M.owner_of`). A `:Tuna` command typed in a pane
-- is about the solution that pane is showing, and this answers "whose pane is this?" without
-- asking every mode module for its runners. Cleared when a UI goes: a pane buffer is wiped
-- with its window, and an entry left behind would point a command at a runner that is gone.
---@type table<integer, table>
local pane_owner = {}

-- The board searches apart from the files around it. Vim has one last search pattern and one
-- `hlsearch` state for every window, so a `/` typed in a testcase would light the solution's
-- lines, and an `n` in a pane would repeat the solution's search there and turn its highlight
-- back on. So the board keeps its own (`board`), put in place while the cursor is in a pane or
-- the zoom, and the one found there (`outer`) is put back when it leaves. One for every board,
-- as only one is on screen at a time. The swap is scheduled: autocmds put `v:hlsearch` back
-- when they end.
local search = {
    inside = false,
    board = { pattern = "", hlsearch = 0, forward = 1 },
    ---@type { pattern: string, hlsearch: integer, forward: integer }?
    outer = nil,
}
local search_group

local function follow_search()
    local inside = pane_owner[api.nvim_get_current_buf()] ~= nil
    if inside == search.inside then
        return
    end
    local here = { pattern = vim.fn.getreg("/"), hlsearch = vim.v.hlsearch, forward = vim.v.searchforward }
    local there = inside and search.board or search.outer or here
    if inside then
        search.outer = here
    else
        search.board = here
    end
    search.inside = inside
    vim.fn.setreg("/", there.pattern)
    vim.v.searchforward = there.forward
    -- After the pattern, which turns the highlight on. With no pattern Vim would light the last
    -- substitute pattern instead, the solution's.
    vim.v.hlsearch = there.pattern ~= "" and there.hlsearch or 0
end

local ns = api.nvim_create_namespace("tuna_runner_ui")
-- Its own namespace, so the diff can be painted and cleared without touching the
-- selector's status highlights.
local diff_ns = api.nvim_create_namespace("tuna_runner_diff")

--- How long after the last keystroke the expensive answers are worked out (ms): what
--- the panes really hold, and the diff marks over them.
local SETTLE_DELAY = 120
local augroup_counter = 0

-- The four detail panes, in the order they are filled.
local detail_windows = { "so", "eo", "si", "se" }

-- What a pane holding a program's own words shows of them, in bytes. Up to `maximum_output` may
-- be kept, and drawn whole, a pane of millions of lines makes every redraw, search and diff
-- slow. The input and the answer are the testcase's files, and saved from their panes, so they
-- are never cut.
local SHOWN = 1024 * 1024

---`text` as a pane of what a program said shows it: whole when it is short, else up to `SHOWN`
---bytes, cut at a line's end where there is one, under which a last line says how much is left
---out. Judging reads the whole of it.
---@param text string
---@return string shown, { bytes: integer, lines: integer }? kept how much of it is shown, when cut
local function shown_part(text)
    if #text <= SHOWN then
        return text, nil
    end
    local kept = text:sub(1, SHOWN):match("^.*\n") or text:sub(1, SHOWN)
    local _, breaks = kept:gsub("\n", "")
    local whole = kept:sub(-1) == "\n"
    local note = ("… %s more, not shown"):format(require("tuna.run.tools").size_words(#text - #kept))
    return kept .. (whole and "" or "\n") .. note, { bytes = #kept, lines = breaks + (whole and 0 or 1) }
end

---The first `n` lines of `text`.
---@param text string
---@param n integer
---@return string
local function first_lines(text, n)
    local at = 0 ---@type integer?
    for _ = 1, n do
        at = text:find("\n", at + 1, true)
        if not at then
            return text
        end
    end
    return text:sub(1, at - 1)
end

---@class tuna.RunnerUI
---@field runner tuna.RunnerCore
---@field config table
---@field interface table popup or split interface
---@field windows table<string, { bufnr: integer, winid: integer?, title: string, baseline: string[]?, cut: { bytes: integer, lines: integer }? }>
---@field ui_visible boolean
---@field update_windows boolean redraw the selector on next update
---@field update_details boolean redraw the detail panes on next update
---@field selected_row table? the row selected, the one the detail panes show
---@field selected_line integer? the line the selector last drew the selected row on
---@field diff_view boolean
---@field zoom_winid integer?
---@field zoomed string? which detail pane is zoomed
---@field drawn_row table? the row the panes were last laid out for
---@field drawn_titles table<string, string>? the panes' titles it laid out
---@field restore_winid integer?
---@field kind "popup"|"split" the interface in use
---@field grids table<string, { layout: table, grid: table }> grids checked, by option name
local RunnerUI = {}
RunnerUI.__index = RunnerUI

---Create a runner UI for `runner` (does not show it yet).
---@param runner tuna.RunnerCore
---@return tuna.RunnerUI
function M.new(runner)
    local kind = runner.config.runner_ui.interface
    if kind ~= "popup" and kind ~= "split" then
        utils.notify("runner_ui.interface is " .. vim.inspect(kind) .. ", using popup instead.", "WARN")
        kind = "popup"
    end
    return setmetatable({
        runner = runner,
        config = runner.config,
        kind = kind,
        interface = require("tuna.runner_ui." .. kind),
        windows = {},
        -- Every grid this board has checked, by option name (`checked_grid`).
        grids = {},
        ui_visible = false,
        update_windows = false,
        update_details = false,
        selected_row = nil,
        -- Whether the selector has been moved by hand. Until it has, the UI picks the row
        -- worth looking at (`follow_row`); afterwards the choice is the user's and nothing
        -- moves it out from under them.
        user_moved = false,
        diff_view = false,
        zoom_winid = nil,
        zoomed = nil,
        restore_winid = nil,
        -- Testcase edits typed into the Input/Expected panes but not yet written,
        -- keyed by testcase number so they survive moving to another row (and, in
        -- run-all, are shared by every solution's row for that testcase).
        pending = {},
    }, RunnerUI)
end

---@private
---Normalise a mapping spec (string or list) to a list of keys. Anything else —
---including the `false` a user writes to disable a mapping — is no keys, not an
---error when the UI opens.
local function as_list(maps)
    if type(maps) == "string" then
        return { maps }
    end
    return type(maps) == "table" and maps or {}
end

---@private
---Whether `winid` is one of this UI's panes.
---@param winid integer
---@return boolean
function RunnerUI:owns_win(winid)
    for _, w in pairs(self.windows) do
        if w.winid == winid then
            return true
        end
    end
    return false
end

---@private
---The row under the selector cursor (1:1 with `tcdata`).
---@return integer
function RunnerUI:cursor_tc()
    local tc = self.windows.tc
    if not (tc and tc.winid and api.nvim_win_is_valid(tc.winid)) then
        return 1
    end
    return api.nvim_win_get_cursor(tc.winid)[1]
end

--------------------------------------------------------------------------------
-- Inline testcase editing
--
-- The Input and Expected Output panes are ordinary, always-modifiable buffers:
-- there is no "start editing" key to learn, and nothing reaches disk until `:w`
-- (`BufWriteCmd`), exactly as a file buffer behaves. Edits you haven't written are
-- held per testcase number in `self.pending`, so moving to another row — or closing
-- and reopening the UI — doesn't discard them, and a row whose pane is dirty is not
-- overwritten by results landing underneath it.
--------------------------------------------------------------------------------

---@private
---The row selected, which the detail panes show. The selection is a row, not a line, so it
---stays on its row when rows are added, removed or renumbered around it. Once its row is gone
---(deleted, or the rows built anew by a run) it takes the row now on its line.
---@return table?
function RunnerUI:current_row()
    local rows = self.runner.tcdata
    if rows[1] and not (self.selected_row and self:row_index(self.selected_row)) then
        self.selected_row = rows[math.min(self.selected_line or 1, #rows)]
        self.update_details = true
    end
    return self.selected_row
end

---The selected row's line.
---@return integer?
function RunnerUI:selected_index()
    local tc = self:current_row()
    return tc and self:row_index(tc)
end

---@private
---The pane each `zoom_*` action zooms on `row`, as its title says. On the build step every pane
---holds a compiler's words, and each key opens the source whose role it stands for
---(`BUILD_ACTIONS`). Elsewhere each pane opens with its action (`ZOOM_ACTIONS`, or the one the
---mode gives it there), except one the row leaves out (`blank_panes`). An action with no pane
---zooms nothing.
---@param row table?
---@return table<string, string> action to pane
function RunnerUI:zoom_opens(row)
    local build = self:build_assignment(row)
    if build then
        return build.opens
    end
    local r = self.runner
    local actions = vim.tbl_extend("force", ZOOM_ACTIONS, row and r.zoom_actions and r:zoom_actions(row) or {})
    local blank = row and r.blank_panes and r:blank_panes(row) or {}
    local opens = {}
    for pane, action in pairs(actions) do
        if not blank[pane] then
            opens[action] = pane
        end
    end
    return opens
end

---@private
---Whether a pane is one the user types into — either an editable testcase pane or
---one the mode owns (interactive's live Input). Such a pane keeps its letters:
---the plain-key mappings (close, and the selector's actions) are not bound on it.
---@param name string
---@return boolean
function RunnerUI:writable_pane(name)
    if name ~= "si" and name ~= "eo" then
        return false
    end
    if self.runner.editable_testcases then
        return true
    end
    return self.runner.owns_pane ~= nil and self.runner:owns_pane(name)
end

---@private
---Bind the board's keys on the `si` and `eo` buffers while they are read-only, and take them off
---once they can be typed into: a pane typed into is a Vim buffer, a read-only one the board's.
---Which it is depends on the row on screen: the build step borrows these buffers for its
---sources, and a row that is no testcase shows them read-only, where Vim's letters would only
---raise `E21`. Run after every render of the details, which is where that changes, and not
---as the board opens, when the buffers are new and read-only only until the first render. A pane
---the mode types into itself (`owns_pane`, live's Live column) is followed the same way, in
---every mode, the keys the mode binds there (`pane_keys`) left to it.
function RunnerUI:follow_typed_panes()
    if not self.board_actions then
        return
    end
    local mappings = self.config.runner_ui.mappings
    for _, name in ipairs({ "si", "eo" }) do
        local w = self.windows[name]
        local buf = w and w.bufnr
        local owned = self.runner.owns_pane ~= nil and self.runner:owns_pane(name)
        -- A pane the mode types into itself keeps the keys it binds there (`pane_keys`: live's
        -- keys that start typing), and takes the board's others while it is read-only.
        local own = {}
        for _, key in ipairs(owned and self.runner.pane_keys and self.runner:pane_keys(name) or {}) do
            own[vim.keycode(key)] = true
        end
        if buf and api.nvim_buf_is_valid(buf) and (owned or self.runner.editable_testcases) then
            local read_only = not vim.bo[buf].modifiable
            if read_only and not w.board_keys then
                -- Each with what the key meant on the buffer before, given back with it.
                local bound = {}
                api.nvim_buf_call(buf, function()
                    for _, entry in ipairs(self.board_actions) do
                        for _, key in ipairs(as_list(mappings[entry[1]])) do
                            if not own[vim.keycode(key)] then
                                local before = vim.fn.maparg(key, "n", false, true)
                                bind("n", buf, key, entry[2])
                                bound[#bound + 1] = { "n", key, before.buffer == 1 and before or nil }
                            end
                        end
                    end
                end)
                w.board_keys = vim.list_extend(bound, surface.read_only(buf, { selectable = true }))
            elseif not read_only and w.board_keys then
                -- Last bound first: a key two actions share was covered by the first of them
                -- when the second was bound, and is given back to what it was before both.
                api.nvim_buf_call(buf, function()
                    for i = #w.board_keys, 1, -1 do
                        local k = w.board_keys[i]
                        pcall(vim.keymap.del, k[1], k[2], { buffer = buf })
                        if k[3] then
                            vim.fn.mapset(k[1], false, k[3])
                        end
                    end
                end)
                w.board_keys = nil
            end
        end
    end
end

---@private
---Whether pane `name` wears the editable accent: it can be typed into, and the row laid out is
---a testcase. Nothing on the build step is typed into, whatever its panes are on a testcase row.
---Its zoom wears it too, being the same pane, larger.
---@param name string
---@return boolean
function RunnerUI:accented(name)
    return self.config.runner_ui.editable_border_highlight
            and not (self.drawn_row and self.drawn_row.compile)
            and self:writable_pane(name)
        or false
end

---@private
---Colour the border and title of the panes that can be typed into, so the two you can
---edit are told apart from the four you can only read without having to try one. The
---interfaces don't know which panes those are (it depends on the runner), so this is
---applied over their windows afterwards.
---Borders and titles only exist on floats, so the split interface simply has none.
function RunnerUI:accent_editable_panes()
    local hl = self.config.runner_ui.editable_border_highlight
    if not hl then
        return
    end
    -- Taken off again where it no longer applies, since a pane the re-tiling left open keeps
    -- the colour it had.
    for name, w in pairs(self.windows) do
        if w.winid and api.nvim_win_is_valid(w.winid) then
            local cfg = api.nvim_win_get_config(w.winid)
            if cfg.border and cfg.border ~= "none" then
                if self:accented(name) then
                    utils.set_border_highlight(w.winid, hl, "TunaEditableBorder")
                    -- A title given as `{ { text, group } }` chunks carries its own
                    -- highlight, so the name is accented too — the border alone is easy to
                    -- miss on a pane sitting next to another pane's border. It uses the
                    -- *derived* group, not the configured one: the title is painted onto
                    -- the border, and a group with no background of its own falls back to a
                    -- different one there, leaving the name sitting in a patch that doesn't
                    -- match the frame around it. The derived group carries the border's
                    -- background explicitly, so the two are the same colour by construction.
                    pcall(api.nvim_win_set_config, w.winid, {
                        title = { { w.title, "TunaEditableBorder" } },
                        title_pos = "center",
                    })
                else
                    utils.set_border_highlight(w.winid, self.config.floating_border_highlight)
                    pcall(api.nvim_win_set_config, w.winid, { title = w.title, title_pos = "center" })
                end
            end
        end
    end
end

---@private
---Render `{ label, value }` pairs into colon-free, column-aligned lines.
---@param entries string[][]
---@return string[]
local function align(entries)
    local width = 0
    for _, e in ipairs(entries) do
        width = math.max(width, #e[1])
    end
    local lines = {}
    for _, e in ipairs(entries) do
        lines[#lines + 1] = e[1] == "" and "" or string.format("%-" .. width .. "s  %s", e[1], e[2])
    end
    return lines
end

---@private
---The key legend, as the two halves the UI is actually divided into: what the panes
---you type into do, and what the ones you only read do. Which pane you are standing in
---is the thing that decides what a key means here, so the legend is organised the same
---way — and each half is shown in the colour its panes wear, so no cross-referencing
---is needed to work out which is which. What the mode adds comes apart from both, as the box
---of its own the legend gives it.
---@return string[] editable, string[] readonly, { title: string, lines: string[] }? mode
function RunnerUI:legend_sections()
    local m = self.config.runner_ui.mappings
    local function keys(action)
        return table.concat(as_list(m[action] or {}), " / ")
    end
    local switch = table.concat(as_list(self.config.switch_window_keys or {}), " ")

    local editable = {}
    if self.runner.editable_testcases then
        vim.list_extend(editable, {
            { "edit", "just type, these are ordinary buffers" },
            { "save + re-run", ":w" },
            { "", "" },
        })
    end
    vim.list_extend(editable, {
        { "switch pane", switch .. "  (also from insert mode)" },
        { "close", keys("close") .. "  (normal mode)" },
        { "this legend", keys("help") },
        { "", "" },
        { "everything else", "Vim's own, d deletes, r replaces, u undoes" },
    })

    local rows = {
        { "run again", keys("run_again") },
        { "run all again", keys("run_all_again") },
        -- Re-running uses the build and the file already on disk; `:Tuna run` is what
        -- saves first. The label is a space rather than empty because `align` renders
        -- an empty one as a blank separator line, and the text is kept short so the
        -- column does not widen past the pane-switch row above it.
        { " ", "neither saves the file" },
        { "", "" }, -- the note reads as a note, not as the row below it
        { "stop", keys("stop") },
        { "stop all", keys("stop_all") },
        { "toggle diff", keys("toggle_diff") },
        { "zoom output / expected", keys("zoom_stdout") .. "  " .. keys("zoom_expected") },
        { "zoom input / errors", keys("zoom_input") .. "  " .. keys("zoom_stderr") },
    }
    -- The build row's zoom keys follow its sources, so they are spelt out under the others.
    rows[#rows + 1] = self:legend_build_row(m)
    vim.list_extend(rows, {
        { "", "" },
        { self.runner.new_row_words and self.runner:new_row_words() or "new testcase", keys("add_testcase") },
        { "generate testcase", keys("generate_testcase") },
        { "delete testcase", keys("delete_testcase") },
        { "lift out marked cases", keys("split_testcase") },
        { "restore last deleted", keys("restore_testcase") },
        { "", "" },
        { "switch pane", switch },
        { "close", keys("close") },
        { "this legend", keys("help") },
        { "", "" },
        { "* in the run pane", "a setting you forced, auto gives it back" },
    })
    local readonly = align(rows)
    -- What the mode adds: how its own rows and keys behave.
    local mode = self.runner.legend_rows and self.runner:legend_rows()
    return align(editable), readonly, mode and { title = mode.title, lines = align(mode.rows) }
end

---@private
---The legend's line for the build row's keys, when it has more than one source: each opens
---with the key of the pane its program is about (`BUILD_ACTIONS`), which is not what the key
---says on a testcase row, so it is spelt out.
---@param m table the configured mappings
---@return string[]?
function RunnerUI:legend_build_row(m)
    local compile = self.runner.tcdata[1]
    local sources = compile and compile.compile and self.runner:build_sources(compile)
    if not (sources and #sources > 1) then
        return nil
    end
    local parts = {}
    for _, source in ipairs(sources) do
        local key = as_list(m[BUILD_ACTIONS[source.role]])[1]
        if key then
            parts[#parts + 1] = key .. " " .. source.label
        end
    end
    return { "zoom on the build row", table.concat(parts, "  ") }
end

---@private
---Settle the one thing a save cannot read off the panes, then do it.
---
---Everything else a `:w` needs to know is on screen: it stores what the panes show, and
---it stores the testcase even when both are empty — an empty testcase is a testcase,
---and removing one is `x`, which is one key and undoable. So there is nothing to ask
---about an empty *input*: for an input, empty and absent are the same thing.
---
---An empty **answer** is the exception, and the only one. Absent means the testcase is
---not judged (the verdict is `done`); present and empty means the solution must print
---nothing, and one that prints something is `wrong`. The panes look identical either
---way, so a save that would turn a real answer into an empty one asks which was meant.
---
---It asks **only then**. An answer that is already absent, or already empty, is not
---changing, so it goes on meaning what it meant — which is what keeps a first save
---silent and keeps re-saving a testcase from asking the same question again.
---@param tcnum integer
---@param proceed fun(expect_empty_output: boolean?)
---@param kept fun()? called when the question is answered `keep editing`, or dismissed
function RunnerUI:with_answer_settled(tcnum, proceed, kept)
    local _, expected = self:edited_text(tcnum)
    if expected ~= "" then
        proceed(false)
        return
    end
    local rows = self.runner:rows_for(tcnum)
    local tc = rows[1] and self.runner.tcdata[rows[1]]
    local stored = tc and tc.expected
    if stored == nil or stored == "" then
        proceed(stored == "") -- unchanged: it goes on meaning what it already meant
        return
    end

    require("tuna.ui.widgets").ask_empty_answer(tcnum, api.nvim_get_current_win(), proceed, kept)
end

---@private
---How a set of testcase numbers is named in a prompt's title.
---@param nums integer[]
---@return string
local function testcase_label(nums)
    return #nums == 1 and ("testcase " .. nums[1]) or ("testcases " .. table.concat(nums, ", "))
end

---@private
---The three answers to "this would throw away an unsaved edit", for whichever action
---would. One list, so closing and re-running cannot drift apart: each answer names the
---outcome it produces, and the third is `keep editing` rather than `cancel` — what you
---get, rather than what did not happen, and the same words the empty-save prompt uses
---for the same answer. It is also what a dismissal gives.
---@param what string the action, e.g. "close" or "re-run all"
---@return string[]
local function unsaved_items(what)
    return { "save and " .. what, "discard and " .. what, "keep editing" }
end

---@private
---Close the UI, asking first when testcase edits would be thrown away. The prompt is
---a float like every other tuna dialog, and it is the only one in this flow: routine
---editing never asks anything.
---@param torn boolean? the windows are already gone (a `:q` on one pane)
---@param on_closed fun()? run once the UI is actually closed — how a `:qa` that was
---cancelled to ask about an edit gets to finish afterwards. Not run on "keep editing":
---the answer there is that the command should not happen.
function RunnerUI:request_close(torn, on_closed)
    if not self:has_pending() then
        self:delete()
        if on_closed then
            on_closed()
        end
        return
    end
    local nums = self:unsaved_testcases()
    -- A `:q` on one pane has already left a hole in the grid — Neovim closes the window
    -- before `WinClosed` fires, so there is no asking first. Put the grid back *now*,
    -- before the prompt, so the question is posed over an intact UI instead of over a
    -- gap where the pane being edited used to be. `pending` lives on this object, so
    -- the edit comes back with it, and every answer works the same from here.
    local was_in = api.nvim_get_current_win() ---@type integer?
    if torn then
        self:delete()
        self:show_ui()
        was_in = nil
    end
    -- Where "keep editing" puts you back. Not `restore_winid` — that is the *code*
    -- buffer the runner was launched from, i.e. behind the UI, which is the one place
    -- you were certainly not: keeping the edit means going back to the pane holding
    -- it, or failing that the selector.
    local back_to = was_in
    if not (back_to and api.nvim_win_is_valid(back_to) and back_to ~= self.zoom_winid) then
        for _, name in ipairs({ "si", "eo", "tc" }) do
            local w = self.windows[name]
            if w and w.winid and api.nvim_win_is_valid(w.winid) then
                back_to = w.winid
                break
            end
        end
    end

    -- Dismissing the prompt keeps the UI (and the edit) as it is, exactly like
    -- choosing "keep editing" — the safe answer is the one a stray Esc gives.
    require("tuna.ui.widgets").menu(
        unsaved_items("close"),
        "unsaved " .. testcase_label(nums),
        function(idx)
            local function closed()
                self:delete()
                if on_closed then
                    on_closed()
                end
            end
            if idx == 1 then
                self:save_all_pending(closed)
            elseif idx == 2 then
                self:discard_pending()
                closed()
            end
        end,
        back_to,
        function() end
    )
end

---@private
---Where the rows and the disk disagree, from a single read. The runner UI keeps its
---rows across a re-run — that is what makes it a results view rather than a fresh
---load — so anything that touches the testcase files behind its back (another Neovim,
---`:Tuna clean`, a checkout, a plain `rm`) leaves rows describing a state that is no
---longer there. A fresh `:Tuna run` reloads from disk and the question never arises.
---
---Three kinds of disagreement, and they have different answers. **Missing**: the
---testcase is gone, and the row holds the only copy of its text, so the user decides.
---**Changed**: the file is still there and says something else, and the file is the
---truth while the row is a cache of it, so it is simply reloaded. **Added**: a testcase
---on disk with no row, which gets one, unless the board lists the testcases it was asked
---for (`runner.subset`, `:Tuna run 2 3`), whose others are left out on purpose.
---
---Three kinds of row legitimately have no file and are none of these: the `bare` row of a
---run with nothing to test, a row added with `n` and never written, and one whose
---unwritten edit is still pending — all of them are testcases being *written*, not
---testcases that drifted. A pending row is excluded from `changed` for the stronger
---reason too: reloading it would throw the edit away.
---@param tcnum integer? only this testcase
---@return integer[] missing ascending
---@return integer[] changed ascending
---@return integer[] added ascending
---@return table<integer, table> disk what was read, so a caller need not read it again
function RunnerUI:disk_drift(tcnum)
    if not self.runner.editable_testcases or self.runner.preloaded then
        return {}, {}, {}, {}
    end
    local ok, disk = pcall(require("tuna.problem.testcases").buf_get_testcases, self.runner:edit_bufnr())
    if not ok then
        return {}, {}, {}, {}
    end
    local seen, missing, changed = {}, {}, {}
    for _, tc in ipairs(self.runner.tcdata) do
        local n = tc.tcnum
        local considered = self.runner:row_editable(tc)
            and not tc.bare
            and not self.pending[n]
            and not seen[n]
            and (tcnum == nil or n == tcnum)
        if considered then
            seen[n] = true
            local d = disk[n]
            if d == nil then
                missing[#missing + 1] = n
            elseif (d.input or "") ~= tc.stdin or d.output ~= tc.expected then
                changed[#changed + 1] = n
            end
        end
    end
    local added = {}
    for n in pairs(self.runner.subset and {} or disk) do
        if (tcnum == nil or n == tcnum) and not self.runner:rows_for(n)[1] then
            added[#added + 1] = n
        end
    end
    table.sort(missing)
    table.sort(changed)
    table.sort(added)
    return missing, changed, added, disk
end

---@private
---Write each missing row back to disk. To its own number if that is still free, else
---to the lowest free one: a testcase created since the row went missing would
---otherwise be overwritten by an older one the UI happened to still be holding. The
---row is renumbered with it, so what is on screen keeps naming what is on disk.
---
---Deliberately not `runner:save_testcase`, which re-runs what it saves: the caller is
---about to run anyway, and running each row twice is both slower and confusing to
---watch.
---@param nums integer[]
function RunnerUI:restore_missing(nums)
    local testcases = require("tuna.problem.testcases")
    local bufnr = self.runner:edit_bufnr()
    local moved = {}
    for _, n in ipairs(nums) do
        local rows = self.runner:rows_for(n)
        local tc = rows[1] and self.runner.tcdata[rows[1]]
        if tc then
            local target = self.runner:free_number(n, true)
            if target ~= n then
                moved[#moved + 1] = n .. " as " .. target
            end
            local written =
                pcall(testcases.buf_save_testcase, bufnr, target, tc.stdin or "", tc.expected or "", tc.expected == "")
            if written then
                for _, i in ipairs(rows) do
                    self.runner.tcdata[i].tcnum = target
                end
            else
                utils.notify("could not restore testcase " .. n .. ".", "WARN")
            end
        end
    end
    if #moved > 0 then
        utils.notify("restored testcase " .. table.concat(moved, ", ") .. ", the original number was taken.", "WARN")
        self.runner:sort_testcase_rows() -- renumbered, the rows go back into number order
    end
    self.update_windows = true
end

---@private
---Run `proceed`, but reconcile the rows with the disk first, so nothing is run against
---a testcase that is not what the file says any more.
---
---A **changed** testcase is reloaded outright: the file is the truth and the row is a
---cache of it, so there is nothing to decide — this is what a fresh `:Tuna run` would
---have done, and running the stale text instead would report a verdict for input the
---user has already replaced. It is said once rather than shown, since it is an event
---and not a state: the rows it happened to are on screen from then on.
---
---A **missing** testcase is the one the user has to answer, because the row is the
---last place its text exists and dropping it is not undoable. `discard` only discards:
---the row being re-run may be the one going away, so a label promising a re-run could
---not keep it.
---@param tcnum integer? only care about this testcase (nil: any drifted row)
---@param what string the action, for the prompt's options
---@param proceed fun()
function RunnerUI:with_disk_settled(tcnum, what, proceed)
    local nums, changed, added, disk = self:disk_drift(tcnum)
    if #changed > 0 then
        self.runner:sync_rows(changed, disk)
        self.update_windows = true
        utils.notify(
            "reloaded testcase" .. (#changed > 1 and "s " or " ") .. table.concat(changed, ", ")
                .. " from disk, changed since the last run.",
            "INFO"
        )
    end
    if #added > 0 then
        for _, n in ipairs(added) do
            self.runner:add_testcase_row(n)
        end
        self.runner:sync_rows(added, disk)
        self.update_windows = true
        utils.notify(
            "added testcase" .. (#added > 1 and "s " or " ") .. table.concat(added, ", ")
                .. ", found on disk since the last run.",
            "INFO"
        )
    end
    if #nums == 0 then
        if #changed > 0 or #added > 0 then
            self:update_ui()
        end
        proceed()
        return
    end
    local label = testcase_label(nums)
    -- `discard` is not "discard and re-run": the row being re-run may be the one going
    -- away, and then there is nothing left to run — a promise the label cannot keep. So
    -- it does exactly what it says, drops the rows and stops, and the re-run is one
    -- keypress away once the UI says the truth. Dismissing is `stop`, which changes
    -- nothing at all.
    require("tuna.ui.widgets").menu(
        { "restore and " .. what, "discard", "stop" },
        label .. " no longer on disk",
        function(idx)
            if idx == 1 then
                self:restore_missing(nums)
                -- Rendered here rather than left to `proceed`, which renumbering rows
                -- does not oblige to happen.
                self:update_ui()
                proceed()
            elseif idx == 2 then
                for _, n in ipairs(nums) do
                    self.pending[n] = nil
                    self.runner:remove_testcase_rows(n)
                end
                self.update_windows = true
                self:update_ui()
            end
        end,
        api.nvim_get_current_win(),
        function() end
    )
end

---Run `proceed`, but settle any unsaved edit it would silently throw away first.
---Re-running a testcase you have edited but not written would feed the *old* input to
---the solution and then report a verdict for text that is no longer the text on
---screen — so ask, with the same three answers as closing does.
---@param tcnum integer? only care about this testcase (nil: any unsaved edit at all)
---@param what string the action each answer names, e.g. "re-run all"
---@param proceed fun()
---@param after_save boolean? run `proceed` after saving too, for an action that replaces
---the run a save starts, so the save starts none. One that could not start a run anyway (a
---board listed before any run, a runner still busy) leaves the action to `proceed` either way.
function RunnerUI:with_pending_settled(tcnum, what, proceed, after_save)
    self:capture_pending()
    local nums = self:unsaved_testcases()
    if tcnum ~= nil then
        nums = vim.tbl_filter(function(n)
            return n == tcnum
        end, nums)
    end
    if #nums == 0 then
        proceed()
        return
    end

    -- A row added and never saved has nothing behind it to fall back on, so a single row's
    -- action has nothing to do once it is discarded.
    local nothing_kept = tcnum ~= nil and (self.pending[tcnum] or {}).fresh
    local items = unsaved_items(what)
    if nothing_kept then
        table.remove(items, 2)
    end
    require("tuna.ui.widgets").menu(
        items,
        "unsaved " .. testcase_label(nums),
        function(idx)
            if idx == 1 then
                -- Saving runs what it saved, so the run is under way, unless no run can start.
                local runs = not self.runner.preloaded and self.runner:idle()
                self:save_all_pending(function()
                    if after_save or not runs then
                        proceed()
                    end
                end, after_save)
            elseif idx == 2 and not nothing_kept then
                self:discard_pending()
                proceed()
            end
        end,
        api.nvim_get_current_win(),
        function() end
    )
end

---@private
---Whether a buffer is one of this UI's panes (the zoom borrows one, so it counts).
---@param bufnr integer
---@return boolean
function RunnerUI:owns_buf(bufnr)
    for _, w in pairs(self.windows) do
        if w.bufnr == bufnr then
            return true
        end
    end
    return false
end

---@private
---Read a detail pane's buffer back as text.
---@param name string
---@return string
function RunnerUI:pane_text(name)
    local w = self.windows[name]
    if not (w and w.bufnr and api.nvim_buf_is_valid(w.bufnr)) then
        return ""
    end
    return table.concat(api.nvim_buf_get_lines(w.bufnr, 0, -1, false), "\n")
end

---@private
---The records of the two panes a testcase is typed into, `si` and `eo`, while their buffers
---are still there.
---@return { bufnr: integer, winid: integer?, title: string, baseline: string[]? }[]
function RunnerUI:edit_panes()
    local out = {}
    for _, name in ipairs({ "si", "eo" }) do
        local w = self.windows[name]
        if w and w.bufnr and api.nvim_buf_is_valid(w.bufnr) then
            out[#out + 1] = w
        end
    end
    return out
end

---@private
---Whether anything may have happened to the editable panes since they were last
---rendered — Vim's `modified` flag, or an edit already held for the row on screen.
---Free whatever the size of the testcase, and only ever a gate on the real question
---below: `modified` cannot tell text typed *back* to the original from text still
---changed, and it is cleared behind Vim's back (see `clear_pane_modified`).
---@return boolean
function RunnerUI:panes_dirty()
    if self.pane_tcnum ~= nil and self.pending[self.pane_tcnum] then
        return true
    end
    for _, w in ipairs(self:edit_panes()) do
        if vim.bo[w.bufnr].modified then
            return true
        end
    end
    return false
end

---@private
---Whether the editable panes actually differ from the **stored** testcase they are a
---view of — the real question, and the only one that survives text retyped by hand.
---Costs a comparison against the stored lines, so it runs where that is affordable (a
---repoint, or the settle after typing stops), never per keystroke.
---@return boolean
function RunnerUI:panes_changed()
    if not self:panes_dirty() then
        return false
    end
    for _, w in ipairs(self:edit_panes()) do
        if not (w.baseline and surface.same_lines(w.bufnr, w.baseline)) then
            return true
        end
    end
    return false
end

---@private
---Tell Vim the pane buffers are saved, because as far as Vim is concerned they are:
---an unwritten testcase edit lives in `pending`, not in a buffer waiting to be flushed
---to disk. Left `modified`, these `acwrite` buffers count as unsaved *files*, and any
---quit typed outside the UI — where the command-line guard cannot reach — comes back as
---`E37: No write since last change` / `E162: … for buffer "tuna://runner/…"`, about a
---scratch buffer the user never opened. Our own state keeps the edit safe (and offers to
---save it on the way out), so the flag is noise.
function RunnerUI:clear_pane_modified()
    for _, w in ipairs(self:edit_panes()) do
        vim.bo[w.bufnr].modified = false
    end
end

---@private
---Move an edit in progress out of the (shared) pane buffers and into `pending`,
---before anything repoints those panes at a different row.
---
---This reads both panes out in full, so it is **not** something to do per keystroke, where
---a large testcase would make typing lag. It runs where a pane is actually
---about to be repointed (a row switch, a render, a save, a close, a teardown);
---while you type, `on_pane_edit` keeps the row's `edited` state honest for free.
function RunnerUI:capture_pending()
    -- Attributed to the row the panes were last *rendered* for, not to the selected
    -- one: between choosing a row and the render that repoints the panes, the two
    -- differ, and the text still on screen belongs to the row it came from.
    local n = self.pane_tcnum
    if n == nil then
        return
    end
    if not self:panes_changed() then
        -- Back to the stored text — undone, or retyped by hand. Either way
        -- there is no edit any more, and the row must stop reading `edited`. A row added
        -- with `n` keeps its entry: it is unsaved by existing, not by differing.
        self.pane_edited = false
        if not (self.pending[n] and self.pending[n].fresh) then
            self.pending[n] = nil
        end
        self:clear_pane_modified()
        return
    end
    self.pane_edited = true
    self.pending[n] = {
        stdin = self:pane_text("si"),
        expected = self:pane_text("eo"),
        fresh = self.pending[n] and self.pending[n].fresh or nil,
    }
    -- The edit is ours now, so the buffers are not carrying anything Vim has to worry
    -- about on the way out.
    self:clear_pane_modified()
end

---@private
---What a keystroke in an editable pane costs. Deliberately O(1) in the size of the
---testcase: the text itself is only read out when a pane is about to be repointed
---(`capture_pending`), never here. All that has to be true *while* typing is that the
---row reads `edited` from the first keystroke; whether it still deserves to is settled
---a moment later, by comparison. Re-renders **only when the set of edited rows actually
---changed**, since rewriting the selector on every character is the other half of the same
---cost.
---@param bufnr integer the pane changed
function RunnerUI:on_pane_edit(bufnr)
    self:mark_empty_answer()
    -- A change that left the buffer unmodified was not typed: `TextChanged` also reports the
    -- UI's own filling of a pane the first time the pane is entered after it, and an undo
    -- back to the stored text clears `modified`. Only the settle pass may lower the edit.
    if not vim.bo[bufnr].modified then
        if self.pane_edited then
            self:schedule_settle()
        end
        return
    end
    -- Raised, never lowered: something was typed, which is all that can be known for
    -- free. Whether the text is *back* to the stored testcase — by undo or by hand — is
    -- a comparison, and that is the settle pass's job.
    if self.pane_tcnum ~= nil then
        self.pane_edited = true
    end
    self:schedule_settle()
    if table.concat(self:unsaved_testcases(), ",") ~= self.edited_sig then
        self:render_selector()
    end
end

---@private
---The pass that runs shortly after typing stops, where the answers that cost something
---are worked out: whether the panes still differ from the stored testcase (an
---edit typed back to the original by hand leaves Vim's `modified` set, so only a
---comparison can tell), and the diff marks, which describe what is on screen. Debounced
---rather than immediate because both are proportional to the size of the testcase, and
---that is exactly the per-keystroke cost the edit path was freed of.
function RunnerUI:schedule_settle()
    if not self.settle_timer then
        self.settle_timer = vim.uv.new_timer()
    end
    self.settle_timer:stop()
    self.settle_timer:start(
        SETTLE_DELAY,
        0,
        vim.schedule_wrap(function()
            if not self.ui_visible then
                return
            end
            local was = self.pane_edited
            self:capture_pending() -- re-decides `pane_edited` from the text itself
            if self.pane_edited ~= was then
                self:render_selector()
            end
            if self.diff_view then
                self:render_diff()
            end
        end)
    )
end

---@private
---Select a selector row, first rescuing any unsaved edit shown in the panes.
---@param idx integer
function RunnerUI:select_row(idx)
    -- A row has been chosen, so the opening choice is settled: it must not overrule a row
    -- selected between the UI being built and its first render.
    self.opening = false
    local tc = self.runner.tcdata[idx]
    if tc == self.selected_row then
        return
    end
    self:capture_pending()
    self.selected_row = tc
    self.update_details = true
    if tc then
        -- Remembered on the *runner*, so re-opening the UI (which builds a new one)
        -- returns to the row last looked at. An identity rather than a line number,
        -- so it survives the rows being rebuilt by a re-run or a reload.
        self.runner.last_row_id = self.runner:row_id(tc)
    end
end

---Whether any testcase has unsaved edits (including one being typed right now).
---@return boolean
function RunnerUI:has_pending()
    self:capture_pending()
    return next(self.pending) ~= nil
end

---@private
---Every testcase with an unsaved edit, sorted. Includes the row on screen even
---before `capture_pending` has run, so the "Run" pane can warn *while* you type
---rather than only once the edit has been moved into `pending`.
---@return integer[]
function RunnerUI:unsaved_testcases()
    local nums = vim.tbl_keys(self.pending)
    local n = self.pane_tcnum
    if n ~= nil and not self.pending[n] and self.pane_edited then
        nums[#nums + 1] = n
    end
    table.sort(nums)
    return nums
end

---@private
---Throw away every unsaved edit. The pane buffers have to be marked unmodified as
---well as `pending` cleared: `delete()` rescues a modified pane into `pending` on its
---way out, so clearing the table alone would see the edits captured straight back.
function RunnerUI:discard_pending()
    -- A row added and never saved is nothing but its edit, so it goes too.
    for tcnum, edit in pairs(self.pending) do
        if edit.fresh then
            self.runner:remove_testcase_rows(tcnum)
        end
    end
    self.pending = {}
    self.pane_edited = false
    self:clear_pane_modified()
end

---@private
---Where a row table currently sits in `tcdata`, or nil if it is gone. Rows are found
---by identity wherever an answer to a prompt could have moved or removed them, since
---the index the action started from is only good until then.
---@param tc table?
---@return integer?
function RunnerUI:row_index(tc)
    for i, row in ipairs(self.runner.tcdata) do
        if row == tc then
            return i
        end
    end
    return nil
end

---@private
---The text a save of `tcnum` would write. The panes hold this testcase's text only
---while they are showing it; for any other one, what was captured when they stopped
---showing it is the truth.
---@param tcnum integer
---@return string input, string expected
function RunnerUI:edited_text(tcnum)
    local p = self.pending[tcnum]
    if p and tcnum ~= self.pane_tcnum then
        return p.stdin, p.expected
    end
    return self:pane_text("si"), self:pane_text("eo")
end

---Write the edits shown in the panes (or held for `tcnum`) to disk and re-run.
---@param tcnum integer
---@param expect_empty_output boolean? an empty answer means "print nothing"
---@param hold_run boolean? write it without running it, for a run about to replace that one
---@return boolean
function RunnerUI:save_testcase(tcnum, expect_empty_output, hold_run)
    local input, expected = self:edited_text(tcnum)
    if not self.runner:save_testcase(tcnum, input, expected, expect_empty_output, hold_run) then
        return false
    end
    self.pending[tcnum] = nil
    if tcnum == self.pane_tcnum then
        self:clear_pane_modified()
        self.pane_edited = false
    end
    self.update_windows = true
    self:update_ui()
    return true
end

---@private
---Write every unsaved testcase, in order, each settling what an empty answer means: one
---stored empty stays so, and a real one left empty is asked about.
---
---Saved, they run together once the last is written, or once `keep editing` stops the chain:
---a save runs its row only on an idle runner, so each running as it was saved, the first
---save's run would leave every later one written and never run.
---@param done fun()? run once all are written, and not on "keep editing", which stops here
---@param hold_run boolean? write them without running them, as `done` will
function RunnerUI:save_all_pending(done, hold_run)
    self:capture_pending()
    local nums = vim.tbl_keys(self.pending)
    table.sort(nums)
    local runs = not hold_run and not self.runner.preloaded and self.runner:idle()
    local saved = {}
    local function run_saved()
        if not runs or #saved == 0 then
            return
        end
        local rows = {}
        for _, n in ipairs(saved) do
            vim.list_extend(rows, self.runner:rows_for(n))
        end
        self.runner:run_rows(rows)
    end
    local function save_from(i)
        if nums[i] == nil then
            run_saved()
            if done then
                done()
            end
            return
        end
        self:with_answer_settled(nums[i], function(expect_empty_output)
            if self:save_testcase(nums[i], expect_empty_output, hold_run or runs) then
                saved[#saved + 1] = nums[i]
            end
            save_from(i + 1)
        end, run_saved)
    end
    save_from(1)
end

---@private
---The testcase number of an untouched bare row, if there is one: the row a run with
---nothing to test leaves behind, before anything has been typed into it. Nil once it
---carries an edit, since it is then a testcase being written rather than an empty one
---going spare.
---@return integer?
function RunnerUI:bare_row_tcnum()
    for _, tc in ipairs(self.runner.tcdata) do
        if tc.bare and not self.pending[tc.tcnum] then
            return tc.tcnum
        end
    end
    return nil
end

---@private
---Add a testcase: a new row, selected, with both panes empty and waiting. Like any
---other edit it is only written by `:w`, so an abandoned one costs nothing.
function RunnerUI:add_testcase()
    -- A mode whose rows are not all testcases may add one of its own (a live session).
    if self.runner.add_row and self.runner:add_row() then
        return
    end
    if not self.runner.editable_testcases then
        return
    end
    if not self.runner:idle() then
        utils.notify("wait for the run to finish before adding a testcase.", "WARN")
        return
    end
    self:capture_pending()
    -- A run with no testcases already left an empty, unsaved testcase 0 on screen (the
    -- `no input` row), which is exactly what this key would otherwise create. Adding a
    -- second one beside it would number it 1 and leave a gap on disk, so `n` there
    -- means "go and type in the empty one".
    local n = self:bare_row_tcnum()
    if n == nil then
        n = self.runner:next_tcnum()
        self.runner:add_testcase_row(n)
        -- `fresh`: unsaved by existing, not by differing — a row added here has no file
        -- behind it, so it stays pending even while its (empty) panes match their render.
        self.pending[n] = { stdin = "", expected = "", fresh = true }
    end
    self:goto_row(self.runner:row_for(n, self:current_row()))
    -- Typed into once the scheduled render has put the row in the panes.
    vim.schedule(function()
        if not self.ui_visible then
            return
        end
        local w = self.windows.si
        if w and w.winid and api.nvim_win_is_valid(w.winid) then
            api.nvim_set_current_win(w.winid)
            vim.cmd("startinsert")
        end
    end)
end

---Add a testcase the generator writes: a new row, selected and run, with no answer to judge
---it by. Numbered when the input arrives, so a row added meanwhile keeps its number; with a
---run started meanwhile it is only written, and the run of the set after it lists it.
function RunnerUI:generate_testcase()
    if not self.runner.editable_testcases then
        return
    end
    if not self.runner:idle() then
        utils.notify("wait for the run to finish before generating a testcase.", "WARN")
        return
    end
    local generate = require("tuna.run.generate")
    generate.input(self.runner:edit_bufnr(), self.config, function(input, seed)
        local n = self.runner:next_tcnum()
        if self.runner:idle() then
            self:capture_pending()
            self.runner:add_testcase_row(n)
            self.runner:save_testcase(n, input, "")
            self:goto_row(self.runner:row_for(n, self:current_row()))
        else
            require("tuna.problem.testcases").buf_save_testcase(self.runner:edit_bufnr(), n, input)
        end
        generate.said(n, seed)
    end)
end

---@private
---Lift the cases this row's markers bracket out into rows of their own. The marker is
---`testcases_split_markers`, since a key cannot carry an argument —
---`:Tuna testcase split <n> <marker>` takes one.
function RunnerUI:split_testcase()
    local tc = self.runner.tcdata[self:cursor_tc()]
    if not self.runner:row_editable(tc) then
        return
    end
    if not self.runner:idle() then
        utils.notify("wait for the run to finish before splitting a testcase.", "WARN")
        return
    end
    -- The markers are typed into the Input pane, so an unwritten edit *is* what the
    -- user means by "this testcase". It is handed to the split rather than saved first:
    -- saving re-runs what it saves, and the marked-up input is the one text that must
    -- never be fed to the solution. The split writes every case including this row's,
    -- so the edit is committed either way.
    local n = tc.tcnum
    self:capture_pending()
    local p = self.pending[n]
    local input = p and p.stdin or nil
    local expected = p and p.expected or nil
    if n == self.pane_tcnum then
        input, expected = self:pane_text("si"), self:pane_text("eo")
    end

    if not self.runner:split_testcase(n, self.config.testcases_split_markers, input, expected) then
        return
    end
    self.pending[n] = nil
    if n == self.pane_tcnum then
        self.pane_edited = false
    end
    self.update_windows = true
    self:update_ui()
end

---Delete a testcase, the one under the cursor unless `tcnum` names another. No
---confirmation: it goes on an undo stack the runner keeps, and `u` puts it back —
---cheaper to press than a dialog, and recoverable, which a dialog does not make it.
---@param tcnum integer? the testcase to delete (default: the row under the cursor)
function RunnerUI:delete_testcase(tcnum)
    local rows = tcnum ~= nil and self.runner:rows_for(tcnum) or nil
    local tc = self.runner.tcdata[rows and rows[1] or self:cursor_tc()]
    if not self.runner:row_editable(tc) then
        return
    end
    if not self.runner:idle() then
        utils.notify("wait for the run to finish before deleting a testcase.", "WARN")
        return
    end
    local n = tc.tcnum
    -- What is typed into the panes and not yet captured is part of what is being lost.
    self:capture_pending()
    local testcases = require("tuna.problem.testcases")
    local stored = testcases.buf_get_testcases(self.runner:edit_bufnr())[n]
    -- Remember what is being lost — the pane text if it was never written, the file's
    -- content otherwise.
    local snapshot = self.pending[n]
        or {
            stdin = stored and stored.input or tc.stdin,
            expected = stored and stored.output or tc.expected,
        }
    if stored then
        pcall(testcases.buf_delete_testcase, self.runner:edit_bufnr(), n)
    end

    self.runner.deleted_testcases = self.runner.deleted_testcases or {}
    table.insert(self.runner.deleted_testcases, {
        tcnum = n,
        input = snapshot.stdin or "",
        expected = snapshot.expected or "",
        -- An answer stored present-and-empty means "expect no output", and `undo`
        -- restores through a save whose empty answer otherwise means "no answer" —
        -- so which of the two it was has to survive the round trip.
        expect_empty = stored ~= nil and stored.output == "",
    })
    -- A selection deleted moves to the testcase after it, else to the row before it: in run-all,
    -- both are in the deleted row's own solution, where every solution's rows above it lose one.
    local sel = self:current_row()
    local keep
    if sel and sel.tcnum == n then
        local at = self:row_index(sel)
        local after = self.runner.tcdata[at + 1]
        keep = after and self.runner:row_editable(after) and after or self.runner.tcdata[at - 1]
    end
    self.pending[n] = nil
    self.runner:remove_testcase_rows(n)
    self:goto_row(keep and self:row_index(keep))
    self.update_windows = true
    self:update_ui()
    -- Name the key the user actually has: this is the one message that hands out a
    -- mapping, so it must not go stale when `restore_testcase` is remapped.
    local restore = as_list(self.config.runner_ui.mappings.restore_testcase or {})[1] or "u"
    utils.notify("testcase " .. n .. " deleted (" .. restore .. " to restore it).", "INFO")
end

---@private
---Restore the testcase deleted last, whatever was done since: it undoes deletions only, one
---at a time, newest first. It goes back to its own number if that is still free, else to the
---lowest free one, as `restore_missing` does: a testcase added since under the number would
---otherwise be overwritten. Either way it is written under the number its row wears.
function RunnerUI:restore_testcase()
    local stack = self.runner.deleted_testcases
    if not (stack and #stack > 0) then
        return -- nothing to restore: a key that has nothing to do says nothing
    end
    if not self.runner:idle() then
        utils.notify("wait for the run to finish before restoring a testcase.", "WARN")
        return
    end
    local last = table.remove(stack)
    self:capture_pending()
    local n = self.runner:free_number(last.tcnum)
    self.runner:add_testcase_row(n)
    self.runner:save_testcase(n, last.input, last.expected, last.expect_empty)
    self:goto_row(self.runner:row_for(n, self:current_row()))
    utils.notify(
        n == last.tcnum and ("testcase " .. n .. " restored.")
            or ("testcase " .. last.tcnum .. " restored as " .. n .. ", the original number was taken."),
        "INFO"
    )
end

---@private
---Select row `idx` for the user. The cursor follows on the next render, which draws the
---selector with the row in it.
---@param idx integer?
function RunnerUI:goto_row(idx)
    if idx and self.runner.tcdata[idx] then
        self:select_row(idx)
        self.update_windows = true
        self:update_ui()
    end
end

---Take the choice of row back from a selector moved by hand, and make it again: a run of the
---whole set starts the way the first one did, on the build and then the first testcase it has
---nothing to say about. A single row's re-run does not come through here — that row is the one
---being re-run, and it is where the cursor belongs.
function RunnerUI:choose_row_again()
    self.user_moved = false
    self.opening = true
end

---@private
---Move to `idx` while the row on screen is still the UI's own choice. Everything that picks
---a row *for* the user goes through this: opening the board, a build that turned out to have
---nothing to say, the row a conversation is being held on. Once the selector has been moved
---by hand it stops moving on its own, since the row someone chose to read is not a default.
---@param idx integer
function RunnerUI:follow_row(idx)
    if not self.ui_visible or self.user_moved then
        return
    end
    -- A build step still going, or one that had something to say, answers the run in every
    -- mode: nothing the run does moves the board off it, or a warning landing a moment later
    -- would arrive on a row nobody is looking at any more.
    local first = self.runner.tcdata[1]
    if idx ~= 1 and first and first.compile and self:current_row() == first then
        if self.runner:build_pending(first) or self.runner:build_spoke(first) then
            return
        end
    end
    self:goto_row(idx)
end

---@private
---Once the build is over and had nothing to say, the row worth looking at is the one last
---looked at, else the first testcase: the compile row is only where a run *starts*. A build
---that failed or printed something is the row that answers the run, so it keeps the cursor, as
---does one still going.
function RunnerUI:follow_after_compile()
    local first = self.runner.tcdata[1]
    if not (first and first.compile and self.runner.tcdata[2]) then
        return -- no build step, or nothing to move on to
    end
    if self:current_row() ~= first or first.judging then
        return
    end
    -- The build step is every source this run compiles, the solution and the helpers its
    -- mode needs: `follow_row` waits for all of them and stays if any had something to say.
    local last = self:last_row()
    self:follow_row(last and last ~= 1 and last or 2)
end

---@private
---Which selector row the UI should open on. The first testcase, whenever the compile
---step has nothing to say: an empty compile row leaves the panes of a run in front of
---someone who opened the UI to read a verdict — or, before any run, to read the
---testcase itself. Row 1 (compile) is kept for the two cases where it is the row worth
---reading: a compilation that printed warnings or errors, and a run whose build has not
---finished, where the cursor must not be moved out from under the user as results land.
---@return integer
function RunnerUI:initial_row()
    local first = self.runner.tcdata[1]
    if not (first and first.compile and self.runner.tcdata[2]) then
        return 1
    end
    -- Worth reading: one of its sources printed warnings or errors.
    if self.runner:build_spoke(first) then
        return 1
    end
    if self:building() then
        return 1
    end
    return 2
end

---@private
---Whether a run's build is under way: a build step with a source not built yet, the solution
---or a helper beside it, on a runner that is running rather than listing its rows
---(`preloaded`). It is about the *run*, not the process: asking whether the compiler runs right
---now leaves a window between the rows being built and it being spawned, and a UI opened inside
---that window draws the panes of a run for a build about to start, only to redraw them a tick
---later. A solution whose build was reused is built at once, while its helpers may still be
---compiling, and their words are the build step's to show.
---@return boolean
function RunnerUI:building()
    local first = self.runner.tcdata[1]
    return first ~= nil
        and first.compile == true
        and self.runner.tcdata[2] ~= nil
        and not self.runner.preloaded
        and (first.exit_code == nil or self.runner:build_pending(first))
end

---@private
---The row last looked at, if it is still there. Matched by identity rather than line number,
---so it survives the rows being rebuilt.
---@return integer?
function RunnerUI:last_row()
    local id = self.runner.last_row_id
    if id then
        for i, tc in ipairs(self.runner.tcdata) do
            if self.runner:row_id(tc) == id then
                return i
            end
        end
    end
    return nil
end

---@private
---Which row to open on: the one last looked at, falling back to `initial_row` on the first
---open of a runner, when the row it names was deleted, or after a fresh set of testcases was
---loaded.
---@return integer
function RunnerUI:opening_row()
    -- A run opens on its build, whatever was last looked at: that is where the run is, and
    -- `follow_after_compile` hands the row over the moment it ends with nothing to say. Every
    -- run then starts the same way, rather than the first one differing from the rest.
    if self:building() then
        return 1
    end
    return self:last_row() or self:initial_row()
end

---What each pane of the build step shows: its source's compiler output, or each of its
---sources' under its name when it carries several.
---@param build table `build_assignment`
---@return table<string, string>
local function build_text(build)
    local text = {}
    for pane, sources in pairs(build.holds) do
        if #sources == 1 then
            text[pane] = sources[1].output
        else
            local parts = {}
            for i, source in ipairs(sources) do
                parts[i] = source.label .. ":\n" .. source.output
            end
            text[pane] = table.concat(parts, "\n")
        end
    end
    return text
end

---Each pane's title on the build step, naming its sources when the step has more than one.
---@param build table `build_assignment`
---@return table<string, string>
local function build_titles(build)
    local titles = {}
    if build.named then
        for pane, sources in pairs(build.holds) do
            local labels = {}
            for i, source in ipairs(sources) do
                labels[i] = source.label
            end
            titles[pane] = (" errors: %s "):format(table.concat(labels, ", "))
        end
    end
    return titles
end

---@private
---Every pane's title on `row`: its own, a name the mode gives it there (interactive's `live`,
---run-all's `verdicts`), the source it holds on the build step, and with
---`runner_ui.show_title_keys` the key that zooms it.
---@param row table?
---@return table<string, string>
function RunnerUI:titles_for(row)
    local r = self.runner
    local titles = vim.tbl_extend("force", layout_util.titles, r.pane_titles and r:pane_titles(row) or {})
    local build = self:build_assignment(row)
    if build then
        titles = vim.tbl_extend("force", titles, build_titles(build))
    end
    if self.config.runner_ui.show_title_keys then
        titles = self:titled_with_keys(titles, row)
    end
    return titles
end

---@private
---`titles` with the key that zooms each pane on `row` at the end (` errors (e) `), from
---`zoom_opens`, so each key is written on the pane it actually opens there.
---@param titles table<string, string>
---@param row table?
---@return table<string, string>
function RunnerUI:titled_with_keys(titles, row)
    local out = vim.deepcopy(titles)
    for action, pane in pairs(self:zoom_opens(row)) do
        local key = as_list(self.config.runner_ui.mappings[action] or {})[1]
        if key then
            out[pane] = ("%s (%s) "):format(out[pane]:gsub("%s+$", ""), key)
        end
    end
    return out
end

---@private
---The grid of a testcase row the interface in use is configured with: the option's name, its
---value and the shipped default.
---@param config table
---@param kind "popup"|"split"
---@return string name, table layout, table default
local function configured_grid(config, kind)
    local defaults = require("tuna.config").defaults
    if kind == "split" then
        local position = config.split_ui.position
        local key = (position == "left" or position == "right") and "vertical_layout" or "horizontal_layout"
        return "split_ui." .. key, config.split_ui[key], defaults.split_ui[key] --[[@as table]]
    end
    return "popup_ui.layout", config.popup_ui.layout, defaults.popup_ui.layout --[[@as table]]
end

---@private
---`layout` checked once for this board: what is wrong with a grid is reported the first time
---it is used, and every re-tile after that reuses the answer.
---@param name string the option it comes from, for the warning
---@param layout table
---@param fallback table what stands in for it when it can't be used
---@param kind "run"|"build"?
---@return table
function RunnerUI:checked_grid(name, layout, fallback, kind)
    local checked = self.grids[name]
    if not (checked and checked.layout == layout) then
        checked = { layout = layout, grid = layout_util.resolve(layout, name, fallback, kind) }
        self.grids[name] = checked
    end
    return checked.grid
end

---@private
---Where the build step's sources go: the panes they fill (`panes`, in order), the sources each
---holds (`holds`), and which key zooms which pane (`opens`, zoom action to pane, from the
---source's role). `nil` on every row but the build step. The grid, the titles, the text and
---the keys all come from this one placement, so they agree; it joins no text, since the grid
---check asks for it on every render, and `build_text` and `build_titles` derive the rest where
---it is drawn.
---@param tc table? the row being laid out or drawn
---@return { panes: string[], holds: table<string, table[]>, opens: table<string, string>, named: boolean }?
function RunnerUI:build_assignment(tc)
    if not (tc and tc.compile) then
        return nil
    end
    local sources = self.runner:build_sources(tc)
    local panes, holds, opens = {}, {}, {}
    for i, source in ipairs(sources) do
        -- More sources than panes: the last one carries them rather than leaving one unread.
        local pane = BUILD_PANES[i] or BUILD_PANES[#BUILD_PANES]
        if not holds[pane] then
            panes[#panes + 1] = pane
            holds[pane] = {}
        end
        table.insert(holds[pane], source)
        local action = BUILD_ACTIONS[source.role]
        if action and not opens[action] then
            opens[action] = pane
        end
    end
    -- Named only when there is more than one source: with a single one, "Errors" is already
    -- the whole answer to which source it belongs to.
    return { panes = panes, holds = holds, opens = opens, named = #sources > 1 }
end

---@private
---The grid `row` is drawn with. The build step is not a testcase: it has no input, no
---answer and no output to compare, so it gets `runner_ui.compile_layout`, the selector and a
---`build` cell split into one pane per source it compiles. Every other row gets the mode's
---own layout, else the configured one, without the panes the row has nothing to show in
---(`blank_panes`, run-all's solution headers).
---@param row table?
---@return table
function RunnerUI:grid(row)
    local build = self:build_assignment(row)
    if build then
        local default = require("tuna.config").defaults.runner_ui.compile_layout
        local cell = self:checked_grid("runner_ui.compile_layout", self.config.runner_ui.compile_layout, default, "build")
        return stack_into(self:fitted(cell), build.panes) --[[@as table]]
    end
    local name, layout, default = configured_grid(self.config, self.kind)
    local grid
    if self.runner.layout then
        local own, own_name = self.runner:layout()
        if own then
            grid = self:checked_grid(own_name or "run mode layout", own, default)
        end
    end
    grid = self:fitted(grid or self:checked_grid(name, layout, default))
    local blank = row and self.runner.blank_panes and self.runner:blank_panes(row)
    return blank and leave_out(grid, blank) or grid
end

---@private
---`grid` with a `fit` selector made a ratio (`fit_grid`). The width is what the selector could
---ever need, not what it shows now, or the board would re-tile as labels, verdicts and times
---change length mid-run (a stress search's row gaining a digit): the widest row of the Run
---pane, else the selector's label and verdict columns at their full width with a time up to
---`999.999 s` after them, each with its window's line numbers. The height, where the grid
---stacks the selector over other panes, is the Run pane's rows and the list's, counted as the
---board opens (`fit_rows`): rows added after (`n`, a counterexample saved) scroll the list rather
---than re-tile the board. Never more than half the board either way, so the panes beside it
---keep room.
---@param grid table
---@return table
function RunnerUI:fitted(grid)
    local frame = self.interface.frame(self.config, self.restore_winid)
    local ui = self.config.runner_ui
    ---What a pane's window puts before its text: line numbers, where it shows them.
    local function margin(name, nu, rnu)
        local w = self.windows[name]
        if w and w.winid and api.nvim_win_is_valid(w.winid) then
            return vim.fn.getwininfo(w.winid)[1].textoff
        end
        return (nu or rnu) and math.max(vim.o.numberwidth, #tostring(#self.runner.tcdata) + 1) or 0
    end
    local run = 0
    for _, line in ipairs(self:status_lines()) do
        run = math.max(run, vim.fn.strwidth(line))
    end
    local widest = math.max(
        run + margin("st", false, false),
        2 * SELECTOR_WIDE + #"999.999 s" + margin("tc", ui.selector_show_nu, ui.selector_show_rnu)
    )
    self.fit_rows = self.fit_rows or #self.runner.tcdata
    -- A border on each side, or a split's separator; above and below, the Run pane's and the
    -- list's.
    local need = {
        width = math.min(widest + 2, math.floor(frame.width / 2)),
        height = math.min(#self:status_lines() + 2 + self.fit_rows + 2, math.floor(frame.height / 2)),
    }
    return fit_grid(grid, need, frame, frame.across) --[[@as table]]
end

---@private
---The panes that hold text to be read on `row` rather than data that lines up: every pane
---of the build step, all compiler output, and the Errors pane on a testcase row. They wrap, at
---word boundaries and keeping a line's indent (a compiler's notes are indented); the others do
---not, since the diff pairs the Output and Expected Output panes line by line and an input's
---long lines are data.
---@param row table?
---@return table<string, boolean>
function RunnerUI:text_panes(row)
    local build = self:build_assignment(row)
    local out = {}
    for _, name in ipairs(build and build.panes or { "se" }) do
        out[name] = true
    end
    return out
end

---@param winid integer
---@param text boolean whether the window shows text to be read (`text_panes`)
local function wrap_as(winid, text)
    vim.wo[winid].wrap = text
    vim.wo[winid].linebreak = text
    vim.wo[winid].breakindent = text
end

---@private
---Place the panes for row `idx` (default: the row on screen), keeping focus where it was: a
---pane the new grid leaves out, or one the split interface opens anew, hands it to the pane
---of the same name, else the selector. What depends on the kind of row (wrapping, the accent,
---a mode's own pane setup) follows `drawn_row`, the row laid out, which is not yet the row
---selected while `show_ui` waits a tick to choose it.
---@param idx integer?
function RunnerUI:lay_out(idx)
    local row = idx and self.runner.tcdata[idx] or self:current_row()
    local grid = self:grid(row)
    self.drawn_layout, self.drawn_row = grid, row
    self.drawn_titles = self:titles_for(row)
    for name, title in pairs(self.drawn_titles) do
        self.windows[name].title = title
    end
    local cur, focused = api.nvim_get_current_win(), nil
    for name, w in pairs(self.windows) do
        if w.winid == cur then
            focused = name
        end
    end
    -- Windows opening and closing here are the UI's own: a `WinClosed` on one of them is not
    -- the user closing the UI, and the cursor events they raise are not a move by hand. The
    -- flag outlives the call by a tick, which is when those events are delivered.
    self.relayouting = true
    local status_rows = math.max(1, #self:status_lines())
    local placed, why = pcall(self.interface.relayout, self.windows, self.config, self.restore_winid, status_rows, grid)
    if not placed then
        -- Splits need room Vim will not make (`E36`), where floats tile any size: the board
        -- is drawn as floats from here on, said once, with the floats' own grid.
        if self.kind ~= "split" then
            error(why, 0)
        end
        utils.notify("not enough room for the split runner ui, showing it as floats.", "WARN")
        self.kind, self.interface = "popup", require("tuna.runner_ui.popup")
        grid = self:grid(row)
        self.drawn_layout = grid
        self.interface.relayout(self.windows, self.config, self.restore_winid, status_rows, grid)
    end
    local text = self:text_panes(row)
    for name, w in pairs(self.windows) do
        if w.winid and api.nvim_win_is_valid(w.winid) then
            wrap_as(w.winid, text[name] == true)
            -- The selector's line is the row selected, always shown; the other panes are read.
            if name == "tc" then
                api.nvim_set_option_value("cursorline", true, { scope = "local", win = w.winid })
            else
                surface.follow_cursorline(w.winid)
            end
        end
    end
    self:accent_editable_panes()
    vim.schedule(function()
        self.relayouting = false
    end)
    if focused then
        local w = self.windows[focused].winid and self.windows[focused] or self.windows.tc
        if w.winid and api.nvim_win_is_valid(w.winid) then
            api.nvim_set_current_win(w.winid)
        end
    end
end

---Lay the grid out again, in place: the panes keep their buffers, and with them their
---content, their keymaps and anything typed into them but not written. This is what a change
---of layout needs — the editor being resized, or the row on screen changing kind — and doing
---it by rebuilding the UI instead would drop all of that and race the rows landing in it.
function RunnerUI:redraw_grid()
    if not self.ui_visible then
        return
    end
    local tc = self.windows.tc
    if not (tc and tc.bufnr and api.nvim_buf_is_valid(tc.bufnr)) then
        return -- the panes are gone (wiped out from under the UI); there is nothing to lay out
    end
    self:lay_out()

    -- Windows have come and gone: what is bound per window is bound again, while everything
    -- bound per buffer (the keymaps, the write handler) is still where it was.
    api.nvim_clear_autocmds({ group = self.augroup, event = "WinClosed" })
    for _, w in pairs(self.windows) do
        if w.winid then
            self:watch_pane_window(w.winid)
        end
    end
    if self.diff_view then
        self:set_diff_bind(true)
    end
    -- A mode that owns panes sets them up again (interactive's scroll-bound columns).
    if self.runner.on_ui_shown then
        self.runner:on_ui_shown(self)
    end
    if self.zoom_winid then
        local was = self.zoomed
        self:unzoom()
        if was then
            self:zoom(was)
        end
    end
    self.update_windows = true
    self:update_ui()
end

---@private
---Close the whole UI when one of its windows is closed: a runner UI's grid is one thing, not six
---windows to dismiss one at a time. Not while the grid is being laid out again, where the
---closing is the UI's own.
---@param winid integer
function RunnerUI:watch_pane_window(winid)
    api.nvim_create_autocmd("WinClosed", {
        group = self.augroup,
        pattern = tostring(winid),
        callback = function()
            if self.relayouting then
                return
            end
            -- Out of the autocmd before touching windows: this fires *during* the close,
            -- where opening or closing more of them is unsafe.
            vim.schedule(function()
                self:request_close(true)
            end)
        end,
    })
end

---@private
---`:w` in any pane saves the testcase the panes show: the row being saved is well defined
---wherever you are looking, so a read-only pane answers the write rather than refusing it,
---and a mode with nothing to save says so.
function RunnerUI:write_panes()
    local tcnum = self.pane_tcnum
    if not self.runner.editable_testcases then
        utils.notify("this run mode has no testcase to save.", "WARN")
    elseif tcnum == nil then
        utils.notify("this row is not a testcase, so there is nothing to save.", "WARN")
    elseif self:panes_changed() or self.pending[tcnum] then
        -- The one save that asks: an explicit `:w` of a testcase with nothing in it stores
        -- nothing and removes what was there.
        self:with_answer_settled(tcnum, function(expect_empty_output)
            self:save_testcase(tcnum, expect_empty_output)
        end)
    end
    -- Nothing changed since the last write: saving would only re-run the testcase, which is
    -- what `R` is for, and a `:wqa` (one write per pane) would re-run it six times over.
end

---Show the UI, building it if needed and focusing the selector.
function RunnerUI:show_ui()
    if self.ui_visible then
        api.nvim_set_current_win(self.windows.tc.winid)
        return
    end

    -- Closing goes back to the window the board is shown over now: one kept between runs may
    -- have been shown over another before.
    self.restore_winid = api.nvim_get_current_win()
    -- The six panes, each a buffer for the life of the board whether or not the row on screen
    -- gives it a window: the interface only places windows onto them.
    for name in pairs(layout_util.titles) do
        local buf = api.nvim_create_buf(false, true)
        surface.adopt(buf, "runner", {
            on_write = function()
                self:write_panes()
            end,
        })
        vim.bo[buf].modifiable = false
        self.windows[name] = { bufnr = buf }
        pane_owner[buf] = self.runner
        -- The user's solution keys, before the board's own, so a board key on the same
        -- key wins.
        require("tuna.keymaps").map_pane(buf, self.runner.bufnr)
    end
    -- Laid out for the row it is about to open on, not for line 1: the two differ exactly
    -- when the build step is not the row worth reading, and drawing the build's grid first
    -- would rebuild every pane a tick later.
    self:lay_out(next(self.runner.tcdata) ~= nil and self:opening_row() or nil)
    self.ui_visible = true
    self:update_status_line()

    augroup_counter = augroup_counter + 1
    self.augroup = api.nvim_create_augroup("tuna_runner_ui_" .. augroup_counter, { clear = true })
    if not search_group then
        search_group = api.nvim_create_augroup("tuna_runner_search", { clear = true })
        api.nvim_create_autocmd({ "WinEnter", "BufEnter" }, {
            group = search_group,
            callback = function()
                vim.schedule(follow_search)
            end,
        })
    end

    local mappings = self.config.runner_ui.mappings

    local function close_or_unzoom()
        if self.zoom_winid then
            self:unzoom()
        else
            self:request_close()
        end
    end

    -- Close maps on every window; ":q" handled per-window via WinClosed keyed on
    -- the *window id* (not buffer — the zoom borrows a detail pane's buffer, so
    -- a buffer-keyed autocmd would tear the UI down when the zoom is closed).
    local switch = as_list(self.config.switch_window_keys or {})
    local dirs = { "h", "j", "k", "l" }
    for name, w in pairs(self.windows) do
        -- Bound in **normal mode only**, on every pane including the editable ones.
        -- Typing happens in insert mode, where these keys are untouched, so `q` there
        -- is still the letter q and `<Esc>` still just leaves insert — dismissing what
        -- you are typing into takes the same second, deliberate press as everywhere
        -- else in tuna. In normal mode they mean what they mean in the rest of the UI,
        -- and an unsaved edit is caught by the prompt rather than by withholding the key.
        for _, key in ipairs(as_list(mappings.close)) do
            bind("n", w.bufnr, key, close_or_unzoom)
        end
        -- Vim's `n`/`N` on the panes typed into, but with nothing searched on the board yet
        -- they do nothing: its pattern is then empty, and Vim would fall back on the last
        -- substitute pattern, made in the solution.
        if self:writable_pane(name) then
            for _, key in ipairs({ "n", "N" }) do
                vim.keymap.set("n", key, function()
                    return vim.fn.getreg("/") ~= "" and key or ""
                end, { buffer = w.bufnr, expr = true, nowait = true })
            end
        end
        -- The key legend is reachable from wherever you are, editable panes included:
        -- being lost is exactly when it is wanted. Normal mode only, like the rest.
        for _, key in ipairs(as_list(mappings.help)) do
            bind("n", w.bufnr, key, function()
                self:show_help()
            end)
        end
        for i, key in ipairs(switch) do
            local d = dirs[i]
            if d then
                local function go()
                    self:focus_dir(d)
                end
                bind("n", w.bufnr, key, go)
                -- Editable panes are left mid-typing, so the same keys have to work
                -- from insert mode too (as they do in the widgets). Typing carries on into a
                -- pane that can be typed into, Input to Expected Output, and stops in one that
                -- cannot: the buffer decides, since on the build step these same panes are
                -- a compiler's read-only words. It is the window the key leaves the cursor in
                -- that is asked, moved or not: from the zoom of a pane the grid leaves out the
                -- key lands on the selector even with no pane that way.
                if self:writable_pane(name) then
                    bind("i", w.bufnr, key, function()
                        go()
                        if not vim.bo.modifiable then
                            vim.cmd("stopinsert")
                        end
                    end)
                end
            end
        end
        -- The testcase list moves like every other list tuna draws, with the list keys,
        -- wrapping at the ends.
        if name == "tc" then
            local picker = self.config.picker_ui.mappings
            for delta, keys in pairs({ [1] = picker.focus_next, [-1] = picker.focus_prev }) do
                for _, key in ipairs(as_list(keys)) do
                    bind("n", w.bufnr, key, function()
                        if w.winid and api.nvim_win_is_valid(w.winid) then
                            require("tuna.ui.widgets").move_cursor(w.winid, api.nvim_buf_line_count(w.bufnr), delta)
                        end
                    end)
                end
            end
        end
        -- A pane the layout left out has a buffer but no window, so there is nothing
        -- to watch for it (its content can still be zoomed).
        if w.winid then
            self:watch_pane_window(w.winid)
        end
    end

    -- `:q` (or `:close`) typed in **any** pane is **cancelled before it runs** and turned
    -- into a close of the whole UI, which is what it was asking for: a runner UI's grid is
    -- one thing, not six windows to dismiss one at a time. Cancelling at the command
    -- line is what makes it silent and still — the window is never closed, so no pane
    -- flashes out and back as the grid is rebuilt around the hole, and Vim never gets
    -- far enough to raise its own red "E37: No write since last change" about an edit
    -- the prompt is already handling. (The abort has to be set from Vimscript:
    -- `vim.v.event` reads back a *copy* in Lua, so assigning to it there is silently
    -- lost.) Two things are deliberately left alone: a `!`, an explicit
    -- discard (the edits are dropped and the command runs), and `:qa`, which means
    -- "leave Neovim" — intercepted only when it would throw an unsaved edit away.
    api.nvim_create_autocmd("CmdlineLeave", {
        group = self.augroup,
        callback = function()
            if not self.ui_visible then
                return
            end
            -- `:wa` writes the buffers Vim counts as modified, the panes among them, which hold
            -- the row on screen alone: every other row being written is kept in `pending`.
            -- So every one is saved, as `:wqa` saves them, wherever it is typed. Captured
            -- first, which clears the panes' flags, so the write itself leaves them alone and
            -- the row on screen is saved once.
            if surface.write_all_command() then
                if self:has_pending() then
                    vim.schedule(function()
                        self:save_all_pending()
                    end)
                end
                return
            end
            local cmd, forced = surface.quit_command()
            if cmd == nil then
                return
            end
            -- Closing *this window* is only our business when the cursor is in one of
            -- our panes. Leaving Neovim is our business wherever it is typed: the UI is
            -- open somewhere with an edit in it, and Vim's own complaint would name a
            -- scratch buffer instead of the testcase.
            if cmd.scope == "window" then
                if not self:owns_buf(api.nvim_get_current_buf()) then
                    return
                end
                -- The zoom is a window of its own, over the grid: `:q` there means
                -- close the zoom, and that is exactly what Vim is about to do.
                if self.zoom_winid and api.nvim_get_current_win() == self.zoom_winid then
                    return
                end
            end
            -- `!` means do it anyway, and a command that writes has an edit to keep.
            if forced and not cmd.write then
                self:discard_pending()
                return
            end
            if cmd.scope == "all" then
                -- `:qa`/`:xa` mean leave Neovim, so they are let through, and stopped only
                -- when an edit is at stake: to write it, which may ask, if that is what
                -- was asked, and to ask about it if quitting would throw it away.
                if self:has_pending() then
                    local line = vim.fn.getcmdline()
                    vim.cmd("let v:event.abort = v:true")
                    -- Answered, the quit carries on by itself: cancelling it was only ever
                    -- a way to ask, not a refusal.
                    local function carry_on()
                        vim.schedule(function()
                            pcall(api.nvim_command, line)
                        end)
                    end
                    vim.schedule(function()
                        if cmd.write then
                            self:save_all_pending(carry_on)
                        else
                            self:request_close(false, carry_on)
                        end
                    end)
                end
                return
            end
            vim.cmd("let v:event.abort = v:true")
            vim.schedule(function()
                if cmd.write then
                    -- `:wq` here is "save and close", which is what it means anywhere.
                    self:save_all_pending(function()
                        self:delete()
                    end)
                else
                    self:request_close()
                end
            end)
        end,
    })

    for name, w in pairs(self.windows) do
        if self:writable_pane(name) and self.runner.editable_testcases then
            -- The row reads `edited` from the first keystroke, not from the next render.
            api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
                group = self.augroup,
                buffer = w.bufnr,
                callback = function(ev)
                    -- Only the selector: re-rendering the *panes* would replace the text
                    -- under the cursor with an identical copy and throw the cursor back
                    -- to line 1 on every keystroke. `TextChanged` also fires on undo and
                    -- redo, which is what keeps `edited` honest in both directions.
                    self:on_pane_edit(ev.buf)
                end,
            })
        end
    end

    -- The UI's actions, bound on **every read-only pane**, not just the selector: they
    -- all act on the row the selector's cursor is on, which is well defined wherever
    -- you happen to be looking, and a key that works in one pane and silently does
    -- nothing in the next is the kind of inconsistency that makes a UI feel broken.
    -- The editable panes are the exception, and only because their single letters
    -- belong to the buffer (`d` deletes, `r` replaces, `u` undoes); they get `close`,
    -- the pane-switch keys and `help` above, and everything else from a read-only pane
    -- one `switch_window_key` away, or once their own buffers are read-only
    -- (`follow_typed_panes`).
    local tc_buf = self.windows.tc.bufnr
    local action_bufs = {}
    for name, w in pairs(self.windows) do
        if not self:writable_pane(name) then
            action_bufs[#action_bufs + 1] = w.bufnr
        end
    end
    self.board_actions = {}
    local function map_tc(action, fn)
        self.board_actions[#self.board_actions + 1] = { action, fn }
        for _, key in ipairs(as_list(mappings[action])) do
            for _, buf in ipairs(action_bufs) do
                bind("n", buf, key, fn)
            end
        end
    end

    map_tc("stop", function()
        self.runner:kill_process(self:cursor_tc())
    end)
    map_tc("stop_all", function()
        self.runner:kill_all_processes()
    end)
    map_tc("run_again", function()
        local tc = self.runner.tcdata[self:cursor_tc()]
        -- Re-running a row you have edited but not saved would run the *old* input and
        -- report a verdict for text that is no longer what you are looking at. Ask.
        -- Then ask again if the row's testcase has gone missing from disk, for the same
        -- reason from the other side: the verdict would be about something not there.
        self:with_pending_settled(tc and tc.tcnum, tc and tc.stdout == nil and "run" or "re-run", function()
            self:with_disk_settled(tc and tc.tcnum, "re-run", function()
                -- Found again by identity, not by the index we started from: settling
                -- the two questions can renumber this row, and can remove others above
                -- it. A row discarded along the way is simply not run.
                local idx = self:row_index(tc)
                if not idx then
                    return
                end
                -- Kill only a row that is actually running: on an idle row the base
                -- kill is a no-op anyway, and stress overrides `kill_process` to mean
                -- "stop the whole search" — re-running an already-settled row must
                -- not do that (nor flash its "stopped" message) as a side effect.
                if tc.running then
                    self.runner:kill_process(idx)
                end
                vim.schedule(function()
                    self.runner:run_single(idx)
                end)
            end)
        end)
    end)
    map_tc("run_all_again", function()
        self:with_pending_settled(nil, "re-run all", function()
            self:with_disk_settled(nil, "re-run all", function()
                self.runner:kill_all_processes()
                self:choose_row_again()
                vim.schedule(function()
                    self.runner:run_testcases()
                end)
            end)
        end, true)
    end)
    map_tc("toggle_diff", function()
        self:toggle_diff_view()
    end)
    for _, action in ipairs(ZOOM_KEYS) do
        map_tc(action, function()
            local shown = self:zoom_opens(self:current_row())[action]
            if shown then
                self:zoom(shown)
            end
        end)
    end
    -- Bound in every mode, and silent where testcases can't be edited: each one checks
    -- for itself. Left unbound, `n`/`N` would fall through to Vim's search.
    map_tc("add_testcase", function()
        self:add_testcase()
    end)
    map_tc("generate_testcase", function()
        self:generate_testcase()
    end)
    map_tc("delete_testcase", function()
        self:delete_testcase()
    end)
    map_tc("split_testcase", function()
        self:split_testcase()
    end)
    map_tc("restore_testcase", function()
        self:restore_testcase()
    end)

    -- Keys that would start an edit are inert on a read-only pane. Left alone they
    -- enter insert/replace/operator-pending on a buffer that cannot take a change, so
    -- the next keystroke raises `E21: Cannot make changes, 'modifiable' is off` — an
    -- error about an editing session the user never meant to start.
    for _, buf in ipairs(action_bufs) do
        surface.read_only(buf, { selectable = buf ~= tc_buf and buf ~= self.windows.st.bufnr })
    end

    -- Coming back to the UI after something else took the screen. Opening a file
    -- explorer (or any window that steals focus) and closing it again leaves the cursor
    -- in whatever window Neovim picks, which for a floating grid is the code buffer
    -- *underneath* it — the UI is still on screen, and with its keys bound only inside
    -- its own panes there is then no way back to it from the keyboard.
    --
    -- So the one hop out is remembered: the pane focus left, and the window it left for.
    -- If that window is the one that closes, focus goes back to the pane. Deliberately
    -- narrow, it fires only for the window the UI was actually displaced by, so closing
    -- an unrelated split, or one entered after moving on somewhere else, does not yank
    -- the cursor into a UI the user had finished with.
    --
    -- What "moved on somewhere else" cannot be read off is a single `WinEnter`, because
    -- Neovim delivers a close in either of two orders: `WinClosed` for the window going
    -- away and then `WinEnter` for the one focus falls back to, or the two the other way
    -- round. The fallback `WinEnter` is part of the close, so moving on is decided a tick
    -- later, by which time a `WinClosed` under way has been seen and has already restored.
    api.nvim_create_autocmd("WinLeave", {
        group = self.augroup,
        callback = function()
            local cur = api.nvim_get_current_win()
            self.leaving_pane = self:owns_win(cur) and cur or nil
        end,
    })
    api.nvim_create_autocmd("WinEnter", {
        group = self.augroup,
        callback = function()
            local cur = api.nvim_get_current_win()
            if self:owns_win(cur) then
                self.escaped_from, self.escaped_to = nil, nil -- back inside; nothing owed
            elseif self.leaving_pane then
                self.escaped_from, self.escaped_to = self.leaving_pane, cur
            elseif self.escaped_from and cur ~= self.escaped_to then
                local from, to = self.escaped_from, self.escaped_to
                vim.schedule(function()
                    -- Still the same excursion, its window still there (so this was not
                    -- a close), and still outside the UI: the user moved on.
                    if
                        self.escaped_from == from
                        and self.escaped_to == to
                        and to
                        and api.nvim_win_is_valid(to)
                        and not self:owns_win(api.nvim_get_current_win())
                    then
                        self.escaped_from, self.escaped_to = nil, nil
                    end
                end)
            end
            self.leaving_pane = nil
        end,
    })
    api.nvim_create_autocmd("WinClosed", {
        group = self.augroup,
        callback = function(args)
            if tonumber(args.match) ~= self.escaped_to then
                return
            end
            local pane = self.escaped_from
            self.escaped_from, self.escaped_to = nil, nil
            -- The windows that exist *now*, before the close settles. Focus landing on
            -- one of these afterwards is Neovim falling back, which is what this exists
            -- to rescue. Focus landing anywhere else means a window opened *during* the
            -- close and took it on purpose — a dialog raised from the answer to another
            -- dialog, which is how the runner UI asks two questions in a row (an
            -- unsaved edit, then a testcase that has gone missing) — and pulling the
            -- cursor back into the pane there leaves the second question on screen with
            -- no way to answer it, looking for all the world as though the first prompt
            -- had swallowed it.
            local existing = {}
            for _, w in ipairs(api.nvim_list_wins()) do
                existing[w] = true
            end
            -- Scheduled: this fires *during* the close, and the window Neovim lands on
            -- is not settled until it is over.
            vim.schedule(function()
                local cur = api.nvim_get_current_win()
                if
                    self.ui_visible
                    and pane
                    and api.nvim_win_is_valid(pane)
                    and existing[cur]
                    and not self:owns_win(cur)
                then
                    api.nvim_set_current_win(pane)
                end
            end)
        end,
    })

    -- Moving in the selector switches which testcase the detail panes show.
    api.nvim_create_autocmd("CursorMoved", {
        group = self.augroup,
        buffer = tc_buf,
        callback = function()
            if self.relayouting then
                return -- the grid is being laid out again; the cursor is following it
            end
            local idx = self:cursor_tc()
            -- The render puts the cursor on the selected row and notes its line, so a cursor
            -- that has left that line is one the user moved.
            if idx ~= self.selected_line then
                self.user_moved = true
                self.selected_line = idx
                self:select_row(idx)
                self:update_ui()
            end
        end,
    })

    api.nvim_set_current_win(self.windows.tc.winid)
    self.update_windows = true
    -- Nothing is selected, and the cursor's line is 1, until the selector has lines to put it
    -- on. Choosing here would leave the two disagreeing, and the first cursor event the editor
    -- sends would then read as a move made by hand. `opening` says the choice is still to be
    -- made: the first render makes it, by which time the rows exist (interactive and run-all
    -- open their UI and *then* build them).
    self.selected_row, self.selected_line = nil, 1
    -- Opening is the board choosing again, and what it chooses is the row last looked at
    -- (`opening_row`) — which is the user's own choice, kept on the runner rather than here.
    self.opening = true
    self.user_moved = false
    self:update_ui()

    -- A rebuilt UI (after a resize) keeps the diff it had. Only the binding is
    -- re-armed here: the panes are filled on the scheduled render queued just above,
    -- which paints the marks itself rather than painting over empty buffers.
    if self.diff_view then
        self:set_diff_bind(true)
    end

    -- Let the runner augment the freshly-built UI (interactive makes the Input pane
    -- editable and wires its send-line keymap here).
    if self.runner.on_ui_shown then
        self.runner:on_ui_shown(self)
    end
end

---@private
---Bind the two compared panes together, so scrolling or moving in one follows in
---the other. With a positional diff the panes are already line-for-line aligned, so
---this needs none of the filler lines `:diffthis` inserts to fake that alignment.
---@param enable boolean
function RunnerUI:set_diff_bind(enable)
    -- Level before bound: the same top line in both, since line i faces line i, and binding
    -- records where each window is. Not `:syncbind`, which leaves Vim skipping the sync of the
    -- next scroll in a bound window, wherever that happens: the first scroll after the
    -- diff was turned on from the selector would leave Expected Output behind. A pane the
    -- row's grid leaves out has a buffer but no window (the build step is drawn with Errors
    -- alone), and nil is not a window to level.
    local so, eo = self.windows.so, self.windows.eo
    if enable and so and so.winid and eo and eo.winid and api.nvim_win_is_valid(so.winid) and api.nvim_win_is_valid(eo.winid) then
        local top = api.nvim_win_call(so.winid, vim.fn.winsaveview).topline
        api.nvim_win_call(eo.winid, function()
            vim.fn.winrestview({ topline = top })
        end)
    end
    for _, name in ipairs({ "so", "eo" }) do
        local w = self.windows[name]
        if w and w.winid and api.nvim_win_is_valid(w.winid) then
            api.nvim_set_option_value("scrollbind", enable, { scope = "local", win = w.winid })
            api.nvim_set_option_value("cursorbind", enable, { scope = "local", win = w.winid })
        end
    end
end

---@private
---Paint one pane's diff marks: what disagrees, and a cell where the output has less than the
---answer, put in rather than over the text, so the two panes stay level. A line the
---other side lacks is coloured whole. A line that disagrees is not: its colour behind the
---agreeing tokens hides which ones disagree, and beside a cursorline it reads as a second one.
---@param bufnr integer?
---@param marks table<integer, tuna.DiffMark>
local function paint_diff(bufnr, marks)
    if not (bufnr and api.nvim_buf_is_valid(bufnr)) then
        return
    end
    local last = api.nvim_buf_line_count(bufnr)
    for lnum, mark in pairs(marks) do
        if lnum <= last then
            local line = api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1] or ""
            if mark.hl ~= diff.CHANGE then
                api.nvim_buf_set_extmark(bufnr, diff_ns, lnum - 1, 0, {
                    end_col = #line,
                    hl_group = mark.hl,
                    hl_eol = true,
                    priority = 190,
                })
            end
            for _, span in ipairs(mark.spans) do
                local s, e = math.min(span[1], #line), math.min(span[2], #line)
                if e > s then
                    api.nvim_buf_set_extmark(bufnr, diff_ns, lnum - 1, s, { end_col = e, hl_group = diff.TEXT, priority = 200 })
                else
                    api.nvim_buf_set_extmark(bufnr, diff_ns, lnum - 1, s, {
                        virt_text = { { " ", diff.TEXT } },
                        virt_text_pos = "inline",
                        hl_mode = "combine",
                        priority = 200,
                    })
                end
            end
        end
    end
end

---@private
---Say what an empty Expected Output pane means, as a blank pane cannot tell an answer stored
---empty from no answer. `on_pane_edit` calls this, so it must stay O(1) in testcase size.
function RunnerUI:mark_empty_answer()
    local eo = self.windows.eo
    if not (eo and eo.bufnr and api.nvim_buf_is_valid(eo.bufnr)) then
        return
    end
    local tc = self:current_row()
    local shown = tc and self.pane_tcnum ~= nil and self.pane_tcnum == tc.tcnum and self:writable_pane("eo")
    surface.note_when_empty(eo.bufnr, shown and require("tuna.problem.testcases").empty_answer_words(tc.expected) or nil)
end

---@private
---The two texts the marks describe. **What is on screen**, literally: while the panes
---are showing this row they *are* the text — an expected output typed but not written
---is what you are looking at, so it is what gets compared, and the marks follow it as
---you type rather than describing the file until the next `:w`. For any other row (the
---compile row, a mode's own pane) it goes through the `pane_content` seam, which may
---return `SKIP`.
---@param tc table the row being shown
---@return string|table|nil output text, or `SKIP` for a pane the mode owns
---@return string|table|nil expected
function RunnerUI:diff_texts(tc)
    local output = self.runner:pane_content(tc, "so")
    local expected = self.runner:pane_content(tc, "eo")
    if output ~= SKIP and expected ~= SKIP and self.pane_tcnum ~= nil and self.pane_tcnum == tc.tcnum then
        return self:pane_text("so"), self:pane_text("eo")
    end
    return output, expected
end

---@private
---Re-highlight the Output and Expected Output panes for the selected testcase.
---Cheap enough to redo on every render, which is what keeps the marks correct as
---the selection moves or a re-run replaces the output.
---Paints nothing, quietly, on a row there is nothing to compare on: one that has no
---answer (the compile row, an input-only testcase, unlike one whose answer is stored empty,
---which is compared like any other), one a mode owns outright, one that
---has never run, and one whose two texts agree. The panes themselves show which of
---those it is, so none of it is narrated anywhere.
---@return integer? first the first differing line, if any
function RunnerUI:render_diff()
    local so, eo = self.windows.so, self.windows.eo
    if self.diff_view and so and eo then
        -- Same two texts as last time, same method: the marks on the panes are still
        -- the right ones, so neither the walk nor the repaint has anything to do. This
        -- runs on *every* detail render, and diffing a large output is the one cost here
        -- worth skipping whenever a render didn't change the texts.
        local tc = self:current_row()
        local c = self.diff_cache
        if c and tc and c.tc == tc then
            local out, exp = self:diff_texts(tc)
            if c.out == out and c.exp == exp then
                return c.first
            end
        end
    end
    self.diff_cache = nil
    for _, w in ipairs({ so, eo }) do
        if w and w.bufnr and api.nvim_buf_is_valid(w.bufnr) then
            api.nvim_buf_clear_namespace(w.bufnr, diff_ns, 0, -1)
        end
    end
    if not (self.diff_view and so and eo) then
        return nil
    end

    local tc = self:current_row()
    if not tc then
        return nil
    end
    if tc.stdout == nil then
        -- Nothing has answered on this row yet, so there is no output to compare against:
        -- every line of what you are typing into Expected would be marked as a difference
        -- from an empty pane. A testcase added with `n` starts here, and so does one being
        -- re-run, until its result lands. What decides is the output and not a timestamp,
        -- because a row can be filled in by something other than a spawn of its own — a
        -- stress counterexample is written by the search that found it.
        return nil
    end
    local output, expected = self:diff_texts(tc)
    -- An empty pane is an answer only where one is stored empty: the solution has to print
    -- nothing there. Anywhere else there is no answer, or one cleared and not yet saved, which
    -- `:w` is what asks about.
    if output == SKIP or expected == SKIP or expected == nil or (expected == "" and tc.expected ~= "") then
        return nil -- nothing to compare against, or a mode's own pane
    end

    ---@cast output string?
    ---@cast expected string
    -- An output the pane cuts off is compared as far as the pane shows it, the answer as many
    -- lines with it and no longer: past that the two panes show nothing to mark, and judging
    -- read the whole. The cache keeps the texts as they came, which is what it is asked about.
    local came_out, came_exp = output, expected
    local cut = so.cut
    if cut and output then
        -- Both as whole lines, no newline after the last: one side ending in one where the other
        -- does not is a difference `exact` would mark on a row that is correct.
        output = first_lines(output:sub(1, cut.bytes), cut.lines)
        expected = first_lines(expected, cut.lines):sub(1, SHOWN)
    end
    local res = diff.compute(output, expected, self.runner:effective_compare())
    paint_diff(so.bufnr, res.out)
    paint_diff(eo.bufnr, res.exp)
    self.diff_cache = { tc = tc, out = came_out, exp = came_exp, first = res.first }
    return res.first
end

---Toggle the comparison between the Output and Expected Output panes.
function RunnerUI:toggle_diff_view()
    -- The marks are about to be cleared or painted from scratch, so what was cached
    -- for them no longer describes the screen.
    self.diff_cache = nil
    self.diff_view = not self.diff_view
    local first = self:render_diff()
    self:set_diff_bind(self.diff_view)
    -- The "Run" pane carries the diff's state, so pressing the key always visibly does
    -- something, even on a row where there is nothing to paint, which would otherwise look
    -- exactly like the key not working.
    self:update_status_line()
    if first then
        -- Land on the first disagreement: with a hundred lines of output, finding it
        -- is the whole reason the diff was asked for.
        for _, w in ipairs({ self.windows.so, self.windows.eo }) do
            if w and w.winid and api.nvim_win_is_valid(w.winid) then
                local line_count = api.nvim_buf_line_count(w.bufnr)
                pcall(api.nvim_win_set_cursor, w.winid, { math.min(first, line_count), 0 })
            end
        end
    end
end

---@private
function RunnerUI:disable_diff_view()
    self.diff_cache = nil
    self:set_diff_bind(false)
    for _, name in ipairs({ "so", "eo" }) do
        local w = self.windows[name]
        if w and w.bufnr and api.nvim_buf_is_valid(w.bufnr) then
            api.nvim_buf_clear_namespace(w.bufnr, diff_ns, 0, -1)
        end
    end
end

---@private
---Close the zoom (keeping the detail buffer it borrowed).
function RunnerUI:unzoom()
    if self.zoom_winid and api.nvim_win_is_valid(self.zoom_winid) then
        api.nvim_win_close(self.zoom_winid, true)
    end
    self.zoom_winid = nil
    local tc = self.windows.tc
    if tc and tc.winid and api.nvim_win_is_valid(tc.winid) then
        api.nvim_set_current_win(tc.winid)
    end
end

---@private
---The geometry of the two large overlays that cover the grid — the zoom and the
---message float — both sized from `runner_ui.zoom` and centred on the editor.
---
---Both dimensions are bounded by the room there is, and both subtract the two border
---lines: a bordered float's footprint is its size *plus* its frame, so a `width` or
---`height` of 1.0 asks for a window two cells larger than the screen. The height is
---bounded by the float band (a row is kept clear above and below every float), the
---width by the screen, there being no horizontal margin.
---@param zcfg table `runner_ui.zoom`
---@return integer width, integer height, integer col, integer row
local function overlay_geometry(zcfg)
    local vim_width, vim_height = utils.get_ui_size()
    local band_row, band_h = utils.float_band()
    local width = math.max(1, math.min(math.floor(vim_width * zcfg.width + 0.5), vim_width - 2))
    local height = math.max(1, math.min(math.floor(vim_height * zcfg.height + 0.5), band_h - 2))
    -- Centred on the *footprint*, border included: `col`/`row` are where the frame is
    -- drawn, not where the text starts.
    return width,
        height,
        math.max(0, math.floor((vim_width - width - 2) / 2)),
        band_row + math.max(0, math.floor((band_h - height - 2) / 2))
end

---Zoom a detail pane: a large float over the grid showing the pane's buffer. Nothing while a
---pane is zoomed: an editable pane's letters are text, so its zoom cannot take the zoom keys,
---and a key that acted in one zoom and typed in another would be learned wrong.
---@param name string
function RunnerUI:zoom(name)
    if self.zoom_winid and api.nvim_win_is_valid(self.zoom_winid) then
        return
    end
    local source = self.windows[name]
    if not source then
        return
    end
    self.zoomed = name

    local zcfg = self.config.runner_ui.zoom
    local width, height, col, row = overlay_geometry(zcfg)
    local accent = self:accented(name)
    self.zoom_winid = surface.float(source.bufnr, {
        layer = surface.LAYER.zoom, -- over the pane grid
        width = width,
        height = height,
        col = col,
        row = row,
        border = self.config.floating_border,
        border_highlight = accent and self.config.runner_ui.editable_border_highlight
            or self.config.floating_border_highlight,
        border_group = accent and "TunaEditableBorder" or nil,
        title = accent and { { source.title, "TunaEditableBorder" } } or source.title,
        enter = true,
        keep_scrolloff = true, -- read like a buffer, not navigated like a list
    })
    vim.wo[self.zoom_winid].number = zcfg.show_nu
    vim.wo[self.zoom_winid].relativenumber = zcfg.show_rnu
    wrap_as(self.zoom_winid, self:text_panes(self.drawn_row)[name] == true)
    surface.follow_cursorline(self.zoom_winid)
    -- The source buffer already maps the close key to close_or_unzoom (set in
    -- show_ui), which closes the zoom when it's open — no extra keymap needed.
    -- Handle the zoom being closed with ":q" so our state stays consistent.
    api.nvim_create_autocmd("WinClosed", {
        group = self.augroup,
        pattern = tostring(self.zoom_winid),
        once = true,
        callback = function()
            self.zoom_winid = nil
        end,
    })
end

---Tear down every window/buffer and restore focus.
function RunnerUI:delete()
    if not self.ui_visible then
        return
    end
    for _, w in pairs(self.windows) do
        if w.bufnr and pane_owner[w.bufnr] == self.runner then
            pane_owner[w.bufnr] = nil
        end
    end
    -- The pane buffers are about to be wiped, so anything typed into them has to be
    -- moved into `pending` first — that is what lets a resize (which tears the UI
    -- down and rebuilds it) and a close-and-reopen keep an edit in progress.
    self:capture_pending()
    self.pane_tcnum = nil -- the panes are going away; nothing is on screen to capture
    self.pane_edited = false
    self.ui_visible = false
    if self.settle_timer then
        self.settle_timer:stop()
        self.settle_timer:close()
        self.settle_timer = nil
    end
    if self.augroup then
        pcall(api.nvim_del_augroup_by_id, self.augroup)
        self.augroup = nil
    end
    self:disable_diff_view()
    if self.zoom_winid and api.nvim_win_is_valid(self.zoom_winid) then
        api.nvim_win_close(self.zoom_winid, true)
    end
    self.zoom_winid = nil
    for _, w in pairs(self.windows) do
        if w.winid and api.nvim_win_is_valid(w.winid) then
            pcall(api.nvim_win_close, w.winid, true)
        end
        if w.bufnr and api.nvim_buf_is_valid(w.bufnr) then
            pcall(api.nvim_buf_delete, w.bufnr, { force = true })
        end
    end
    self.windows = {}
    if self.restore_winid and api.nvim_win_is_valid(self.restore_winid) then
        api.nvim_set_current_win(self.restore_winid)
    end
    -- Measured again when it is shown again.
    self.fit_rows = nil
    -- What a mode keeps for the board on screen goes with it (live's request to type).
    if self.runner.on_ui_hidden then
        self.runner:on_ui_hidden()
    end
end

---Say something about the mode, rather than about a process, in a large float closable with
---the same keys as the zoom (a stress helper gone on a rerun).
---@param title string
---@param text string
function RunnerUI:show_message(title, text)
    local buf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text or "", "\n", { plain = true }))
    vim.bo[buf].modifiable = false
    surface.adopt(buf, "message")

    local width, height, col, row = overlay_geometry(self.config.runner_ui.zoom)
    local win = surface.float(buf, {
        layer = surface.LAYER.overlay, -- over the grid and the zoom
        width = width,
        height = height,
        col = col,
        row = row,
        border = self.config.floating_border,
        border_highlight = self.config.floating_border_highlight,
        title = title,
        enter = true,
    })
    for _, key in ipairs(as_list(self.config.runner_ui.mappings.close)) do
        vim.keymap.set("n", key, function()
            if api.nvim_win_is_valid(win) then
                api.nvim_win_close(win, true)
            end
        end, { buffer = buf, nowait = true })
    end
    surface.read_only(buf) -- read-only, like every other surface here
end

---@private
---The rectangle the runner UI occupies on screen, borders included, as a footprint
---`{ row, col, width, height }`, or nil when nothing is on screen. A bordered float's
---reported position is already its **top-left border cell**, with the text one cell
---inside, so the two border lines are added to the size only, never subtracted from the
---origin. A split has no border and so needs neither.
---@return table?
function RunnerUI:ui_bounds()
    local top, left, bottom, right
    for _, w in pairs(self.windows) do
        if w.winid and api.nvim_win_is_valid(w.winid) then
            local pos = api.nvim_win_get_position(w.winid)
            local cfg = api.nvim_win_get_config(w.winid)
            local pad = (cfg.relative ~= "" and cfg.border and cfg.border ~= "none") and 2 or 0
            local r, c = pos[1], pos[2]
            local h = api.nvim_win_get_height(w.winid) + pad
            local wd = api.nvim_win_get_width(w.winid) + pad
            top = math.min(top or r, r)
            left = math.min(left or c, c)
            bottom = math.max(bottom or (r + h), r + h)
            right = math.max(right or (c + wd), c + wd)
        end
    end
    if not top then
        return nil
    end
    return { row = top, col = left, width = right - left, height = bottom - top }
end

---Show the key legend as the two columns the UI is really made of: the panes you only
---read on the left, wearing the ordinary border, and the ones you type into on the
---right, wearing their accent. Each half is framed in the colour of the panes it
---describes, so which keys apply where needs no explaining — and the halves are in the
---order the grid puts them, the read-only panes filling its left and the editable
---column down its right edge, so the legend covers each side with its own keys.
---
---The legend is sized to cover the runner UI entirely rather than to its own content:
---a small float over the grid leaves the panes showing around it, and a legend read
---against half a set of testcase rows is a legend competing with what it explains.
function RunnerUI:show_help()
    local editable, readonly, mode = self:legend_sections()
    local accent = self.config.runner_ui.editable_border_highlight
    local accent_hl = accent or self.config.floating_border_highlight
    local accent_group = accent and "TunaEditableBorder" or "TunaFloatBorder"
    local plain_hl = self.config.floating_border_highlight

    local vim_width = utils.get_ui_size()
    local band_row, band_h = utils.float_band()
    local function widest(lines)
        local w = 0
        for _, l in ipairs(lines) do
            w = math.max(w, vim.fn.strwidth(l))
        end
        return w
    end

    ---A titled box of the legend: every part of it has a border to say what it is.
    local function box(lines, title)
        return { lines = lines, title = " " .. title .. " ", hl = plain_hl, group = "TunaFloatBorder" }
    end

    -- One column per pane kind, or a single stacked one when the editor is too narrow
    -- to hold both: a legend that cuts off the key it is naming is worse than a taller
    -- legend. Same story when nothing in this mode is editable — there is only one
    -- half to tell you about. What the mode adds closes the left column, under the read-only
    -- half.
    local mode_box = mode and box(mode.lines, mode.title)
    local columns
    if not (self:writable_pane("si") or self:writable_pane("eo")) then
        columns = { { boxes = { box(readonly, "keys"), mode_box } } }
    else
        local read_box = box(readonly, "read-only panes")
        local edit_box = box(editable, "editable panes")
        edit_box.hl, edit_box.group = accent_hl, accent_group
        local left = math.max(widest(readonly), mode and widest(mode.lines) or 0)
        if widest(editable) + left + 4 > vim_width - 2 then
            columns = { { boxes = { read_box, edit_box, mode_box } } }
        else
            columns = { { boxes = { read_box, mode_box } }, { boxes = { edit_box } } }
        end
    end

    local height, natural = 0, 0
    for _, c in ipairs(columns) do
        c.width, c.height = 0, -2 -- stacked boxes touch, each border taking two rows
        for _, b in ipairs(c.boxes) do
            c.width = math.max(c.width, widest(b.lines))
            c.height = c.height + #b.lines + 2
        end
        height = math.max(height, c.height)
        natural = natural + c.width + 2 -- footprints, since the columns touch
    end

    -- Grow to the runner UI's own rectangle, never shrink below the content: the
    -- legend has to blot out the grid it describes, and a legend that cuts off the key
    -- it is naming is worse than one larger than the grid.
    local bounds = self:ui_bounds()
    height = math.max(1, math.min(math.max(height, bounds and bounds.height - 2 or 0), band_h - 2))
    local total = math.min(math.max(natural, bounds and bounds.width or 0), vim_width)

    -- Hand the slack to the columns so their frames tile the whole footprint rather
    -- than leaving a stripe of the UI showing beside them.
    local slack = total - natural
    for i, c in ipairs(columns) do
        if slack > 0 then
            local share = math.floor(slack / #columns)
            c.width = c.width + (i == #columns and slack - share * (#columns - 1) or share)
        end
        c.width = math.max(1, math.min(c.width, vim_width - 2))
    end
    total = 0
    for _, c in ipairs(columns) do
        total = total + c.width + 2
    end

    -- Centred on the UI it covers (on the editor when there is none), then kept inside
    -- the float band and the screen.
    local row = bounds and bounds.row - math.floor((height + 2 - bounds.height) / 2)
        or band_row + math.floor((band_h - height - 2) / 2)
    local at = bounds and bounds.col - math.floor((total - bounds.width) / 2)
        or math.floor((vim_width - total) / 2)
    row = math.max(band_row, math.min(row, band_row + band_h - height - 2))
    at = math.max(0, math.min(at, vim_width - total))

    ---The rows each of a column's boxes gets. The first fills what the taller column beside it
    ---leaves, the mode's box under it keeping to its own lines. Too little room comes off the
    ---tallest, a row at a time, so no box is left unreadable by the others and the column
    ---stays on screen: what is cut off there scrolls, and the box's footer says so.
    ---@param boxes table[]
    ---@return integer[]
    local function box_rows(boxes)
        local rows, room = {}, height - 2 * (#boxes - 1)
        for i, b in ipairs(boxes) do
            rows[i] = #b.lines
            room = room - rows[i]
        end
        rows[1] = rows[1] + math.max(room, 0)
        while room < 0 do
            local tallest = 1
            for i in ipairs(rows) do
                tallest = rows[i] > rows[tallest] and i or tallest
            end
            if rows[tallest] == 1 then
                break
            end
            rows[tallest], room = rows[tallest] - 1, room + 1
        end
        return rows
    end

    local wins = {}
    for c_at, c in ipairs(columns) do
        local box_row = row
        local heights = box_rows(c.boxes)
        c.wins = {}
        for i, b in ipairs(c.boxes) do
            local rows = heights[i]
            local buf = api.nvim_create_buf(false, true)
            api.nvim_buf_set_lines(buf, 0, -1, false, b.lines)
            vim.bo[buf].modifiable = false
            surface.adopt(buf, "help")
            local win = surface.float(buf, {
                layer = surface.LAYER.overlay,
                width = c.width,
                height = rows,
                col = at,
                row = box_row,
                border = self.config.floating_border,
                border_highlight = b.hl,
                -- The title takes the *derived* group, whose background is the border's —
                -- see `accent_editable_panes` for why the configured one won't do.
                border_group = b.group,
                title = { { b.title, b.group } },
            })
            wins[#wins + 1] = { win = win, buf = buf, column = c_at, at = i, row = box_row, rows = rows }
            c.wins[i] = wins[#wins]
            box_row = box_row + rows + 2
        end
        at = at + c.width + 2 -- the columns touch, as the runner UI's own panes do
    end

    -- The columns are one legend, so whichever way one of them goes — the close key, a
    -- `:q`, a `:close` — the other goes with it.
    local wins_only = {}
    for _, w in ipairs(wins) do
        wins_only[#wins_only + 1] = w.win
    end
    local close_all = surface.group(wins_only)

    local switch = as_list(self.config.switch_window_keys or {})
    ---The box a pane key leads to from `w`, by position as on the board: up and down its column,
    ---or across to the box level with its top.
    ---@param w table
    ---@param key_at integer the key's place in `switch_window_keys`: left, down, up, right
    ---@return table?
    local function box_from(w, key_at)
        if key_at == 2 or key_at == 3 then
            return columns[w.column].wins[w.at + (key_at == 2 and 1 or -1)]
        end
        local beside = columns[w.column + (key_at == 1 and -1 or 1)]
        for _, other in ipairs(beside and beside.wins or {}) do
            if other.row <= w.row and w.row < other.row + other.rows + 2 then
                return other
            end
        end
    end

    for _, w in ipairs(wins) do
        for _, key in ipairs(as_list(self.config.runner_ui.mappings.close)) do
            vim.keymap.set("n", key, close_all, { buffer = w.buf, nowait = true })
        end
        -- The boxes are one legend, so move between them with the keys that move between
        -- panes everywhere else.
        for i, key in ipairs(switch) do
            local target = box_from(w, i)
            vim.keymap.set("n", key, function()
                if target and api.nvim_win_is_valid(target.win) then
                    api.nvim_set_current_win(target.win)
                end
            end, { buffer = w.buf, nowait = true })
        end
        -- The legend is as read-only as the panes are, so it gets the same treatment:
        -- an `i` or a `c` here can only end in `E21` a keystroke later.
        surface.read_only(w.buf)
    end
    api.nvim_set_current_win(wins[1].win)
end

---@private
---Pad/truncate `str` to display width `len`.
local function fit(len, str)
    local w = vim.fn.strwidth(str)
    if w <= len then
        return str .. string.rep(" ", len - w)
    end
    return vim.fn.strcharpart(str, 0, len - 1) .. "…"
end

---@private
---The selector's three columns for a pane `width` wide: how wide the header and the verdict
---columns are, and whether the time still fits after them. Ten-wide columns are what every
---mode's rows line up on, so they are kept while they fit. A pane too narrow for them (a
---selector fitted to short labels, or a grid giving it a small share) sizes both to their
---content instead, and failing that gives the time up: a pane cutting a number in half says
---something untrue about the run.
---@param entries { header: string, status: string, time: string }[]
---@param width integer? nil when the selector has no window, so nothing is cutting the rows
---@return integer head_col, integer status_col, boolean with_time
local function selector_columns(entries, width)
    local WIDE = SELECTOR_WIDE
    local head_w, st_w, time_w = 0, 0, 0
    for _, e in ipairs(entries) do
        head_w = math.max(head_w, vim.fn.strwidth(e.header))
        st_w = math.max(st_w, vim.fn.strwidth(e.status))
        time_w = math.max(time_w, vim.fn.strwidth(e.time))
    end
    -- A content-sized column keeps one space after it, so the longest header or verdict
    -- still reads as a column rather than running into the next one.
    local options = {
        { WIDE, WIDE, true },
        { math.min(head_w, WIDE) + 1, math.min(st_w, WIDE) + 1, true },
        { math.min(head_w, WIDE) + 1, math.min(st_w, WIDE) + 1, false },
        -- Narrower than even that: split what there is between the two, so `fit` marks the
        -- cut with an ellipsis rather than the pane's edge swallowing the end of a word.
        { math.max(3, math.floor((width or WIDE * 2) / 2)), math.max(3, math.ceil((width or WIDE * 2) / 2)), false },
    }
    for _, try in ipairs(options) do
        if not width or try[1] + try[2] + (try[3] and time_w or 0) <= width then
            return try[1], try[2], try[3]
        end
    end
    local last = options[#options]
    return last[1], last[2], last[3]
end

---The runner whose UI holds `bufnr`, if that is one of its panes (the zoom borrows a pane's
---buffer, so it is covered too).
---@param bufnr integer
---@return table?
function M.owner_of(bufnr)
    local r = pane_owner[bufnr]
    if r and r.bufnr and api.nvim_buf_is_valid(r.bufnr) then
        return r
    end
    return nil
end

---Put away the board whose pane, or zoom, the cursor is in, landing in the window it was
---opened over (`surface.edit`). Unwritten edits stay on its runner, as when a run hides it.
function M.step_out()
    local r = M.owner_of(api.nvim_get_current_buf())
    if r then
        r:delete_ui()
    end
end

---@private
---How wide the selector pane is, or nil when the layout gave it no window (its buffer is
---still kept, and nothing truncates a buffer).
---@return integer?
function RunnerUI:selector_width()
    local w = self.windows.tc
    if w and w.winid and api.nvim_win_is_valid(w.winid) then
        return api.nvim_win_get_width(w.winid)
    end
    return nil
end

---@private
---The lines shown in the "Run" status pane: the run mode, what judges (the checker, else the
---comparison), a mode's own settings
---(`status_settings`), which of those were forced, whether the diff is on, then any
---runner-specific tail (the stress counters). The count is stable for a given runner, so it
---can size the pane at build time.
---@return string[]
function RunnerUI:status_lines()
    -- The diff row says whether the comparison is on, and nothing else: why a row has nothing
    -- to paint changes as you move between rows, and the panes themselves already say it.
    local diff_state = self.diff_view and "on" or "off"
    local mode = self.runner.mode or "normal"
    local bufnr = self.runner.bufnr
    local path = (bufnr and api.nvim_buf_is_valid(bufnr)) and api.nvim_buf_get_name(bufnr) or ""
    -- Which settings are your choice rather than tuna's: a `*` after the name, one column, where
    -- a word after the value would be the first thing a pane this narrow cuts off, and a row
    -- naming them would repeat the rows above it.
    local tools = require("tuna.run.tools")
    -- What decides the verdicts, named after the command that sets it: the checker found, else
    -- the comparison.
    local by_checker = type(self.runner.checker) == "table"
    local forced = {}
    if path ~= "" then
        forced.mode = tools.get_mode(path) == mode
        -- A checker is only ever found, never forced on, so the comparison is your choice when
        -- you turned the checker off, or when its method is overridden.
        forced.compare = not by_checker and (tools.checker_setting(path) == "off" or tools.get_compare(path) ~= nil)
        forced.source = self.runner.source ~= nil and tools.get_source(path) == self.runner.source
    end
    -- A run nothing judges (interactive's live) has neither what judges nor a diff to show.
    local judges = not self.runner.judges or self.runner:judges()
    local entries = { { "mode", mode } }
    if judges then
        entries[#entries + 1] = { by_checker and "checker" or "compare", self.runner:judge_label() }
    end
    -- A mode's own settings stand with the others (interactive's input source). Counters and
    -- the like come after, in `status_tail`.
    if self.runner.status_settings then
        vim.list_extend(entries, self.runner:status_settings())
    end
    for _, e in ipairs(entries) do
        e[1] = forced[e[1]] and (e[1] .. "*") or e[1]
    end
    if judges then
        entries[#entries + 1] = { "diff", diff_state }
    end
    if self.runner.status_tail then
        vim.list_extend(entries, self.runner:status_tail())
    end
    -- A fixed pointer at the full legend: a digest of the keys goes stale or runs long,
    -- and an unsaved edit is shown where it belongs, on its own row as `edited`.
    entries[#entries + 1] = { "help", as_list(self.config.runner_ui.mappings.help or {})[1] or "?" }

    local width = 0
    for _, e in ipairs(entries) do
        width = math.max(width, #e[1])
    end
    local lines = {}
    for _, e in ipairs(entries) do
        lines[#lines + 1] = string.format("%-" .. width .. "s: %s", e[1], e[2])
    end
    return lines
end

---@private
---Fill the "Run" status pane. Its own rectangle above the Testcases pane, in both
---the popup and split interfaces.
function RunnerUI:update_status_line()
    local w = self.windows.st
    if not (w and w.bufnr and api.nvim_buf_is_valid(w.bufnr)) then
        return
    end
    surface.render(w.bufnr, self:status_lines())
end

---The cells a window's text takes on the screen, ends included: inside a float's border, and
---short of a split's separator and statusline, which it shares with the panes beside it, so
---no two panes' areas overlap and a cursor's cell lies in its own pane's alone.
---@param winid integer
---@return { winid: integer, top: integer, left: integer, bottom: integer, right: integer }
local function text_area(winid)
    local pos = api.nvim_win_get_position(winid)
    local border = api.nvim_win_get_config(winid).border
    ---Whether the border has edge `i` (2 the top, 8 the left), a list repeating to fill eight.
    local function edge(i)
        if type(border) ~= "table" or #border == 0 then
            return 0
        end
        local c = border[(i - 1) % #border + 1]
        c = type(c) == "table" and c[1] or c
        return (c and c ~= "") and 1 or 0
    end
    local top, left = pos[1] + edge(2), pos[2] + edge(8)
    return {
        winid = winid,
        top = top,
        left = left,
        bottom = top + api.nvim_win_get_height(winid) - 1,
        right = left + api.nvim_win_get_width(winid) - 1,
    }
end

---@private
---Move focus to the nearest pane in direction `dir` ("h"/"j"/"k"/"l"), chosen by
---window geometry. Works for the floating (popup) interface too, where the
---built-in `<C-w>hjkl` motions don't cross floating windows.
---@param dir string
function RunnerUI:focus_dir(dir)
    local cur = api.nvim_get_current_win()
    local from, targets = nil, {}
    for _, name in ipairs({ "tc", "so", "eo", "si", "se", "st" }) do
        local w = self.windows[name]
        if w and w.winid and api.nvim_win_is_valid(w.winid) then
            local t = text_area(w.winid)
            -- The "Run" pane is a **read-out**, not a place to be: it holds no testcase,
            -- no keys of its own and nothing to select, so stepping into it only costs a
            -- press to step back out. It stays a possible *source* — a stray click or
            -- `<C-w>w` can still put the cursor there, and the directional keys have to
            -- get you out — but never a destination.
            if name ~= "st" then
                targets[#targets + 1] = t
            end
            if w.winid == cur then
                from = t
            end
        end
    end
    if not from then
        -- The zoom is the pane it shows, larger: a key there puts it away and moves from that
        -- pane, the cursor where it was read, as it would from the pane itself. A pane the grid
        -- leaves out moves from the selector, where putting the zoom away lands.
        if self.zoom_winid and cur == self.zoom_winid then
            local cursor = api.nvim_win_get_cursor(cur)
            local pane = self.windows[self.zoomed]
            self:unzoom()
            if pane and pane.winid and api.nvim_win_is_valid(pane.winid) then
                api.nvim_set_current_win(pane.winid)
                pcall(api.nvim_win_set_cursor, pane.winid, cursor)
            end
            return self:focus_dir(dir)
        end
        return
    end
    -- As Vim's own `<C-w>` moves are: to a pane wholly past the current one's edge in that
    -- direction, the one level with the cursor, else the nearest. The selector's cursor is on
    -- the row being looked at, so moving right from the top rows reaches Output rather than
    -- the pane level with the selector's middle.
    local row, col = from.top + vim.fn.winline() - 1, from.left + vim.fn.wincol() - 1
    ---How far `x` lies outside `[lo, hi]`.
    local function off(x, lo, hi)
        return x < lo and lo - x or (x > hi and x - hi or 0)
    end
    local best, bestscore
    for _, t in ipairs(targets) do
        if t.winid ~= cur then
            local along, across
            if dir == "l" and t.left > from.right then
                along, across = t.left - from.right, off(row, t.top, t.bottom)
            elseif dir == "h" and t.right < from.left then
                along, across = from.left - t.right, off(row, t.top, t.bottom)
            elseif dir == "j" and t.top > from.bottom then
                along, across = t.top - from.bottom, off(col, t.left, t.right)
            elseif dir == "k" and t.bottom < from.top then
                along, across = from.top - t.bottom, off(col, t.left, t.right)
            end
            local score = along and across * 1000 + along
            if score and (not bestscore or score < bestscore) then
                bestscore, best = score, t.winid
            end
        end
    end
    if best then
        api.nvim_set_current_win(best)
    end
end

---@private
---Redraw the testcase selector from `tcdata`. Split out of `update_ui` because
---typing in a pane has to refresh the rows' `edited` state *without* re-rendering
---the detail panes — rewriting the buffer under the cursor on every keystroke would
---throw the cursor back to line 1.
function RunnerUI:render_selector()
    if not (self.ui_visible and self.windows.tc and api.nvim_buf_is_valid(self.windows.tc.bufnr)) then
        return
    end
    local edited = self:unsaved_testcases()
    -- What `on_pane_edit` compares against: as long as the same rows are edited, a
    -- keystroke has nothing to redraw here.
    self.edited_sig = table.concat(edited, ",")
    local unsaved = {}
    for _, n in ipairs(edited) do
        unsaved[n] = true
    end
    local entries = {}
    for i, tc in ipairs(self.runner.tcdata) do
        -- The left column: a mode may relabel rows (run-all groups solution
        -- header rows above indented per-testcase rows).
        -- A row standing for no stored testcase names itself (`compile`); a numbered
        -- one is a testcase. The bare row of a run with nothing to test is the case
        -- between the two: it is testcase 0 and editable, but nothing is on disk yet,
        -- so it says why it is there — until it has something behind it, which is
        -- either an unwritten edit or, once `bare` is cleared, a saved file.
        local header
        if self.runner.row_label then
            header = self.runner:row_label(tc, unsaved[tc.tcnum])
        elseif tc.bare and not unsaved[tc.tcnum] then
            header = "no input"
        else
            header = type(tc.tcnum) == "number" and ("tc " .. tc.tcnum) or tostring(tc.tcnum)
        end
        -- No runtime for a just-saved counterexample: show its label
        -- (e.g. "saved") in the time column instead.
        local timestr = (tc.time and tc.time >= 0) and string.format("%.3f s", tc.time / 1000)
            or (tc.time_label or "")
        -- A row with an edit that hasn't been written reads `edited` instead of
        -- its verdict: the verdict describes the *saved* testcase, so while the
        -- two disagree it would be a claim about text that is no longer there.
        -- It says so on the row it is about, and lasts until the edit is saved
        -- (which re-runs it) or undone away. Unstyled (`TunaDone`, as `not run` is):
        -- it is the *absence* of a verdict, not a bad one, and amber is the plugin's
        -- warning colour, while nothing is wrong with an edit.
        local status, hlgroup = tc.status, tc.hlgroup
        if unsaved[tc.tcnum] then
            status, hlgroup = "edited", "TunaDone"
        end
        entries[i] = { header = header, status = status, time = timestr, hlgroup = hlgroup }
    end

    local head_col, st_col, with_time = selector_columns(entries, self:selector_width())
    local lines, regions = {}, {}
    for i, e in ipairs(entries) do
        -- The highlight is byte-addressed while `fit` pads by *display* width, so the
        -- status column's byte offset has to be measured off the padded header — a
        -- multibyte or truncated header (run-all's solution names) shifts it past its column.
        local head, st = fit(head_col, e.header), fit(st_col, e.status)
        lines[i] = head .. st .. (with_time and e.time or "")
        regions[i] = { line = i - 1, hlgroup = e.hlgroup, col = #head, len = #(st:gsub("%s+$", "")) }
    end

    local buf = self.windows.tc.bufnr
    surface.render(buf, lines)
    -- The one place the cursor is put: on the selected row, whenever that row is on another
    -- line than it was last drawn on (rows moved around it, or another row was chosen), and
    -- while the choice is still the UI's, where Vim would otherwise clamp the cursor of a
    -- shorter list onto another row. A row the user moved to is under the cursor already.
    local tc_win = self.windows.tc.winid
    local want = self:selected_index()
    if want and tc_win and api.nvim_win_is_valid(tc_win) then
        if (want ~= self.selected_line or not self.user_moved) and api.nvim_win_get_cursor(tc_win)[1] ~= want then
            pcall(api.nvim_win_set_cursor, tc_win, { want, 0 })
        end
        self.selected_line = want
    end
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, r in ipairs(regions) do
        if r.len > 0 then
            api.nvim_buf_set_extmark(buf, ns, r.line, r.col, {
                end_col = r.col + r.len,
                hl_group = r.hlgroup,
            })
        end
    end
end

---Re-render the UI from the runner's `tcdata`. Honours the `update_windows` /
---`update_details` one-shot flags set by `RunnerCore:update_ui`.
function RunnerUI:update_ui()
    -- One render per tick, however many updates ask for it. The flags below are
    -- cumulative and the render reads the runner's current `tcdata`, so a queued
    -- render already covers every call that arrives before it runs, so a fast runner
    -- (stress, or a batch of testcases landing together) costs one rebuild per tick
    -- rather than one per event.
    if self.render_scheduled then
        return
    end
    self.render_scheduled = true
    vim.schedule(function()
        self.render_scheduled = false
        if not self.ui_visible then
            return
        end
        -- Anything typed into a pane and not yet written has to be in `pending` before
        -- this render touches the panes, or the saved text would be pasted over it. Here, at
        -- the top, because it is attributed to the row the panes are *showing*, which the
        -- opening choice below can move off. (Nothing captures while you type, see
        -- `on_pane_edit`, so this is where that cost is paid: once per render.)
        self:capture_pending()
        -- Which row to open on, decided now that there are rows to choose from. The cursor is
        -- put on it by the render below, so the two never disagree.
        if self.opening and next(self.runner.tcdata) ~= nil then
            self.opening = false
            if not self.user_moved then
                self.selected_row, self.update_details = self.runner.tcdata[self:opening_row()], true
            end
        end
        self:follow_after_compile()
        -- The row on screen decides the grid (the build step gets its sources and nothing
        -- else) and the panes' titles, so a row of another kind means the panes are laid out
        -- again before anything is drawn into them. The titles are compared too: a grid that
        -- already leaves out what a run-all header blanks is the same on both kinds of row,
        -- where `so` is Output on one and Verdicts on the other. The redraw renders on its own
        -- tick.
        local row = self:current_row()
        if
            not vim.deep_equal(self:grid(row), self.drawn_layout)
            or not vim.deep_equal(self:titles_for(row), self.drawn_titles)
        then
            self:redraw_grid()
            return
        end
        -- The status line, every render: stress counters move before any row exists, and
        -- nothing else it shows depends on the rows.
        self:update_status_line()
        if next(self.runner.tcdata) == nil then
            return
        end

        if self.update_windows then
            self.update_windows = false
            self.update_details = true
            self:render_selector()
        end

        if self.update_details then
            self.update_details = false
            local tc = self:current_row()
            if tc then
                local editable = self.runner:row_editable(tc)
                -- An edit typed but not written wins over what is on disk: results
                -- landing on this row must not overwrite what you are in the middle
                -- of typing, and coming back to the row must show it again.
                local pending = editable and self.pending[tc.tcnum] or nil
                -- On the build step the panes are the sources being compiled, one each,
                -- whatever they mean on a testcase row, so they are filled from here and
                -- not from the mode: a build is the same thing in every mode.
                local build = self:build_assignment(tc)
                local text = build and build_text(build)
                -- Ask the runner what each detail pane should show. A mode can own a
                -- pane (return SKIP) so we don't clobber it — e.g. interactive's
                -- editable Input pane while you're typing into it.
                for _, name in ipairs(detail_windows) do
                    local writable = editable and (name == "si" or name == "eo")
                    -- What is stored, and what to show: the two differ exactly when an
                    -- unwritten edit is being restored into the pane.
                    local base = (text and text[name]) or self.runner:pane_content(tc, name)
                    local content = base
                    if pending and name == "si" then
                        content = pending.stdin
                    elseif pending and name == "eo" then
                        content = pending.expected
                    end
                    -- How much of what the program said is on screen, when not all of it.
                    self.windows[name].cut = nil
                    if (name == "so" or name == "se") and type(content) == "string" then
                        content, self.windows[name].cut = shown_part(content)
                    end
                    if content ~= SKIP then
                        local shown = surface.render(self.windows[name].bufnr, content, { modifiable = writable })
                        -- Deliberately *not* marked modified when an unwritten edit is
                        -- restored: `pending` is what says the row is unsaved, and a
                        -- pane left modified is a scratch buffer Vim then refuses to
                        -- quit past (see `clear_pane_modified`).
                        -- The baseline an edit is measured against is the **stored**
                        -- text, never the pending text just put on screen: measured
                        -- against the latter, a restored edit would compare equal to
                        -- itself and stop counting as unsaved.
                        local stored = base ~= SKIP and base or "" ---@cast stored string
                        -- Only the panes a testcase is typed into are measured against one.
                        if name == "si" or name == "eo" then
                            self.windows[name].baseline = content == base and shown
                                or vim.split(stored, "\n", { plain = true })
                        end
                    end
                end
                -- A mode that draws panes itself (interactive's conversation columns,
                -- whose rows have to be laid out together) does it here, once every pane
                -- it doesn't own has been rendered.
                if self.runner.on_details_rendered then
                    self.runner:on_details_rendered(self, tc)
                end
                self:follow_typed_panes()
                -- Which testcase the panes are now showing, i.e. whom a later edit of
                -- them belongs to. `nil` on a row with nothing to edit (`compile`,
                -- run-all's solution headers), so nothing can be captured for it.
                self.pane_tcnum = editable and tc.tcnum or nil
                self:mark_empty_answer()
                -- The panes now hold exactly what they were given, so the only unwritten
                -- edit on screen is one restored from `pending`.
                self.pane_edited = pending ~= nil
                -- The panes were just rewritten, so the marks on them are stale:
                -- re-diff whatever they now hold.
                if self.diff_view then
                    self:render_diff()
                end
            end
        end
    end)
end

-- The pure half of the selector's layout, for the test suite.
M._test = {
    leave_out = leave_out,
    fit_grid = fit_grid,
    selector_columns = selector_columns,
    build_text = build_text,
    build_titles = build_titles,
    paint_diff = paint_diff,
    shown_part = shown_part,
}

return M
