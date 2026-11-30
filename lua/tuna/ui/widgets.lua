-- lua/tuna/ui/widgets.lua
--
-- The floating dialogs every question tuna asks goes through, built on Neovim's own
-- window API:
--
--   * `input`  — a single-line prompt (download's paths)
--   * `editor` — side-by-side input/output buffers for editing a testcase
--   * `menu`   — a single-choice list (confirmations, templates, the testcase to act
--                on), with an optional read-only preview beneath it and notice above it,
--                and optionally a search pane that narrows it as you type (the library,
--                `:Tuna find`)
--   * `form`   — several single-choice lists answered together (clean's directory,
--                depth and match threshold)
--   * `panels` — lists in columns, each acted on alone (the `:Tuna` menu)
--
-- Each widget is a module-level singleton holding the state of the one instance
-- that can be visible at a time, which lets `resize_widgets()` rebuild whatever is
-- open after a `VimResized` event by re-invoking the same function with a `nil`
-- first arg.
--
-- Every widget is dismissed through `map_cancel`, which is the single place cancel
-- keys are bound (see the dismissal contract there): the same keypress means the same
-- thing whether the widget in front of you is a download path prompt, a testcase
-- editor or a clean confirmation.

local api = vim.api
local utils = require("tuna.utils")
local surface = require("tuna.ui.surface")
local config = require("tuna.config")

local M = {}

---Open a floating window over the editor.
---@param bufnr integer buffer to display
---@param enter boolean whether to move the cursor into the new window
---@param opts table { width, height, row, col, border, border_highlight, title, kind?,
---  keep_scrolloff?, wrap?, cursorline?, selectable? }
---@return integer winid
local function open_float(bufnr, enter, opts)
    -- Everything Vim has to be told about a scratch surface — the name, the `tuna`
    -- filetype other plugins target, and a `:w` that answers instead of erroring — comes
    -- from one place, so a widget added later cannot be born missing a piece of it. A
    -- buffer the user *types* into keeps `modified` clear as they go (`keep_clean`):
    -- there is nothing to save in a prompt, and an `acwrite` buffer left modified is one
    -- Vim refuses to quit past.
    -- `keep_clean` is armed for *every* widget buffer, not only the ones modifiable at
    -- this moment: a widget can be made editable **after** it is adopted (the chooser
    -- form's `Custom:` row is typed into inside an otherwise read-only list), and no
    -- widget reads `modified` for anything, there being nothing in a dialog to save.
    -- Adopted before the window opens: entering it fires `BufEnter`, and plugins that
    -- leave tuna's windows alone by filetype read it right then (lualine's `ignore_focus`,
    -- which keeps the statusline describing the file underneath).
    surface.adopt(bufnr, opts.kind or "widget", { keep_clean = true })
    -- A widget is a dialog: always the thing the user is being asked to act on, so it is
    -- drawn above every layer the runner UI uses — including 50, Neovim's default for a
    -- float and the grid's own, where the two would fight and a pane would appear to
    -- vanish behind the dialog.
    local winid = surface.float(bufnr, {
        layer = surface.LAYER.dialog,
        width = opts.width,
        height = opts.height,
        row = opts.row,
        col = opts.col,
        border = opts.border,
        border_highlight = opts.border_highlight,
        title = opts.title,
        enter = enter,
        -- A scrollable *content* pane (clean's file preview, the library's snippet
        -- preview) is read like a normal buffer rather than navigated as a list, so it
        -- keeps the user's own scrolloff.
        keep_scrolloff = opts.keep_scrolloff,
        wrap = opts.wrap,
    })
    if opts.cursorline ~= nil then
        -- Set with local scope: `vim.wo[win]` on the *current* window also writes the
        -- option's global value, which would leak a list's cursorline into the editor.
        api.nvim_set_option_value("cursorline", opts.cursorline, { scope = "local", win = winid })
    end
    -- Wiped when its window closes: every widget creates fresh buffers on every open
    -- and closes only its windows, so without this each prompt of a long session would
    -- leave a hidden `tuna://widget` buffer (and its buffer-local autocmds) behind for
    -- good. Nothing reads a widget buffer after its window is gone, so there is nothing
    -- to keep.
    vim.bo[bufnr].bufhidden = "wipe"
    -- A list is read by moving through it, never edited, so the keys that would try are
    -- made inert here rather than left to raise `E21` a keystroke later. Run before the
    -- widget binds its own keys, which simply take precedence.
    if not vim.bo[bufnr].modifiable then
        surface.read_only(bufnr, { selectable = opts.selectable })
    end
    return winid
end

---Close a window if it is still valid. Closing an already-closed window throws,
---so callers that can race (autocmds, resize) go through this guard.
---@param winid integer?
local function close_win(winid)
    if winid and api.nvim_win_is_valid(winid) then
        api.nvim_win_close(winid, true)
    end
end

---Dismiss the open instance of a widget that another is about to take the place of. Each
---widget is one singleton, so the state the new one writes is the state the open one's
---windows are known by: they are closed first, and the open one's `on_close` runs, as for
---any other dismissal, so a caller that must continue (download's queue) is not left
---waiting on a question that is gone. A widget `on_close` opened in its turn gives way too.
---@param widget { ui_visible: boolean, on_close: fun()? }
---@param take_down fun() closes the widget's windows without it counting as a dismissal
local function replace(widget, take_down)
    take_down()
    widget.ui_visible = false
    local on_close = widget.on_close
    widget.on_close = nil
    if on_close then
        on_close()
    end
    if widget.ui_visible then
        take_down()
        widget.ui_visible = false
    end
end

---A mapping spec is written as a single key or a list of them; this is the one place
---that difference is smoothed out.
---@param spec string|string[]|nil
---@return string[]
local function to_list(spec)
    if type(spec) == "string" then
        return { spec }
    end
    return spec or {}
end

---Bind every key of a mapping spec.
---@param spec string|string[]|nil
---@param mode string|string[] keymap mode(s)
---@param bufnr integer buffer the mapping is local to
---@param fn function callback invoked on key press
local function map_keys(spec, mode, bufnr, fn)
    for _, lhs in ipairs(to_list(spec)) do
        vim.keymap.set(mode, lhs, fn, { buffer = bufnr, noremap = true, nowait = true })
    end
end

---The plugin-wide pane keys (`switch_window_keys`, given as { left, down, up, right };
---default <C-hjkl>) as a walk through panes stacked top to bottom: down and right to the
---next, up and left to the previous.
---@param cfg table
---@return string[] next, string[] prev
local function step_keys(cfg)
    local sw = cfg.switch_window_keys or {}
    local function keys(...)
        local out = {}
        for i = 1, select("#", ...) do
            local k = select(i, ...)
            if k then
                out[#out + 1] = k
            end
        end
        return out
    end
    return keys(sw[2], sw[4]), keys(sw[3], sw[1])
end

--------------------------------------------------------------------------------
-- Dismissal contract
--------------------------------------------------------------------------------

-- Every widget in this file is cancelled the same way — prompt, menu, panels, chooser
-- form and testcase editor alike — so the habit learned on one carries to all of them:
--
--   * `<Esc>` **from normal mode cancels.** No widget is exempt: an editor holding a
--     half-written testcase closes on the same key as a menu.
--   * By default `<Esc>` **while inserting only leaves insert mode**, which is what the
--     key means everywhere else in vim. Cancelling something being typed into therefore
--     takes a second, deliberate press, so a stray Esc in a download path prompt does
--     not throw away a whole download.
--   * Both lists are `config.cancel_keys`, so a user who prefers Esc to cancel straight
--     from insert mode says so once (`cancel_keys.insert = { "<Esc>" }`) and every
--     widget follows. Nothing is filtered out behind their back; the two-press default
--     is a default, not a rule.
--   * A widget adds keys of its own on top (`q`/`Q` on the choosers and the
--     testcase editor) — its own list extends the shared one rather than replacing
--     it, which is what keeps the widgets consistent with each other.
--
-- Worth knowing when configuring: `<C-c>` cancels from normal mode, but listing it
-- under `insert` does nothing — Neovim handles `i_CTRL-C` itself and never runs a
-- mapping for it. `<Esc>` is the key to use there.
--
-- `map_cancel` is the only place cancel keys are bound, so a widget added later cannot
-- quietly grow its own dismissal behaviour.

---Bind a widget's cancel keys: the shared `config.cancel_keys` plus whatever the
---widget itself contributes, per mode.
---@param bufs integer|integer[] buffer(s) the widget is made of
---@param cancel fun() the widget's teardown
---@param opts { normal: string|string[]|nil, insert: string|string[]|nil }? the
---  widget's own keys, added to the shared ones
local function map_cancel(bufs, cancel, opts)
    opts = opts or {}
    local list = type(bufs) == "table" and bufs or { bufs --[[@as integer]] }
    local shared = config.current_setup.cancel_keys or {}
    local normal = vim.list_extend(vim.list_extend({}, to_list(shared.normal)), to_list(opts.normal))
    local insert = vim.list_extend(vim.list_extend({}, to_list(shared.insert)), to_list(opts.insert))
    for _, b in ipairs(list) do
        map_keys(normal, "n", b, cancel)
        map_keys(insert, "i", b, cancel)
    end
end

--------------------------------------------------------------------------------
-- Content panes
--------------------------------------------------------------------------------

-- How much of the editor a chooser's list may take when it comes with a preview, and
-- the fewest rows it keeps whatever happens. Beyond that the list scrolls, so a long
-- one (a snippet library of thirty files) doesn't squeeze the pane it exists to feed.
local MENU_LIST_SHARE, MENU_MIN_ROWS = 0.3, 5

-- Rows between one stacked pane's content and the next one's: its bottom border and
-- the next one's top border, and nothing else. Panes therefore *touch*, the way the
-- runner UI tiles its grid — a gap would leave a stripe of the buffer underneath
-- showing between two floats, and a line of code cutting through a dialog is both ugly
-- and hard to read past.
local PANE_STEP = 2

local preview_ns = api.nvim_create_namespace("tuna_preview")
-- The languages a preview colours with treesitter rather than 'syntax' (see `fill_preview`).
local TREESITTER = { markdown = true }

---Put content into a read-only preview pane: the lines, the syntax colouring and the
---border title. The single place that knows how such a pane is filled, so a fixed
---preview and one that follows the cursor behave identically.
---
---Colouring goes through 'syntax', never 'filetype': a throwaway preview must not fire
---FileType autocmds, which would attach an LSP and run ftplugins on it.
---@param bufnr integer preview buffer
---@param winid integer? preview window (for the title)
---@param data { title: string?, lines: string[]?, filetype: string?, highlights: { line: integer, col: integer, end_col: integer, group: string }[]? } what to show, `highlights` being byte ranges, 0-based
---@param defaults { title: string?, filetype: string? }? fallbacks for what `data` omits
local function fill_preview(bufnr, winid, data, defaults)
    defaults = defaults or {}
    if not api.nvim_buf_is_valid(bufnr) then
        return
    end
    vim.bo[bufnr].modifiable = true
    api.nvim_buf_set_lines(bufnr, 0, -1, false, data.lines or {})
    vim.bo[bufnr].modifiable = false
    vim.bo[bufnr].modified = false
    api.nvim_buf_clear_namespace(bufnr, preview_ns, 0, -1)
    for _, h in ipairs(data.highlights or {}) do
        pcall(api.nvim_buf_set_extmark, bufnr, preview_ns, h.line, h.col, { end_col = h.end_col, hl_group = h.group })
    end

    -- Cleared as well as set: a pane that follows the cursor would otherwise colour text with
    -- no language as whatever the row before it was. Set only when it changes, as it reloads
    -- the syntax file.
    local ft = data.filetype or defaults.filetype or ""
    -- Markdown is coloured by treesitter where its parser is (Neovim ships it), whose
    -- injections colour each fenced block in its own language: the syntax file colours none of
    -- them unless the user lists them in `g:markdown_fenced_languages`. Tried once per pane, which
    -- keeps that language for its life (see `lua/tuna/ui/CLAUDE.md`), else `syntax` colours it.
    if TREESITTER[ft] and vim.b[bufnr].tuna_treesitter == nil then
        vim.b[bufnr].tuna_treesitter = pcall(vim.treesitter.start, bufnr, ft)
    end
    if not vim.b[bufnr].tuna_treesitter and vim.bo[bufnr].syntax ~= ft then
        pcall(function()
            vim.bo[bufnr].syntax = ft
        end)
    end

    local title = data.title or defaults.title
    if winid and api.nvim_win_is_valid(winid) then
        -- Centred, as every title tuna draws: a pane opened without one is given it here, and
        -- Neovim would put it on the left. Content with none clears the one before it, which a
        -- nil would leave, and only then, as a float with no border takes no title at all.
        if title then
            api.nvim_win_set_config(winid, { title = " " .. title .. " ", title_pos = "center" })
        elseif api.nvim_win_get_config(winid).title then
            api.nvim_win_set_config(winid, { title = "" })
        end
        pcall(api.nvim_win_set_cursor, winid, { 1, 0 }) -- new content, read from the top
    end
end

---Move the cursor by `delta` rows in a list, `v:count1` times, wrapping around. What
---`picker_ui.mappings.focus_next`/`focus_prev` do in every list tuna draws: its menus, the
---form's and the `:Tuna` menu's lists, and the runner UI's testcase list.
---@param winid integer
---@param count integer number of selectable rows
---@param delta integer -1 (previous) or +1 (next)
function M.move_cursor(winid, count, delta)
    -- Clamp to what the buffer actually holds: a widget whose rows are being repaired
    -- (the form's edit guard) can briefly hold fewer lines than it has choices.
    count = math.min(count, api.nvim_buf_line_count(api.nvim_win_get_buf(winid)))
    if count <= 0 then
        return
    end
    local row = api.nvim_win_get_cursor(winid)[1]
    row = (row - 1 + delta * vim.v.count1) % count + 1
    pcall(api.nvim_win_set_cursor, winid, { row, 0 })
end
local move_cursor = M.move_cursor

---Read a whole buffer as a single newline-joined string.
---@param bufnr integer
---@return string
local function get_buf_text(bufnr)
    return table.concat(api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

--------------------------------------------------------------------------------
-- Single-line input prompt
--------------------------------------------------------------------------------

---@class tuna.InputWidget
---@field ui_visible boolean
---@field title string
---@field default_text string
---@field on_submit fun(text: string)?
---@field on_close fun()?
---@field skip_on_close boolean swallow the next close callback (used by resize)
---@field winid integer?
---@field bufnr integer?
local input = { ui_visible = false }

---Open a single-line input popup.
---@param title string|nil popup title, or `nil` to re-render after a resize
---@param default_text string? initial text
---@param on_submit fun(text: string)? called with the entered text on `<CR>`
---@param on_close fun()? called when the prompt is cancelled
---@param opts { insert: boolean? }? `insert` opens it typing, for a prompt with nothing offered
---  to accept as it is
function M.input(title, default_text, on_submit, on_close, opts)
    local typing
    if title == nil then -- resize: rebuild with the current text
        if not input.ui_visible then
            return
        end
        typing = api.nvim_get_mode().mode:sub(1, 1) == "i"
        input.skip_on_close = true
        input.default_text = api.nvim_buf_get_lines(input.bufnr, 0, -1, false)[1] or ""
        close_win(input.winid)
    else
        if input.ui_visible then
            replace(input, function()
                input.skip_on_close = true
                close_win(input.winid)
                input.skip_on_close = false
            end)
        end
        input.title = title
        input.default_text = default_text or ""
        input.on_submit = on_submit
        input.on_close = on_close
        typing = opts ~= nil and opts.insert == true
    end

    local cfg = config.get_buffer_config(api.nvim_get_current_buf())
    local vim_width = utils.get_ui_size()
    local band_row, band_h = utils.float_band()
    local width = math.floor(vim_width * 0.5)

    input.bufnr = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(input.bufnr, 0, -1, false, { input.default_text })
    surface.no_completion(input.bufnr)

    input.winid = open_float(input.bufnr, true, {
        width = width,
        height = 1,
        row = band_row + math.max(0, math.floor((band_h - 3) / 2)), -- one content row plus its border
        col = math.floor((vim_width - width) / 2),
        border = cfg.floating_border,
        border_highlight = cfg.floating_border_highlight,
        title = " " .. input.title .. " ",
    })
    input.ui_visible = true

    ---Tear the prompt down. `submit` decides which callback (if any) fires.
    ---@param submit boolean
    local function finish(submit)
        if not input.ui_visible then
            return
        end
        input.ui_visible = false
        if api.nvim_get_mode().mode:sub(1, 1) == "i" then
            vim.cmd("stopinsert")
        end
        local text = api.nvim_buf_get_lines(input.bufnr, 0, -1, false)[1] or ""
        close_win(input.winid)
        if submit then
            if input.on_submit then
                input.on_submit(text)
            end
        elseif input.on_close then
            input.on_close()
        end
    end

    map_keys("<CR>", { "n", "i" }, input.bufnr, function()
        finish(true)
    end)
    map_cancel(input.bufnr, function()
        finish(false)
    end)

    -- A resize closes the window itself; `skip_on_close` keeps that from being
    -- mistaken for a cancellation and firing `on_close`.
    api.nvim_create_autocmd("WinClosed", {
        buffer = input.bufnr,
        once = true,
        callback = function()
            if input.skip_on_close then
                input.skip_on_close = false
                return
            end
            finish(false)
        end,
    })

    -- Opened in **normal** mode, with the cursor at the end of the default so `a` or `A`
    -- picks up where typing would, and `<CR>` takes a default offered (a download's path).
    -- A prompt with nothing to accept (`opts.insert`) opens typing instead, the insert
    -- begun on the next tick: a chained prompt opens from inside the previous prompt's
    -- `<CR>` mapping, and the `stopinsert` that mapping issues takes effect only once it
    -- returns, which would drop an insert begun now straight back out.
    pcall(api.nvim_win_set_cursor, input.winid, { 1, math.max(0, #(input.default_text or "")) })
    if typing then
        local win = input.winid
        vim.schedule(function()
            if input.ui_visible and input.winid == win and api.nvim_get_current_win() == win then
                vim.cmd("startinsert!")
            end
        end)
    end
end

--------------------------------------------------------------------------------
-- Testcase editor (input + output, side by side)
--------------------------------------------------------------------------------

---What a save that would leave a real answer empty asks, in the runner UI and the editor alike:
---absent and empty mean different things, and the panes cannot say which was meant.
---@param tcnum integer
---@param back_to integer the window "keep editing" returns to
---@param proceed fun(expect_empty_output: boolean) not called on "keep editing", or dismissed
---@param kept fun()? called on "keep editing", or dismissed, for a caller with work to finish
function M.ask_empty_answer(tcnum, back_to, proceed, kept)
    -- Opened *out* of the write command rather than inside it. A float entered from a
    -- `BufWriteCmd` does not keep the focus: Vim restores the window the command ran in
    -- as it finishes the `:w`, which would leave the menu on screen with the cursor
    -- still in the pane behind it and no way to answer without reaching for the mouse.
    vim.schedule(function()
        M.menu(
            { "don't specify output", "expect empty output", "keep editing" },
            "the answer to testcase " .. tcnum .. " is empty",
            function(idx)
                if idx == 1 or idx == 2 then
                    proceed(idx == 2)
                elseif kept then
                    kept()
                end
            end,
            back_to,
            function()
                if kept then
                    kept()
                end
            end
        )
    end)
end

---@class tuna.EditorWidget
---@field ui_visible boolean
---@field bufnr integer source buffer the testcase belongs to
---@field tcnum string testcase number, formatted for titles
---@field callback fun(testcase: { input: string, output: string }, expect_empty_output: boolean?)?
---@field opts table?
---@field restore_winid integer?
---@field input_buf integer?
---@field input_win integer?
---@field output_buf integer?
---@field output_win integer?
---@field skip_close boolean? set while a resize closes the panes it is about to rebuild
local editor = { ui_visible = false }

---Open the two-pane testcase editor.
---@param bufnr integer|nil source buffer, or `nil` to re-render after a resize
---@param tcnum integer? testcase number (title only)
---@param input_content string? initial input pane content
---@param output_content string? initial output pane content
---@param callback fun(testcase: { input: string, output: string }, expect_empty_output: boolean?)? receives the edited content on save
---@param restore_winid integer? window to refocus once the editor closes
---@param opts { answer_words: (fun(): string?)?, settle: (fun(testcase: table, proceed: fun(expect_empty_output: boolean)))? }?
---`answer_words` is what the output pane says while it is empty, `settle` what stands between
---a save and `callback`, which it may never reach
function M.editor(bufnr, tcnum, input_content, output_content, callback, restore_winid, opts)
    local input_lines, output_lines
    local in_output, cursor -- the pane and the spot a resize finds the user in
    if bufnr == nil then -- resize: keep the current, possibly-unsaved content
        if not editor.ui_visible then
            return
        end
        input_lines = api.nvim_buf_get_lines(editor.input_buf, 0, -1, false)
        output_lines = api.nvim_buf_get_lines(editor.output_buf, 0, -1, false)
        local cur = api.nvim_get_current_win()
        if cur == editor.input_win or cur == editor.output_win then
            in_output = cur == editor.output_win
            cursor = api.nvim_win_get_cursor(cur)
        end
        -- The panes' `WinClosed` would otherwise take this for the user closing the
        -- editor: leave insert mode and hand focus back before the rebuild.
        editor.skip_close = true
        close_win(editor.input_win)
        close_win(editor.output_win)
        editor.skip_close = false
    else
        if editor.ui_visible then
            -- Opened over an open editor: the singleton is about to be repointed, and
            -- the windows it points at now would be left open with nothing knowing them.
            editor.ui_visible = false
            close_win(editor.input_win)
            close_win(editor.output_win)
        end
        editor.bufnr = bufnr
        editor.tcnum = tcnum and (tostring(tcnum) .. " ") or ""
        editor.callback = callback
        editor.opts = opts or {}
        editor.restore_winid = restore_winid
        input_lines = vim.split(input_content or "", "\n", { plain = true })
        output_lines = vim.split(output_content or "", "\n", { plain = true })
        -- What a close is compared with to tell whether anything would be lost.
        editor.saved = { input = input_content or "", output = output_content or "" }
    end

    local cfg = config.get_buffer_config(editor.bufnr)
    local ui = cfg.editor_ui
    local vim_width, vim_height = utils.get_ui_size()
    local band_row, band_h = utils.float_band()
    -- `width` is the two panes together, borders included, as every board's size is.
    local width = math.max(1, math.floor(ui.width * vim_width / 2) - 2)
    local height = math.max(1, math.min(math.floor(ui.height * vim_height), band_h - 2))
    -- Centred on the *footprint*: a bordered float's `row` is where its border is
    -- drawn, so the two border rows count towards the height being centred (see the
    -- menu). Clamped, so a tall `editor_ui.height` can't push the frame off-screen.
    local row = band_row + math.max(0, math.floor((band_h - height - 2) / 2))

    ---Create one editable pane.
    ---@param title string
    ---@param col integer
    ---@param lines string[]
    ---@return integer bufnr, integer winid
    local function make_pane(title, col, lines)
        local b = api.nvim_create_buf(false, true)
        api.nvim_buf_set_lines(b, 0, -1, false, lines)
        -- `open_float` adopts the buffer as an `acwrite` surface, so `:w` reaches the
        -- `BufWriteCmd` below that saves the testcase.
        local w = open_float(b, false, {
            width = width,
            height = height,
            row = row,
            col = col,
            border = cfg.floating_border,
            border_highlight = cfg.floating_border_highlight,
            title = " " .. title .. " " .. editor.tcnum,
        })
        vim.wo[w].number = ui.show_nu
        vim.wo[w].relativenumber = ui.show_rnu
        surface.follow_cursorline(w)
        return b, w
    end

    -- Place the two panes symmetrically about the editor's vertical centre.
    local in_win, out_win
    editor.input_buf, in_win = make_pane("input", math.floor(vim_width / 2) - width - 1, input_lines)
    editor.output_buf, out_win = make_pane("output", math.floor(vim_width / 2) + 1, output_lines)
    editor.input_win, editor.output_win = in_win, out_win
    local focus = in_output and out_win or in_win
    api.nvim_set_current_win(focus)
    if cursor then
        pcall(api.nvim_win_set_cursor, focus, cursor)
    end
    editor.ui_visible = true

    local function say_empty()
        surface.note_when_empty(editor.output_buf, editor.opts.answer_words and editor.opts.answer_words())
    end
    say_empty()

    ---Send the edited content back through the callback and clear modified flags, then run
    ---`after`. A question on the way may stop it there, and may outlive the panes: a `:wq` not
    ---typed closes them whatever the answer.
    ---@param after fun()?
    local function save(after)
        local content = { input = get_buf_text(editor.input_buf), output = get_buf_text(editor.output_buf) }
        local function write(expect_empty_output)
            if editor.callback then
                editor.callback(content, expect_empty_output)
            end
            if editor.ui_visible then
                editor.saved = content
                vim.bo[editor.input_buf].modified = false
                vim.bo[editor.output_buf].modified = false
                say_empty()
            end
            if after then
                after()
            end
        end
        if editor.opts.settle then
            editor.opts.settle(content, write)
        else
            write()
        end
    end

    ---Close both panes and restore focus. Guarded so the WinClosed autocmd that
    ---fires while we close the first pane doesn't recurse.
    local function close()
        if not editor.ui_visible or editor.skip_close then
            return
        end
        editor.ui_visible = false
        pcall(api.nvim_del_augroup_by_name, "tuna_editor_quit")
        if api.nvim_get_mode().mode:sub(1, 1) == "i" then
            vim.cmd("stopinsert")
        end
        close_win(editor.input_win)
        close_win(editor.output_win)
        if editor.restore_winid and api.nvim_win_is_valid(editor.restore_winid) then
            api.nvim_set_current_win(editor.restore_winid)
        end
    end

    -- The panes sit side by side, so the plugin-wide pane keys move between them as they
    -- move between any other panes: left to Input, right to Output, in normal and insert
    -- mode alike. Up and down have no pane to go to.
    local sw = cfg.switch_window_keys or {}
    local function go_to(win)
        return function()
            if api.nvim_win_is_valid(win) then
                api.nvim_set_current_win(win)
            end
        end
    end
    for _, b in ipairs({ editor.input_buf, editor.output_buf }) do
        map_keys(sw[1], { "n", "i" }, b, go_to(editor.input_win))
        map_keys(sw[4], { "n", "i" }, b, go_to(editor.output_win))
    end

    ---Close, asking first when the panes hold text not saved, as the runner UI does: the
    ---same three answers, and dismissing the question keeps editing, the safe answer a
    ---stray `<Esc>` gives. Text typed back to what was saved is nothing to lose.
    local function request_close()
        local now = { input = get_buf_text(editor.input_buf), output = get_buf_text(editor.output_buf) }
        local saved = editor.saved or {}
        if now.input == saved.input and now.output == saved.output then
            close()
            return
        end
        local back_to = api.nvim_get_current_win()
        local label = vim.trim(editor.tcnum)
        M.menu(
            { "save and close", "discard and close", "keep editing" },
            "unsaved testcase" .. (label ~= "" and (" " .. label) or ""),
            function(idx)
                if idx == 1 then
                    save(close)
                elseif idx == 2 then
                    close()
                elseif api.nvim_win_is_valid(back_to) then
                    api.nvim_set_current_win(back_to)
                end
            end,
            back_to,
            function()
                if api.nvim_win_is_valid(back_to) then
                    api.nvim_set_current_win(back_to)
                end
            end
        )
    end

    -- Saving is Neovim's own: `:w` saves the testcase, `:wq` and `:x` save and close, as
    -- in the runner UI. Closing goes through the shared contract plus `q`/`Q`, in normal
    -- mode only, so the first `<Esc>` only leaves insert mode, and asks before throwing
    -- an edit away.
    map_cancel({ editor.input_buf, editor.output_buf }, request_close, { normal = { "q", "Q" } })

    for _, b in ipairs({ editor.input_buf, editor.output_buf }) do
        -- `:w` / `:wq` save the testcase; closing either window tears down both.
        api.nvim_create_autocmd("BufWriteCmd", {
            buffer = b,
            callback = function()
                save()
            end,
        })
        api.nvim_create_autocmd("WinClosed", { buffer = b, callback = close })
        map_keys("ZZ", "n", b, function()
            save(close)
        end)
    end

    -- A save can ask a question, so one that also closes is held until it is answered: left
    -- alone, Vim would close the panes first, and "keep editing" would have nothing to keep.
    api.nvim_create_autocmd("CmdlineLeave", {
        group = api.nvim_create_augroup("tuna_editor_quit", { clear = true }),
        callback = function()
            local cur = api.nvim_get_current_buf()
            local cmd = surface.quit_command()
            if not (cmd and cmd.write) or (cur ~= editor.input_buf and cur ~= editor.output_buf) then
                return
            end
            local line = vim.fn.getcmdline()
            vim.cmd("let v:event.abort = v:true")
            vim.schedule(function()
                save(function()
                    close()
                    if cmd.scope == "all" then
                        pcall(api.nvim_command, line)
                    end
                end)
            end)
        end,
    })
    api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = editor.output_buf, callback = say_empty })
end

--------------------------------------------------------------------------------
-- Single-choice menu
--------------------------------------------------------------------------------

---A menu's content pane: fixed lines, or with `content` the lines of the highlighted row.
---A preview with `panes` is several panes stacked top to bottom, each described like a
---preview of one pane, and `content` then answers one table per pane, in their order.
---@class tuna.MenuPreview
---@field title string?
---@field lines string[]?
---@field filetype string?
---@field width integer? pins the float's width, so a sequence of menus keeps its size
---@field height integer? pins the pane's height
---@field fit boolean? a pane as tall as the tallest content any item gives it, at most a third
---  of the room, and not drawn when no item gives it any (not the last pane)
---@field wrap boolean? wraps its lines at word boundaries
---@field readout boolean? a line read at a glance (the library's complexity): the pane keys pass
---  over it, as the runner UI's over its Run pane, and still lead out of it
---@field selectable boolean? worth pasting from, so Visual mode copies from it
---@field panes tuna.MenuPreview[]? the panes, with `content`
---@field beside { width: integer, height: integer, list_width: integer? }? the panes to the
---  right of the search and list rather than under them, the whole float this size, borders
---  included, centred as the runner UI's grid is (not with a `notice`); `list_width` pins the
---  list's, for rows that arrive once it is open
---@field alone boolean? a pane filling the column by itself, over the others, for items of
---  another kind (the library's notes): an item answers `false` for it or for the others. Not
---  every pane
---@field content (fun(idx: integer, pane: integer?): table)? `{ title, lines, filetype, highlights }`,
---  or with `panes` a list of them, of which a call naming one `pane` needs only that one. A
---  pane answered `false` is one the item does not have, hidden while the item is shown

---@class tuna.MenuList
---@field title string its window's title, padded
---@field shown integer[] the items it lists, in order, as indices into `items`
---@field win integer?
---@field buf integer?
---@field drawn_scroll integer? how far it was scrolled sideways when its tags were drawn

---@class tuna.MenuWidget
---@field ui_visible boolean
---@field items string[]
---@field on_choice fun(idx: integer, picked: any?)?
---@field choose (fun(idx: integer, pane: integer?, lnum: integer?): any)?
---@field on_close fun()?
---@field restore_winid integer?
---@field lists tuna.MenuList[] the lists, top to bottom: one, or one per `opts.lists` title
---@field list_of (fun(idx: integer): integer)? the list item `idx` goes in
---@field at integer? the list the selection is in, which `<CR>` picks from and the preview shows
---@field preview tuna.MenuPreview?
---@field preview_idx integer? the item the preview shows
---@field row integer? the row of list `at` the cursor starts on
---@field previews { win: integer, buf: integer, i: integer, readout: boolean?, drawn: table|false?, hidden: boolean? }[]
---  the preview panes drawn, top to bottom, `i` being the pane's place in `preview.panes`,
---  `drawn` what it shows, or last showed while `hidden` (`false`: nothing yet)
---@field notice { title: string?, lines: string[] }?
---@field notice_win integer?
---@field notice_buf integer?
---@field search (fun(query: string): integer[])?
---@field search_title string the search pane's title, padded
---@field query string what the search pane holds
---@field search_win integer?
---@field search_buf integer?
---@field focus_pane "search"|"list"|"preview"? the pane a resize puts focus back in
---@field focus_preview integer? which of `previews` it is
---@field inserting boolean? whether the search pane was left typing, so arriving back types again
---@field search_col integer? the byte the search pane's cursor was on when a rebuild took it down
---@field rebuilding boolean the windows are being closed to be opened again
---@field id integer which opening this is, for rows arriving later (`menu_items`)
---@field relist fun()? shows `items` again for the search as it stands
---@field dismiss fun()? closes the menu as a cancel does
---@field tags table<integer, string> dimmed text after an item's label, by its index in `items`
local menu = { ui_visible = false, query = "", lists = {}, previews = {}, rebuilding = false, id = 0, tags = {} }
local menu_ns = api.nvim_create_namespace("tuna_menu")

---The screen rows `lines` take in a window `width` columns wide that wraps them at word
---boundaries ('linebreak').
---@param lines string[]
---@param width integer
---@return integer
local function wrapped_rows(lines, width)
    local rows = 0
    for _, line in ipairs(lines) do
        rows = rows + 1
        local used = 0
        for word, gap in line:gmatch("(%S+)(%s*)") do
            local w = api.nvim_strwidth(word)
            if used > 0 and used + w > width then
                rows, used = rows + 1, 0
            end
            used = used + w + #gap
        end
    end
    return rows
end

---One `preview.width` for a menu whose preview varies (see `lua/tuna/ui/CLAUDE.md`): the
---widest of its `names` and its `previews`, between half and seven tenths of the editor.
---@param names string[] its titles and items
---@param previews { title: string?, lines: string[]? }[] every preview it will show
---@return integer
function M.sequence_width(names, previews)
    local widest = 0
    for _, name in ipairs(names) do
        widest = math.max(widest, api.nvim_strwidth(name))
    end
    for _, p in ipairs(previews) do
        widest = math.max(widest, api.nvim_strwidth(p.title or "") + 2) -- drawn with a space each side
        for _, line in ipairs(p.lines or {}) do
            widest = math.max(widest, api.nvim_strwidth(line))
        end
    end
    local vim_width = utils.get_ui_size()
    return math.max(math.floor(vim_width * 0.5), math.min(widest + 4, math.floor(vim_width * 0.7)))
end

---@class tuna.MenuOpts
---@field notice { title: string?, lines: string[] }? a read-only pane *above* the menu, for
---  something the user needs to know before choosing (e.g. that a scan was partial)
---@field row integer? the row the cursor starts on (default 1), so a caller asking the same
---  question over and over can leave the answer last given under the cursor
---@field search (fun(query: string): integer[])? adds a search pane above the list, focused and
---  typing: on every change the list shows the items `search` returns for what is typed, in its
---  order (indices into `items`, which `on_choice` and `preview.content` still get). With one,
---  `items` may start empty, for `menu_items` to fill
---@field search_title string? the search pane's title (default `search`)
---@field lists { titles: string[], of: fun(idx: integer): integer }? the items in several lists
---  stacked under the search, titled `titles`, item `idx` in list `of(idx)` (`title` is then
---  unused): one search narrows them all, and the selection is in one of them at a time
---@field tags table<integer, string>? dimmed text after an item's label, by its index in
---  `items`, drawn beside the row rather than in it, and going wherever a search moves the item
---@field choose (fun(idx: integer, pane: integer?, lnum: integer?): any)? what `<CR>` picks of
---  item `idx`, pressed in preview pane `pane` (its place in `preview.panes`) on line `lnum`,
---  or in the search or a list (both nil): nil leaves the menu open with nothing done, anything
---  else closes it and is handed to `on_choice` after the index

---Open a generic single-choice menu. `on_choice`
---receives the 1-based index of the picked item. An optional `preview` renders a
---read-only pane *under* the menu (used by `:Tuna clean` to show the file about to
---be deleted): scroll it with `<C-d>`/`<C-u>`, or step into it with the pane-switch
---keys (`switch_window_keys`) and back. Pass `preview.width` to pin the whole float
---to a fixed width so a sequence of menus doesn't jump size between items
---(`sequence_width`).
---@param items string[]? menu labels, or `nil` to re-render after a resize
---@param title string? floating window title
---@param on_choice fun(idx: integer, picked: any?)? called with the chosen index, and what
---  `opts.choose` picked of it
---@param restore_winid integer? window to refocus once the menu closes
---@param on_close fun()? called when the menu is dismissed without a choice (Esc /
---  window closed) — so a caller that must always continue (e.g. download's batch
---  processor) isn't left hanging on a cancellation
---@param preview tuna.MenuPreview? content pane(s); with `content` they follow the highlighted
---  row (pin `width`/`height`)
---@param opts tuna.MenuOpts?
---@return integer? id the opening, for `menu_items`
function M.menu(items, title, on_choice, restore_winid, on_close, preview, opts)
    opts = opts or {}
    local search = opts.search
    ---Close every window of the open menu without it counting as a dismissal.
    local function take_down()
        menu.rebuilding = true
        for _, l in ipairs(menu.lists) do
            close_win(l.win)
        end
        for _, p in ipairs(menu.previews) do
            close_win(p.win)
        end
        close_win(menu.notice_win)
        close_win(menu.search_win)
        menu.rebuilding = false
    end
    if items == nil then -- resize
        if not menu.ui_visible then
            return
        end
        -- Rebuilt on the row the cursor is on, not back at the top, with focus in the pane
        -- it was in, typing again if it was typing.
        local sel = menu.lists[menu.at]
        if sel and sel.win and api.nvim_win_is_valid(sel.win) then
            menu.row = api.nvim_win_get_cursor(sel.win)[1]
        end
        -- The search as typed, which the change events may not have reported yet.
        if menu.search_buf and api.nvim_buf_is_valid(menu.search_buf) then
            menu.query = table.concat(api.nvim_buf_get_lines(menu.search_buf, 0, -1, false), " ")
        end
        local cur = api.nvim_get_current_win()
        menu.focus_pane, menu.focus_preview = cur == menu.search_win and "search" or "list", nil
        for k, p in ipairs(menu.previews) do
            if p.win == cur then
                menu.focus_pane, menu.focus_preview = "preview", k
            end
        end
        -- Typing, or not, is the search pane's: read there, and otherwise kept as it was left,
        -- and where in the line it was.
        if menu.focus_pane == "search" then
            menu.inserting = vim.fn.mode() == "i"
            menu.search_col = api.nvim_win_get_cursor(cur)[2]
        end
        -- A resize closes and rebuilds the windows; keep that self-inflicted
        -- WinClosed from being mistaken for a user cancellation (firing on_close).
        take_down()
    else
        if #items == 0 and not search then
            return
        end
        if menu.ui_visible then
            replace(menu, take_down)
        end
        menu.id = menu.id + 1
        menu.items = items
        local titles = opts.lists and opts.lists.titles or { title or "tuna" }
        menu.lists = vim.tbl_map(function(t)
            return { title = " " .. t .. " ", shown = {} }
        end, titles)
        menu.list_of = opts.lists and opts.lists.of or nil
        menu.at = nil
        menu.on_choice = on_choice
        menu.choose = opts.choose
        menu.on_close = on_close
        menu.restore_winid = restore_winid
        menu.preview = preview
        menu.notice = opts.notice
        menu.row = opts.row
        menu.search = search
        menu.search_title = " " .. (opts.search_title or "search") .. " "
        menu.tags = opts.tags or {}
        menu.query = ""
        menu.search_col = nil
        menu.focus_pane = search and "search" or "list"
        menu.inserting = search ~= nil
    end

    local cfg = config.get_buffer_config(api.nvim_get_current_buf())
    local vim_width = utils.get_ui_size()
    local pv = menu.preview
    local sr = menu.search
    local lists = menu.lists
    -- The preview's panes, top to bottom: its own, or the preview itself as the one pane.
    local specs = pv and (pv.panes or { pv }) or {}
    -- The panes stacked down the column, in order: all but those `alone`, which cover them.
    local stack = {}
    for i, spec in ipairs(specs) do
        if not spec.alone then
            stack[#stack + 1] = i
        end
    end
    local beside = pv and pv.beside

    ---The list item `idx` goes in.
    ---@param idx integer
    ---@return integer
    local function list_of(idx)
        local k = menu.list_of and menu.list_of(idx) or 1
        return lists[k] and k or #lists
    end

    ---Hand the items the search finds, in its order, to their lists, and return the first.
    ---@return integer?
    local function partition()
        local found
        if sr then
            local ok, got = pcall(sr, menu.query)
            found = ok and type(got) == "table" and got or {}
        else
            found = {}
            for i = 1, #menu.items do
                found[i] = i
            end
        end
        for _, l in ipairs(lists) do
            l.shown = {}
        end
        for _, idx in ipairs(found) do
            local shown = lists[list_of(idx)].shown
            shown[#shown + 1] = idx
        end
        return found[1]
    end
    local first = partition()

    ---The labels of the items list `l` shows, its buffer's lines.
    ---@param l tuna.MenuList
    ---@return string[]
    local function labels(l)
        local out = {}
        for i, idx in ipairs(l.shown) do
            out[i] = menu.items[idx]
        end
        return out
    end

    ---The cells item `idx` needs on its row: its label, a space and its tag.
    ---@param idx integer
    ---@return integer
    local function item_width(idx)
        local tag = menu.tags[idx]
        return api.nvim_strwidth(menu.items[idx]) + (tag and 1 + api.nvim_strwidth(tag) or 0)
    end

    ---The widest of the titles and the items, for a width that follows them.
    ---@return integer
    local function widest_item()
        local widest = 0
        for _, l in ipairs(lists) do
            widest = math.max(widest, api.nvim_strwidth(l.title))
        end
        for idx in ipairs(menu.items) do
            widest = math.max(widest, item_width(idx))
        end
        return widest
    end

    ---Fade the cells of `label` leading up to cell `edge`, where what covers the rest starts.
    ---@param buf integer
    ---@param line integer 0-based
    ---@param label string
    ---@param edge integer
    local function fade_label(buf, line, label, edge)
        local steps = #require("tuna").FADE
        local starts = vim.str_utf_pos(label)
        local cell = 0
        for i, start in ipairs(starts) do
            local stop = (starts[i + 1] or #label + 1) - 1
            local width = api.nvim_strwidth(label:sub(start, stop))
            if cell + width > edge then
                return
            end
            local step = steps - (edge - cell) + 1
            if step >= 1 then
                api.nvim_buf_set_extmark(buf, menu_ns, line, start - 1, { end_col = stop, hl_group = "TunaFade" .. step })
            end
            cell = cell + width
        end
    end

    ---How far list `l` is scrolled sideways, in cells.
    ---@param l tuna.MenuList
    ---@return integer
    local function list_scroll(l)
        if l.win and api.nvim_win_is_valid(l.win) and api.nvim_win_get_buf(l.win) == l.buf then
            return api.nvim_win_call(l.win, vim.fn.winsaveview).leftcol
        end
        return 0
    end

    ---Draw the tags of the rows list `l` shows. A tag follows its label, or where they do not
    ---both fit in `list_width` stays at the edge, over the label, whose last cells fade out
    ---under it so what is covered does not read as all there is. The cells at the edge change
    ---as the list scrolls sideways, so this runs again when it does.
    ---@param l tuna.MenuList
    ---@param list_width integer
    local function draw_tags(l, list_width)
        api.nvim_buf_clear_namespace(l.buf, menu_ns, 0, -1)
        local scrolled, fading = list_scroll(l), false
        l.drawn_scroll = scrolled
        for line, idx in ipairs(l.shown) do
            local tag = menu.tags[idx]
            if tag then
                local fits = item_width(idx) - scrolled <= list_width
                api.nvim_buf_set_extmark(l.buf, menu_ns, line - 1, 0, {
                    virt_text = { { fits and "" or " " }, { tag, "Comment" } },
                    virt_text_pos = fits and "eol" or "right_align",
                    hl_mode = "combine",
                })
                if not fits then
                    if not fading then
                        fading = true
                        require("tuna").setup_fades()
                    end
                    fade_label(l.buf, line - 1, menu.items[idx], scrolled + list_width - api.nvim_strwidth(tag) - 1)
                end
            end
        end
    end

    ---Fill list `l` with the items it shows and their tags.
    ---@param l tuna.MenuList
    ---@param list_width integer
    local function show_rows(l, list_width)
        vim.bo[l.buf].modifiable = true
        api.nvim_buf_set_lines(l.buf, 0, -1, false, labels(l))
        vim.bo[l.buf].modifiable = false
        draw_tags(l, list_width)
    end

    ---What each preview pane shows for item `idx`, in the order of `specs`, or with `pane` that
    ---one alone (the others empty).
    ---@param idx integer?
    ---@param pane integer?
    ---@return table[]
    local function item_data(idx, pane)
        local got
        if idx then
            local ok, data = pcall(pv.content, idx, pane)
            got = ok and type(data) == "table" and (pv.panes and data or { data }) or nil
        end
        local out = {}
        for i = 1, #specs do
            if got and got[i] == false then
                out[i] = false
            else
                out[i] = got and got[i] or { lines = {} }
            end
        end
        return out
    end

    -- A `preview.content(idx)` callback makes the panes follow the highlighted row instead
    -- of showing one fixed thing: what a chooser of *things to look at* needs (the snippet
    -- library shows the code under the cursor before it is inserted). Such a preview should
    -- pin `width`/`height`, or the float resizes on every j/k.
    ---@param idx integer? the item selected, nil when nothing is listed
    ---@return table[]
    local function preview_data(idx)
        if not (pv and pv.content) then
            return { pv }
        end
        local out = item_data(idx)
        if not idx then
            for i, spec in ipairs(specs) do
                if spec.alone then
                    out[i] = false
                end
            end
            out[stack[#stack]] = { title = "no match", lines = {} }
        end
        return out
    end

    -- How many items each list holds, whatever the search: what its height follows, so the
    -- lists do not resize as a search narrows them. A list holding none is not drawn, unless
    -- none holds any, when the first is, empty.
    local counts = {}
    for k = 1, #lists do
        counts[k] = 0
    end
    for idx = 1, #menu.items do
        local k = list_of(idx)
        counts[k] = counts[k] + 1
    end
    local drawn = {}
    for k, n in ipairs(counts) do
        if n > 0 then
            drawn[#drawn + 1] = k
        end
    end
    if #drawn == 0 then
        drawn = { 1 }
    end
    -- The selection starts in the list it was in, else the one holding the first item found, or
    -- with nothing typed the top one.
    if not (menu.at and counts[menu.at] > 0) then
        menu.at = first and menu.query ~= "" and list_of(first) or drawn[1]
    end
    local sel = lists[menu.at]
    local start_row = math.min(math.max(menu.row or 1, 1), math.max(#sel.shown, 1))
    local shown = preview_data(sel.shown[start_row])

    ---The rows each list gets in a stack `footprint` rows tall, borders included: the lists drawn
    ---share it smallest first, each as tall as its items up to an even share of what is left, and
    ---the last takes the rest. A list given fewer rows than items scrolls, and one left no row is
    ---not drawn, the lowest first and the selection's last.
    ---@param footprint integer
    ---@return integer[] heights # 0 for a list not drawn
    local function list_heights(footprint)
        local heights = {}
        for k = 1, #lists do
            heights[k] = 0
        end
        local order = vim.list_slice(drawn)
        for j = #order, 1, -1 do
            if #order * 3 > footprint and order[j] ~= menu.at then
                table.remove(order, j)
            end
        end
        table.sort(order, function(a, b)
            return counts[a] < counts[b]
        end)
        local left = footprint - 2 * #order
        for j, k in ipairs(order) do
            local share = math.floor(left / (#order - j + 1))
            heights[k] = math.max(1, j == #order and left or math.min(counts[k], share))
            left = left - heights[k]
        end
        return heights
    end

    local width
    local pinned = pv and pv.width
    if beside then
        width = math.min(beside.width, vim_width) - 2
    elseif pinned then
        -- A caller-fixed width keeps a *sequence* of previews the same size — e.g.
        -- `:Tuna clean` steps through files whose names and contents vary in length,
        -- and a float that resized on every step would be distracting.
        width = math.min(math.max(pinned, 24), vim_width - 4)
    else
        -- Display width, not byte length: a multibyte title (a problem name in a
        -- `already exists` prompt) is fewer cells than bytes, and sizing by bytes
        -- would make such floats visibly too wide.
        width = widest_item()
        for _, d in ipairs(shown) do
            width = math.max(width, api.nvim_strwidth(d.title or "") + 4)
            for _, l in ipairs(d.lines or {}) do
                width = math.max(width, api.nvim_strwidth(l))
            end
        end
        width = math.min(math.max(width + 4, 24), vim_width - 4)
    end
    local col = beside and math.floor((vim_width - width - 2) / 2 + 0.5) or math.floor((vim_width - width) / 2)
    -- Beside the list, the panes take what the list leaves of the width: the list is as wide
    -- as its widest label, and at most two fifths of the float.
    local list_w, pane_w, pane_col = width, width, col
    if beside then
        list_w = beside.list_width or math.min(math.max(widest_item() + 2, 24), math.floor(width * 0.4))
        pane_w = math.max(1, width - list_w - 2)
        pane_col = col + list_w + 2
    end

    ---The rows a `fit` pane takes: as many as the tallest content any item gives it, up to
    ---`cap`, and none when no item gives it any. An item without the pane gives it none.
    ---@param i integer the pane's place in `specs`
    ---@param cap integer
    ---@return integer
    local function fit_rows(i, cap)
        local most = 0
        for idx = 1, #menu.items do
            local data = item_data(idx, i)[i]
            most = math.max(most, data and wrapped_rows(data.lines or {}, pane_w) or 0)
            if most >= cap then
                return cap
            end
        end
        return most
    end

    ---Each preview pane's height in a column of `room` rows, borders included: a pane with a
    ---`height` keeps it, a `fit` one fits, and the last of the stack takes the rest when it
    ---follows the list, else is as tall as its lines; an `alone` one is the whole stack. A pane
    ---given no rows is not drawn.
    ---@param room integer
    ---@return integer[]
    local function pane_heights(room)
        local heights, left = {}, room
        for k = 1, #stack - 1 do
            local i = stack[k]
            local spec = specs[i]
            heights[i] = spec.height or (spec.fit and fit_rows(i, math.floor(room / 3))) or 0
            if heights[i] > 0 then
                left = left - (heights[i] + PANE_STEP)
            end
        end
        local last = stack[#stack]
        local avail = math.max(1, left - PANE_STEP)
        local own = shown[last] and shown[last].lines or {}
        heights[last] = math.max(1, math.min(specs[last].height or (pv.content and avail) or #own, avail))
        -- An `alone` pane covers the whole stack, the borders between its panes included.
        local span = -PANE_STEP
        for _, i in ipairs(stack) do
            span = span + (heights[i] > 0 and (heights[i] + PANE_STEP) or 0)
        end
        for i, spec in ipairs(specs) do
            if spec.alone then
                heights[i] = span
            end
        end
        return heights
    end

    -- Lay out the notice (if any) above the menu and the preview below it, centring
    -- the whole group vertically. Each pane costs 2 rows of border and the panes touch
    -- (see `PANE_STEP`), so the group reads as one panel.
    local nt = menu.notice
    local menu_row, menu_h, nt_h, nt_row, sr_row, heights, pv_row

    -- Heights are handed out in order of who cannot give way: the notice (what the user
    -- must read), then the list (what they act on), then the preview (what fills the
    -- rest) — each bounded by what the previous ones left, so the stack always fits,
    -- down to a 12-row editor.
    local band_row, band_h = utils.float_band()
    if beside then
        -- Two columns: the search and the lists on the left, the panes on the right, both
        -- starting at the float's top.
        local rows = math.min(beside.height, band_h)
        local top = band_row + math.floor((band_h - rows) / 2 + 0.5)
        sr_row = sr and top or nil
        menu_row = top + (sr and (1 + PANE_STEP) or 0)
        menu_h = math.max(1, rows - 2 - (sr and (1 + PANE_STEP) or 0))
        heights = pane_heights(rows)
        pv_row = top
    else
        local budget = band_h
        -- The search pane is one row, and is never what gives way.
        if sr then
            budget = budget - (1 + PANE_STEP)
        end
        if nt then
            -- The notice wraps, so its height is counted in *screen* rows, not lines.
            nt_h = 0
            for _, l in ipairs(nt.lines) do
                nt_h = nt_h + math.max(1, math.ceil(api.nvim_strwidth(l) / math.max(1, width)))
            end
            nt_h = math.max(1, math.min(nt_h, 6, budget - 6)) -- never at the cost of the list
            budget = budget - (nt_h + PANE_STEP)
        end

        -- With a preview, a long list is capped and scrolls instead of squeezing the pane
        -- it exists to feed: a 30-file library would otherwise leave two lines of code
        -- visible. Without one, the list is as tall as it needs to be. `menu_h` is the
        -- lists' rows as though they were one list, the borders between them included.
        local pv_min = pv and (1 + PANE_STEP) or 0
        local list_max = pv and math.max(MENU_MIN_ROWS, math.floor(band_h * MENU_LIST_SHARE)) or (band_h - 2)
        menu_h = math.max(1, math.min(#menu.items + 2 * (#drawn - 1), list_max, budget - 2 - pv_min))

        if nt or pv or sr then
            local used = menu_h + 2
            local stacked = 0
            if pv then
                -- Fixed `height` for a pane that must not resize between items; a
                -- cursor-following one with no height given takes all the room left, since
                -- its content changes with every keypress and a jumping float is worse than
                -- an over-tall one. Otherwise the pane is as tall as its content.
                heights = pane_heights(budget - used)
                for _, i in ipairs(stack) do
                    stacked = stacked + (heights[i] > 0 and (heights[i] + PANE_STEP) or 0)
                end
            end
            local total = (nt and (nt_h + PANE_STEP) or 0) + (sr and (1 + PANE_STEP) or 0) + used + stacked
            -- A bordered float's `row` is the top of its *footprint* — the border is drawn
            -- there, content one row below — so a stack of `total` rows starting at `first`
            -- ends exactly at `first + total - 1`, and no offset is wanted: one more
            -- would push the bottom border onto the statusline.
            local top = band_row + math.max(0, math.floor((band_h - total) / 2))
            nt_row = nt and top or nil
            sr_row = sr and (top + (nt and (nt_h + PANE_STEP) or 0)) or nil
            menu_row = top + (nt and (nt_h + PANE_STEP) or 0) + (sr and (1 + PANE_STEP) or 0)
            pv_row = menu_row + menu_h + PANE_STEP
        else
            menu_row = band_row + math.max(0, math.floor((band_h - menu_h - 2) / 2))
        end
    end
    local list_h = list_heights(menu_h + 2)

    if nt and not beside then
        -- A read-only pane for something the user must know before choosing. It is
        -- deliberately outside the focus cycle: it carries no action, and putting it
        -- in the way of the menu would slow every confirmation down.
        menu.notice_buf = api.nvim_create_buf(false, true)
        api.nvim_buf_set_lines(menu.notice_buf, 0, -1, false, nt.lines)
        vim.bo[menu.notice_buf].modifiable = false
        menu.notice_win = open_float(menu.notice_buf, false, {
            width = width,
            height = nt_h,
            row = nt_row,
            col = col,
            border = cfg.floating_border,
            border_highlight = cfg.floating_border_highlight,
            title = nt.title and (" " .. nt.title .. " ") or nil,
            wrap = true,
        })
    else
        menu.notice_win, menu.notice_buf = nil, nil
    end

    -- With a search, a list is as tall as the whole of it would be, so it does not resize as
    -- the search narrows it. Only the list the selection is in has a cursorline: it marks
    -- the one row `<CR>` picks.
    local row = menu_row
    for k, l in ipairs(lists) do
        l.win, l.buf, l.drawn_scroll = nil, nil, nil
        if list_h[k] > 0 then
            l.buf = api.nvim_create_buf(false, true)
            show_rows(l, list_w)
            l.win = open_float(l.buf, not sr and k == menu.at, {
                width = list_w,
                height = list_h[k],
                row = row,
                col = col,
                border = cfg.floating_border,
                border_highlight = cfg.floating_border_highlight,
                title = l.title,
                -- A list that fits is pinned at scrolloff 0, so its first and last rows stay
                -- reachable; one that has to scroll is read like any other buffer, so the
                -- user's own scrolloff applies.
                keep_scrolloff = list_h[k] < counts[k],
                cursorline = k == menu.at,
            })
            if k == menu.at then
                api.nvim_win_set_cursor(l.win, { start_row, 0 })
            end
            row = row + list_h[k] + PANE_STEP
        end
    end

    ---The item selected: the one on list `at`'s cursor row, nil when it lists none.
    ---@return integer?
    local function selected()
        local l = lists[menu.at]
        if not (l and l.win and api.nvim_win_is_valid(l.win)) then
            return nil
        end
        return l.shown[api.nvim_win_get_cursor(l.win)[1]]
    end

    ---Hide the panes `data` leaves out (`false`) and show the others, reconfiguring only the
    ---windows that change, so moving between items of one kind repaints nothing.
    ---@param data (table|false)[] what each pane shows, in the order of `specs`
    local function arrange(data)
        for _, p in ipairs(menu.previews) do
            local hide = data[p.i] == false
            if (p.hidden or false) ~= hide and api.nvim_win_is_valid(p.win) then
                api.nvim_win_set_config(p.win, { hide = hide })
            end
            p.hidden = hide
        end
    end

    ---Show the preview of the item selected, unless it shows that item already.
    ---With `again`, the item's panes are asked again even when it is the one shown, for content
    ---that follows what is typed; a pane whose content is what it shows is left as it is, read
    ---where it was scrolled to.
    ---@param again boolean?
    local function preview_selected(again)
        if not (pv and pv.content and #menu.previews > 0) then
            return
        end
        local idx = selected()
        if idx == menu.preview_idx and not again then
            return
        end
        menu.preview_idx = idx
        local data = preview_data(idx)
        arrange(data)
        -- A pane hidden keeps what it last showed, so coming back to the item it showed draws
        -- nothing.
        for _, p in ipairs(menu.previews) do
            local d = data[p.i]
            if d and not vim.deep_equal(p.drawn, d) then
                p.drawn = d
                fill_preview(p.buf, p.win, d, specs[p.i])
            end
        end
    end

    ---Put the selection in list `k`, its cursorline with it.
    ---@param k integer
    local function select_list(k)
        if k == menu.at or not lists[k].win then
            return
        end
        menu.at = k
        for j, l in ipairs(lists) do
            if l.win and api.nvim_win_is_valid(l.win) then
                api.nvim_set_option_value("cursorline", j == k, { scope = "local", win = l.win })
            end
        end
        preview_selected()
    end

    menu.previews = {}
    local column_top = pv_row
    for i, spec in ipairs(specs) do
        if heights[i] > 0 then
            local buf = api.nvim_create_buf(false, true)
            -- Read-only from the start, so its change keys are made inert as it opens.
            vim.bo[buf].modifiable = false
            local win = open_float(buf, false, {
                width = pane_w,
                height = heights[i],
                row = spec.alone and column_top or pv_row,
                col = pane_col,
                border = cfg.floating_border,
                border_highlight = cfg.floating_border_highlight,
                -- Read like a normal buffer, so the user's own scrolloff applies, and their
                -- cursorline while it is the pane being read.
                keep_scrolloff = true,
                wrap = spec.wrap,
                selectable = spec.selectable,
            })
            vim.wo[win].linebreak = spec.wrap == true
            surface.follow_cursorline(win)
            if shown[i] then
                fill_preview(buf, win, shown[i], spec)
            end
            menu.previews[#menu.previews + 1] = { win = win, buf = buf, i = i, readout = spec.readout, drawn = shown[i] }
            if not spec.alone then
                pv_row = pv_row + heights[i] + PANE_STEP
            end
        end
    end
    arrange(shown)
    menu.preview_idx = sel.shown[start_row]

    if sr then
        menu.search_buf = api.nvim_create_buf(false, true)
        api.nvim_buf_set_lines(menu.search_buf, 0, -1, false, { menu.query })
        surface.no_completion(menu.search_buf)
        -- Opened last and entered, so typing starts in it.
        menu.search_win = open_float(menu.search_buf, menu.focus_pane == "search", {
            width = list_w,
            height = 1,
            row = sr_row,
            col = col,
            border = cfg.floating_border,
            border_highlight = cfg.floating_border_highlight,
            title = menu.search_title,
        })
    else
        menu.search_win, menu.search_buf = nil, nil
    end
    menu.ui_visible = true

    ---@param idx integer? chosen index, or nil if cancelled
    ---@param picked any? what `choose` picked of it
    local function close(idx, picked)
        if not menu.ui_visible then
            return
        end
        menu.ui_visible = false
        if vim.fn.mode() == "i" then
            vim.cmd.stopinsert()
        end
        close_win(menu.search_win)
        for _, l in ipairs(lists) do
            close_win(l.win)
        end
        for _, p in ipairs(menu.previews) do
            close_win(p.win)
        end
        close_win(menu.notice_win)
        if menu.restore_winid and api.nvim_win_is_valid(menu.restore_winid) then
            api.nvim_set_current_win(menu.restore_winid)
        end
        if idx and menu.on_choice then
            menu.on_choice(idx, picked)
        elseif not idx and menu.on_close then
            menu.on_close()
        end
    end

    ---List what the search finds now, each list from its first row, the selection in the list
    ---holding the first item found, or with nothing typed the top one. The preview is drawn
    ---again, the same item's too, as what it shows may follow what is typed. A list left out for
    ---want of room is drawn, in place of another, when it holds what was found first, or is the
    ---top one with nothing typed.
    local function relist()
        local found = partition()
        local want = found and menu.query ~= "" and list_of(found)
        local needed = want or (menu.query == "" and drawn[1])
        if needed and not lists[needed].win then
            menu.at, menu.row = needed, 1
            M.menu(nil)
            return
        end
        local top
        for k, l in ipairs(lists) do
            if l.win and api.nvim_win_is_valid(l.win) then
                top = top or k
                show_rows(l, list_w)
                api.nvim_win_set_cursor(l.win, { 1, 0 })
            end
        end
        if want then
            select_list(want)
        elseif top then
            select_list(top)
        end
        preview_selected(true)
    end
    menu.relist = relist
    menu.dismiss = close

    ---Narrow the lists to what the search pane holds now. Run on every change, and again
    ---before anything reads a list: keys typed faster than `TextChangedI` is delivered
    ---(`fen<CR>` in one go) would otherwise act on the lists as they were before the last of
    ---them.
    local function refilter()
        if not (sr and menu.search_buf and api.nvim_buf_is_valid(menu.search_buf)) then
            return
        end
        local query = table.concat(api.nvim_buf_get_lines(menu.search_buf, 0, -1, false), " ")
        if query == menu.query then
            return
        end
        menu.query = query
        relist()
    end

    ---Choose the item selected, if there is one, and what `choose` picks of it from preview pane
    ---`pane` (nil: the search or a list), at the cursor there. Nothing picked leaves the menu as
    ---it is.
    ---@param pane { win: integer, i: integer }?
    local function submit(pane)
        refilter()
        local idx = selected()
        if not idx then
            return
        end
        local picked
        if menu.choose then
            local lnum = pane and api.nvim_win_is_valid(pane.win) and api.nvim_win_get_cursor(pane.win)[1] or nil
            picked = menu.choose(idx, pane and pane.i, lnum)
            if picked == nil then
                return
            end
        end
        close(idx, picked)
    end

    ---Move the selection within the list holding it, from whichever pane the key was pressed
    ---in, round at its ends as every list goes (`move_cursor`). Another list is reached with the
    ---pane keys.
    ---@param delta integer
    local function step(delta)
        refilter()
        local l = lists[menu.at]
        if l.win and api.nvim_win_is_valid(l.win) then
            move_cursor(l.win, #l.shown, delta)
        end
        preview_selected()
    end

    local mappings = cfg.picker_ui.mappings
    local panes = sr and { { win = menu.search_win, buf = menu.search_buf } } or {}
    for k, l in ipairs(lists) do
        if l.win then
            panes[#panes + 1] = { win = l.win, buf = l.buf, list = k }
            map_keys(mappings.focus_next, "n", l.buf, function()
                step(1)
            end)
            map_keys(mappings.focus_prev, "n", l.buf, function()
                step(-1)
            end)
            api.nvim_create_autocmd("WinScrolled", {
                buffer = l.buf,
                callback = function()
                    -- `WinScrolled` also means a scroll up or down, which moves no cell of a row.
                    if menu.ui_visible and api.nvim_win_is_valid(l.win) and list_scroll(l) ~= l.drawn_scroll then
                        draw_tags(l, list_w)
                    end
                end,
            })
            -- The panes follow the selection, and a list entered by the pane keys or the
            -- mouse takes it. Only the border titles are reconfigured (not the geometry), so
            -- the floats don't repaint as the cursor moves.
            api.nvim_create_autocmd({ "CursorMoved", "WinEnter" }, {
                buffer = l.buf,
                callback = function()
                    if menu.ui_visible and not menu.rebuilding and api.nvim_win_is_valid(l.win) then
                        select_list(k)
                        preview_selected()
                    end
                end,
            })
        end
    end

    -- Every pane submits and closes, acting on the selection: the search pane while typing
    -- too, since <CR> there has nothing else to do.
    for _, p in ipairs(menu.previews) do
        panes[#panes + 1] = p
    end
    for _, p in ipairs(panes) do
        map_keys(mappings.submit, p.buf == menu.search_buf and { "n", "i" } or "n", p.buf, function()
            submit(p.i and p or nil)
        end)
        map_cancel(p.buf, function()
            close(nil)
        end, { normal = mappings.close })
    end

    if #menu.previews > 0 then
        -- Scroll the preview, its last pane shown, without leaving the menu.
        local function scroll(key)
            local scrolled
            for _, p in ipairs(menu.previews) do
                if not p.hidden then
                    scrolled = p
                end
            end
            if scrolled and api.nvim_win_is_valid(scrolled.win) then
                api.nvim_win_call(scrolled.win, function()
                    vim.cmd("normal! " .. api.nvim_replace_termcodes(key, true, false, true))
                end)
            end
        end
        for _, p in ipairs(panes) do
            if p.buf == menu.search_buf or not p.i then
                map_keys("<C-d>", "n", p.buf, function()
                    scroll("<C-d>")
                end)
                map_keys("<C-u>", "n", p.buf, function()
                    scroll("<C-u>")
                end)
            end
        end
    end

    -- The pane keys move between the panes. Stacked, they walk the stack, search pane,
    -- lists, preview, and stop at either end. Beside, they move by position: up and down
    -- within a column, and across to the pane of the other column level with most of this
    -- one, so the list leads to the code beside it and the search pane to the notes. With
    -- focus in the preview, j/k and <C-d>/<C-u> scroll it natively. Arriving back in the
    -- search pane types again if it was left typing (`inserting`), as it opened. Of several
    -- lists, the one arrived in from another pane is the one holding the selection, which the
    -- pane left was showing or acting on.
    if #panes > 1 then
        local function go(to)
            -- First, as what was typed may rebuild the windows, `to`'s with them.
            refilter()
            if not (to and api.nvim_win_is_valid(to.win)) then
                return
            end
            local cur = api.nvim_get_current_win()
            if to.list and not vim.iter(lists):any(function(l)
                return l.win == cur
            end) then
                to = lists[menu.at]
            end
            if cur == menu.search_win then
                menu.inserting = vim.fn.mode() == "i"
            end
            vim.cmd.stopinsert()
            api.nvim_set_current_win(to.win)
            if to.win == menu.search_win and menu.inserting then
                vim.cmd("startinsert!")
            end
        end
        local left = vim.list_slice(panes, 1, #panes - #menu.previews)
        local columns = beside and { left, menu.previews } or { panes }
        ---The pane `dcol` columns and `drow` rows away from column `c`'s pane `k`, passing
        ---over a readout and a pane the item shown does not have.
        local function neighbour(c, k, dcol, drow)
            if drow ~= 0 or not beside then
                local delta = beside and drow or (dcol + drow)
                local j = k + delta
                while columns[c][j] and (columns[c][j].readout or columns[c][j].hidden) do
                    j = j + delta
                end
                return columns[c][j]
            end
            local other = columns[c + dcol]
            if not other then
                return nil
            end
            ---The rows a pane's window covers, its borders included.
            local function span(p)
                local top = api.nvim_win_get_position(p.win)[1]
                return top, top + api.nvim_win_get_height(p.win) + 1
            end
            local from, to = span(columns[c][k])
            local found, most
            for _, p in ipairs(other) do
                local top, bottom = span(p)
                local shared = math.min(to, bottom) - math.max(from, top)
                if not (p.readout or p.hidden) and (not most or shared > most) then
                    found, most = p, shared
                end
            end
            return found
        end
        -- The plugin-wide pane keys, taken as { left, down, up, right }.
        local sw = cfg.switch_window_keys or {}
        local moves = { { -1, 0 }, { 0, 1 }, { 0, -1 }, { 1, 0 } }
        for c, column in ipairs(columns) do
            for k, p in ipairs(column) do
                local modes = p.buf == menu.search_buf and { "n", "i" } or "n"
                for m, move in ipairs(moves) do
                    if sw[m] then
                        map_keys({ sw[m] }, modes, p.buf, function()
                            go(neighbour(c, k, move[1], move[2]))
                        end)
                    end
                end
            end
        end
    end

    if sr then
        local sb = menu.search_buf
        -- From the search pane the list keys move the selection, j/k with them while not
        -- typing; while typing only the keys that type nothing (<down>/<up>), so j and k
        -- can be searched for.
        local function untyped(keys)
            return vim.tbl_filter(function(k)
                return k:sub(1, 1) == "<"
            end, to_list(keys))
        end
        map_keys(mappings.focus_next, "n", sb, function()
            step(1)
        end)
        map_keys(mappings.focus_prev, "n", sb, function()
            step(-1)
        end)
        map_keys(untyped(mappings.focus_next), "i", sb, function()
            step(1)
        end)
        map_keys(untyped(mappings.focus_prev), "i", sb, function()
            step(-1)
        end)

        api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
            buffer = sb,
            callback = function()
                if menu.ui_visible then
                    refilter()
                end
            end,
        })
    end

    -- Closing any of its panes by hand closes the menu: the panes are one dialog, and a pane
    -- left over would answer nothing.
    local bufs = { menu.notice_buf }
    for _, p in ipairs(panes) do
        bufs[#bufs + 1] = p.buf
    end
    for _, b in ipairs(bufs) do
        api.nvim_create_autocmd("WinClosed", {
            buffer = b,
            callback = function()
                if not menu.rebuilding then
                    close(nil)
                end
            end,
        })
    end

    -- A resize puts focus back where it was.
    local focused = menu.focus_pane == "preview" and menu.previews[menu.focus_preview or 1]
    if focused and focused.hidden then
        focused = lists[menu.at].win and lists[menu.at] or nil
    end
    if focused then
        api.nvim_set_current_win(focused.win)
    elseif menu.focus_pane == "list" and sr then
        api.nvim_set_current_win(sel.win)
    end
    if sr and menu.focus_pane == "search" then
        local c = menu.search_col
        if c and c < #menu.query then
            api.nvim_win_set_cursor(menu.search_win, { 1, c })
        end
        if menu.inserting then
            vim.cmd(c and c < #menu.query and "startinsert" or "startinsert!")
        end
    end
    return menu.id
end

---Give an open menu with a search the rows it opened without, for a search over something
---that takes a moment to gather: it is drawn at once, typing, and what was typed meanwhile
---narrows these. None left to show closes it. Does nothing once that opening is gone.
---@param id integer what `menu` returned
---@param items string[]
---@return boolean closed whether it closed the menu, for a caller with something to say
---  about why to wait for `after_insert`
function M.menu_items(id, items)
    if not menu.ui_visible or menu.id ~= id then
        return false
    end
    if #items == 0 then
        menu.dismiss()
        return true
    end
    menu.items = items
    -- Built again, as the lists' heights follow what they hold, and a fitted pane's what the
    -- items give it.
    M.menu(nil)
    menu.relist()
    return false
end

---Run `fn` once insert mode has been left, or now outside it. A typing float closed by code
---leaves insert mode only once the code returns, and leaving it clears the command line, so a
---notice given in between is gone before it can be read: one about why the float closed waits
---for this.
---@param fn fun()
function M.after_insert(fn)
    if not vim.fn.mode():find("^i") then
        return fn()
    end
    api.nvim_create_autocmd("ModeChanged", {
        pattern = "i*:*",
        once = true,
        -- The command line is cleared after the event, so on the next tick.
        callback = function()
            vim.schedule(fn)
        end,
    })
end

--------------------------------------------------------------------------------
-- Multi-choice form (several single-choice lists visible at once)
--------------------------------------------------------------------------------

---@class tuna.FormCustom
---@field label string inline virtual-text prefix shown before the editable value
---@field default string initial text of the editable row
---@field validate fun(text: string): any?, string? returns the parsed value, or nil + an error

---@class tuna.FormWidget
---@field ui_visible boolean
---@field sections { title: string, items: string[], custom: tuna.FormCustom?, sel: integer, text: string? }[]
---@field on_submit fun(results: { index: integer, custom: any? }[])?
---@field on_close fun()?
---@field skip_close boolean swallow WinClosed events during a resize/teardown
---@field restore_winid integer?
---@field focused integer index of the focused section
---@field wins integer[]
---@field bufs integer[]
local form = { ui_visible = false }

local form_ns = api.nvim_create_namespace("tuna_form")

-- Normal-mode keys that start an edit. On the editable row they act natively; on a
-- fixed choice they do nothing, so the list can't be typed over. (`o`/`O` would add a
-- row, so they are inert everywhere.) `guard_section` is the backstop for anything
-- not listed here.
local FORM_EDIT_KEYS = { "i", "I", "a", "A", "c", "C", "s", "S", "R", "x", "X", "d", "D", "p", "P", "r", "~", "J" }

---The number of selectable rows in a section (its fixed items plus, if any, the
---editable custom row that always sits last).
---@param s table
---@return integer
local function form_rows(s)
    return #s.items + (s.custom and 1 or 0)
end

---Draw the inline label in front of a section's editable row. Uses a fixed extmark id
---so it updates in place, and is re-applied after any repair that rewrites the buffer.
---@param i integer section index
local function form_label(i)
    local s, b = form.sections[i], form.bufs[i]
    if not (s.custom and b and api.nvim_buf_is_valid(b)) then
        return
    end
    pcall(api.nvim_buf_set_extmark, b, form_ns, #s.items, 0, {
        id = 1,
        virt_text = { { s.custom.label, "Comment" } },
        virt_text_pos = "inline",
        hl_mode = "combine",
        -- Pin the label to the start of the line: with the default right gravity the
        -- mark is pushed along by text inserted at column 0, so what was typed would
        -- appear to the *left* of the label instead of after it.
        right_gravity = false,
    })
end

---Keep a section's buffer matching its model: the fixed choices are restored verbatim
---and the row count is pinned, so only the custom row's text is ever really editable.
---The label is virtual text, so it is outside the buffer and can't be edited at all.
---@param i integer section index
local function guard_section(i)
    local s, b, w = form.sections[i], form.bufs[i], form.wins[i]
    if not (s.custom and b and api.nvim_buf_is_valid(b)) then
        return
    end
    local n = #s.items
    local lines = api.nvim_buf_get_lines(b, 0, -1, false)
    local intact = #lines == n + 1
    if intact then
        for j = 1, n do
            if lines[j] ~= s.items[j] then
                intact = false
                break
            end
        end
    end
    if intact then
        s.text = lines[n + 1] -- a valid state: remember what was typed
        return
    end
    -- Something outside the custom row changed (a deleted line, a paste, an undo):
    -- rebuild from the model, keeping the typed text when it survived intact.
    if #lines == n + 1 then
        s.text = lines[n + 1]
    end
    local desired = vim.list_slice(s.items, 1, n)
    desired[n + 1] = s.text or s.custom.default
    local cur = api.nvim_win_is_valid(w) and api.nvim_win_get_cursor(w) or { n + 1, 0 }
    api.nvim_buf_set_lines(b, 0, -1, false, desired)
    form_label(i)
    if api.nvim_win_is_valid(w) then
        local r = math.min(cur[1], n + 1)
        pcall(api.nvim_win_set_cursor, w, { r, math.min(cur[2], #desired[r]) })
    end
end

---Open a vertical stack of single-choice lists, all visible at once. Move within a
---list with `picker_ui.mappings.focus_next`/`focus_prev`, switch lists with the
---plugin-wide pane-navigation keys (`switch_window_keys`, default `<C-hjkl>`),
---`<CR>` submits every list's current selection, Esc cancels. Unlike a chain of
---`menu`s, the user sees and sets all choices together. The focused section is the
---active window (cursor + cursorline), like every other multi-pane tuna float.
---
---A section may end with a `custom` row that is **edited in place**: its label is
---inline virtual text (outside the buffer, so it can't be touched) and the row holds
---just the value. Any normal edit key works on it while the fixed choices above stay
---read-only. `<CR>` in insert mode only leaves insert — it does not submit — so
---several sections can be customized in one pass. On submit each selected custom row
---is `validate`d; a failure keeps the form open, reports the error and parks the
---cursor on the offending row, so nothing typed is lost.
---@param sections { title: string, items: string[], custom: tuna.FormCustom? }[]? sections, or `nil` to resize
---@param on_submit fun(results: { index: integer, custom: any? }[])? one result per
---  section: the chosen 1-based row, plus the validated value when that row is the
---  custom one
---@param restore_winid integer? window to refocus once the form closes
---@param on_close fun()? called when the form is dismissed without submitting
function M.form(sections, on_submit, restore_winid, on_close)
    if sections == nil then -- resize: keep each section's selection and typed text
        if not form.ui_visible then
            return
        end
        for i, w in ipairs(form.wins) do
            if api.nvim_win_is_valid(w) then
                form.sections[i].sel = api.nvim_win_get_cursor(w)[1]
            end
            guard_section(i) -- refreshes `text` from the buffer
        end
        form.skip_close = true
        for _, w in ipairs(form.wins) do
            close_win(w)
        end
    else
        if #sections == 0 then
            return
        end
        if form.ui_visible then
            replace(form, function()
                form.skip_close = true
                for _, w in ipairs(form.wins or {}) do
                    close_win(w)
                end
                form.skip_close = false
            end)
        end
        form.sections = {}
        for _, s in ipairs(sections) do
            form.sections[#form.sections + 1] = {
                title = s.title,
                items = s.items,
                custom = s.custom,
                sel = 1,
                text = s.custom and s.custom.default or nil,
            }
        end
        form.on_submit = on_submit
        form.on_close = on_close
        form.restore_winid = restore_winid
        form.focused = 1
    end

    local cfg = config.get_buffer_config(api.nvim_get_current_buf())
    local vim_width = utils.get_ui_size()

    -- Width = the widest item or section title across the whole form. A custom row
    -- also has to fit its inline label plus the text typed into it.
    local width = 0
    for _, s in ipairs(form.sections) do
        width = math.max(width, api.nvim_strwidth(s.title) + 4)
        for _, it in ipairs(s.items) do
            width = math.max(width, api.nvim_strwidth(it))
        end
        if s.custom then
            width = math.max(width, api.nvim_strwidth(s.custom.label .. (s.text or s.custom.default)) + 8)
        end
    end
    width = math.min(math.max(width + 2, 20), vim_width - 4)

    -- Per-section heights, then vertically centre the whole stack. Each section costs
    -- its rows plus a 2-line border, and consecutive sections touch (see `PANE_STEP`).
    local n = #form.sections
    local band_row, band_h = utils.float_band()
    local per_cap = math.max(1, math.floor((band_h - PANE_STEP * n) / n))
    local heights, total = {}, 0
    for i, s in ipairs(form.sections) do
        heights[i] = math.max(1, math.min(form_rows(s), per_cap))
        total = total + heights[i] + PANE_STEP
    end
    -- `total` includes every section's border, and a float's `row` is the top of its
    -- footprint (see the menu), so the stack fits exactly in `total` rows from here.
    local row = band_row + math.max(0, math.floor((band_h - total) / 2))
    local col = math.floor((vim_width - width) / 2)

    form.skip_close = false -- fresh windows: a real close should count again
    form.wins, form.bufs = {}, {}
    for i, s in ipairs(form.sections) do
        local b = api.nvim_create_buf(false, true)
        local lines = vim.list_slice(s.items, 1, #s.items)
        if s.custom then
            lines[#lines + 1] = s.text or s.custom.default
        end
        api.nvim_buf_set_lines(b, 0, -1, false, lines)
        -- Only a section with a custom row is writable at all; `guard_section` then
        -- confines the writing to that one row.
        vim.bo[b].modifiable = s.custom ~= nil
        if s.custom then
            surface.no_completion(b)
        end
        local w = open_float(b, i == form.focused, {
            width = width,
            height = heights[i],
            row = row,
            col = col,
            border = cfg.floating_border,
            border_highlight = cfg.floating_border_highlight,
            title = " " .. s.title .. " ",
            cursorline = true,
        })
        api.nvim_win_set_cursor(w, { math.min(s.sel, form_rows(s)), 0 })
        form.wins[i] = w
        form.bufs[i] = b
        form_label(i)
        row = row + heights[i] + PANE_STEP -- next section's border starts where this one ends
    end
    form.ui_visible = true

    ---Tear all section windows down and restore focus.
    local function teardown()
        form.ui_visible = false
        form.skip_close = true
        for _, w in ipairs(form.wins) do
            close_win(w)
        end
        form.skip_close = false
        if form.restore_winid and api.nvim_win_is_valid(form.restore_winid) then
            api.nvim_set_current_win(form.restore_winid)
        end
    end

    local function submit()
        if not form.ui_visible then
            return
        end
        if api.nvim_get_mode().mode:sub(1, 1) == "i" then
            vim.cmd("stopinsert")
        end
        local results = {}
        for i, w in ipairs(form.wins) do
            local s = form.sections[i]
            local idx = api.nvim_win_is_valid(w) and api.nvim_win_get_cursor(w)[1] or s.sel
            results[i] = { index = idx }
            if s.custom and idx == #s.items + 1 then
                guard_section(i) -- pick up the latest typed text
                local value, err = s.custom.validate(s.text or "")
                if err then
                    -- Keep everything on screen and park on the offending row, so a
                    -- typo costs a correction rather than the whole form.
                    utils.notify(err, "WARN")
                    if api.nvim_win_is_valid(w) then
                        form.focused = i
                        api.nvim_set_current_win(w)
                        pcall(api.nvim_win_set_cursor, w, { idx, #(s.text or "") })
                    end
                    return
                end
                results[i].custom = value
            end
        end
        teardown()
        if form.on_submit then
            form.on_submit(results)
        end
    end

    local function cancel()
        if not form.ui_visible then
            return
        end
        teardown()
        if form.on_close then
            form.on_close()
        end
    end

    ---Move section focus by `delta`, wrapping. Focus is shown by the active window
    ---(cursor + cursorline), so this only moves the cursor — no per-switch window
    ---reconfig, which would repaint every float's border on each keypress.
    local function refocus(delta)
        form.focused = (form.focused - 1 + delta) % n + 1
        if api.nvim_win_is_valid(form.wins[form.focused]) then
            api.nvim_set_current_win(form.wins[form.focused])
        end
    end

    ---Switching panes mid-edit, so the pane keys work in insert mode as they do
    ---everywhere else in the plugin. Insert mode carries over only when the section
    ---landed on is sitting on its editable row — otherwise typing would go into a
    ---read-only choice — and the landing row is never moved, so a switch can't quietly
    ---change what another section has selected.
    local function refocus_insert(delta)
        refocus(delta)
        local s, w = form.sections[form.focused], form.wins[form.focused]
        local on_custom = s.custom
            and api.nvim_win_is_valid(w)
            and api.nvim_win_get_cursor(w)[1] == #s.items + 1
        if not on_custom then
            vim.cmd("stopinsert")
        end
    end

    -- The pane keys switch lists, the same keys that move between the result panes.
    local next_keys, prev_keys = step_keys(cfg)

    for i, b in ipairs(form.bufs) do
        local s = form.sections[i]
        map_keys(cfg.picker_ui.mappings.focus_next, "n", b, function()
            move_cursor(form.wins[i], form_rows(s), 1)
        end)
        map_keys(cfg.picker_ui.mappings.focus_prev, "n", b, function()
            move_cursor(form.wins[i], form_rows(s), -1)
        end)
        map_keys(next_keys, "n", b, function()
            refocus(1)
        end)
        map_keys(prev_keys, "n", b, function()
            refocus(-1)
        end)
        map_keys("<CR>", "n", b, submit)
        -- `q`/`Q` on top of the shared cancel keys; a section being typed into keeps
        -- `<Esc>` for leaving insert mode, so cancelling from there takes a second one.
        map_cancel(b, cancel, { normal = { "q", "Q" } })

        if s.custom then
            local edit_row = #s.items + 1
            -- An edit key acts natively on the custom row and is inert on the fixed
            -- choices above it. These are `expr` maps returning the key itself, so an
            -- operator such as `c`/`d` still waits for its motion as usual; re-feeding
            -- the key instead would race with the pending input.
            for _, key in ipairs(FORM_EDIT_KEYS) do
                vim.keymap.set("n", key, function()
                    return api.nvim_win_get_cursor(form.wins[i])[1] == edit_row and key or ""
                end, { buffer = b, expr = true, noremap = true, nowait = true })
            end
            map_keys({ "o", "O" }, "n", b, function() end) -- would add a row: always inert
            -- <CR> submits from insert mode too, as it would in any other prompt; it
            -- must be mapped either way, since inserting a line break here would split
            -- the row. Other sections keep whatever was typed into them, so setting
            -- several custom values before submitting still works.
            map_keys("<CR>", "i", b, submit)
            -- The pane keys keep working while typing, like the rest of the plugin's UI.
            map_keys(next_keys, "i", b, function()
                refocus_insert(1)
            end)
            map_keys(prev_keys, "i", b, function()
                refocus_insert(-1)
            end)
            -- `nvim_buf_attach` sees *every* change, including ones no mapping can
            -- intercept (`:1d`, a paste, an undo), which `TextChanged` alone misses.
            -- The repair is scheduled because the buffer is locked during the callback.
            api.nvim_buf_attach(b, false, {
                on_lines = function()
                    if not (form.ui_visible and api.nvim_buf_is_valid(b)) then
                        return true -- detach
                    end
                    vim.schedule(function()
                        if form.ui_visible and form.bufs[i] == b then
                            guard_section(i)
                        end
                    end)
                end,
            })
        end

        api.nvim_create_autocmd("WinClosed", {
            buffer = b,
            callback = function()
                if form.skip_close then
                    return
                end
                cancel()
            end,
        })
    end
end

--------------------------------------------------------------------------------
-- Panels: side-by-side lists, one focused, <CR> acting on the focused one
--------------------------------------------------------------------------------
--
-- The `form` above is the vertical relative of this: several lists on screen at once,
-- switched between with the same keys. The two differ in what `<CR>` *means*, which is
-- why they are separate rather than one widget with a flag. A form asks one question
-- with several parts, so submitting takes every list's selection together; a panel board
-- puts unrelated lists side by side, so submitting takes the selection of the list you
-- are standing in and leaves the others alone. Folding that into `form` would mean a
-- flag that changes both the layout and the meaning of the only key that acts.

---@class tuna.PanelSection
---@field title string? border title
---@field items string[]? rows, pre-formatted by the caller
---@field hint boolean? one row to read rather than a list: centred, and outside the pane keys
---@field format (fun(width: integer?): string[], table[]?)? rows (and `highlights`) laid out for
---a content width, nil meaning as wide as they need, in place of `items`: called again for
---whatever width the list ends up with, so a narrow editor shortens rows instead of cutting
---them off
---@field column integer? the column to stack the list in, left to right (default: a column of
---its own)
---@field highlights { row: integer, col: integer, end_col: integer, group: string }[]? spans to
---colour: `row` is 1-based, `col`/`end_col` byte columns, `end_col` exclusive

local panels_ns = api.nvim_create_namespace("tuna_panels")

-- Blank rows between the free-standing banner and the lists under it.
local HEAD_GAP = 1

-- The narrowest a column of self-laying-out lists is squeezed to before the board scales.
local FIT_MIN = 24

---Give a list its rows for a content `width` (nil: as wide as they need), from its `format`
---when it has one. An empty list still gets one blank row to stand on.
---@param sec table a `panels.sections` entry
---@param width integer?
local function lay_out(sec, width)
    if sec.format then
        sec.items, sec.highlights = sec.format(width)
    end
    if #sec.items == 0 then
        sec.items = { "" }
    end
end

---@class tuna.PanelsWidget
---@field ui_visible boolean
---@field sections { title: string, items: string[], highlights: table[]?, format: function?, hint: boolean?, column: integer, sel: integer }[]
---@field place { column: integer, top: integer }[] where each list was drawn, for moving focus
---@field wins integer[]
---@field bufs integer[]
---@field header string[]? banner rows drawn above the lists
---@field keys table<string, fun()>? keys of the whole board
---@field header_wins integer[] the banner's windows, one per run of letters on a row
---@field focused integer
---@field on_choice fun(section: integer, item: integer)?
---@field on_close fun()?
---@field restore_winid integer?
---@field skip_close boolean swallow WinClosed events during a resize/teardown
local panels = { ui_visible = false, sections = {}, wins = {}, bufs = {}, header_wins = {}, focused = 1 }

---Close the board's windows, the banner's and the lists', as its own doing: `skip_close` stays
---set, for the caller to clear once it is done.
local function close_board()
    panels.skip_close = true
    for _, w in ipairs(panels.header_wins) do
        close_win(w)
    end
    for _, w in ipairs(panels.wins) do
        close_win(w)
    end
end

---The windows under `layer`, topmost first, as the rectangles they cover, a float's border
---included, each with the group its background is drawn in. None of them is the current
---window while the menu is open, so one with no 'winhighlight' of its own is drawn in
---`NormalNC` where the colorscheme defines it, and one with a 'winhighlight' in what that
---puts in place of `NormalNC`, else of `NormalFloat` (`Normal` for a split).
---@param layer integer
---@return { top: integer, left: integer, bottom: integer, right: integer, group: string }[]
local function windows_below(layer)
    local nc = next(api.nvim_get_hl(0, { name = "NormalNC" })) ~= nil
    local found = {}
    for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
        local c = api.nvim_win_get_config(w)
        local float = c.relative ~= ""
        if not (float and (c.hide or (c.zindex or 50) >= layer)) then
            -- A border is eight cells, edges at 2, 4, 6 and 8, an empty one drawing nothing.
            local function edge(n)
                local cell = float and type(c.border) == "table" and c.border[n]
                cell = type(cell) == "table" and cell[1] or cell
                return (cell and cell ~= "") and 1 or 0
            end
            local base = float and "NormalFloat" or "Normal"
            local wh = vim.wo[w].winhighlight
            local group = nc and "NormalNC" or base
            if wh ~= "" then
                local map = {}
                for from, to in wh:gmatch("([^:,]+):([^,]+)") do
                    map[from] = to
                end
                group = map.NormalNC or map[base] or base
            end
            local pos = api.nvim_win_get_position(w)
            found[#found + 1] = {
                z = float and (c.zindex or 50) or 0,
                top = pos[1],
                left = pos[2],
                bottom = pos[1] + edge(2) + api.nvim_win_get_height(w) + edge(6) - 1,
                right = pos[2] + edge(8) + api.nvim_win_get_width(w) + edge(4) - 1,
                group = group,
            }
        end
    end
    table.sort(found, function(a, b)
        return a.z > b.z
    end)
    return found
end

---Cut a run of the banner where what is under it changes, each piece with the group whose
---background is under it: the topmost window's there, else `Normal`.
---@param text string
---@param row integer
---@param col integer
---@param below table[] from `windows_below`
---@return { text: string, col: integer, group: string }[]
local function pieces_over(text, row, col, below)
    local pieces = {}
    for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
        local group = "Normal"
        for _, f in ipairs(below) do
            if row >= f.top and row <= f.bottom and col >= f.left and col <= f.right then
                group = f.group
                break
            end
        end
        local last = pieces[#pieces]
        if last and last.group == group then
            last.text = last.text .. ch
        else
            pieces[#pieces + 1] = { text = ch, col = col, group = group }
        end
        col = col + api.nvim_strwidth(ch)
    end
    return pieces
end

---Single-choice lists in columns, a column stacking several top to bottom, all visible and
---one focused. `<CR>` chooses from the focused list only. Call with `sections == nil` to
---rebuild on `VimResized`, keeping each list's selection and which one had focus.
---@param sections tuna.PanelSection[]? nil to resize
---@param on_choice fun(section: integer, item: integer)?
---@param restore_winid integer?
---@param on_close fun()?
---@param header string[]? a banner above the lists, drawn only when there is room for it
---@param keys table<string, fun()>? keys of the whole board: each closes it and runs its function
function M.panels(sections, on_choice, restore_winid, on_close, header, keys)
    if sections == nil then -- resize: keep each list's selection and the focused one
        if not panels.ui_visible then
            return
        end
        for i, w in ipairs(panels.wins) do
            if api.nvim_win_is_valid(w) then
                panels.sections[i].sel = api.nvim_win_get_cursor(w)[1]
            end
        end
        close_board()
    else
        if #sections == 0 then
            return
        end
        if panels.ui_visible then
            replace(panels, function()
                close_board()
                panels.skip_close = false
            end)
        end
        panels.sections = {}
        for _, sec in ipairs(sections) do
            panels.sections[#panels.sections + 1] = {
                title = sec.title,
                items = sec.items or {},
                highlights = sec.highlights,
                format = sec.format,
                hint = sec.hint,
                column = sec.column or #panels.sections + 1,
                sel = 1,
            }
        end
        panels.on_choice = on_choice
        panels.on_close = on_close
        panels.restore_winid = restore_winid
        panels.header = header
        panels.keys = keys
        panels.focused = 1
    end

    local cfg = config.get_buffer_config(api.nvim_get_current_buf())
    local vim_width = utils.get_ui_size()

    -- Columns left to right, each a stack of lists top to bottom.
    local col_ids, stacks = {}, {}
    for i, sec in ipairs(panels.sections) do
        if not stacks[sec.column] then
            stacks[sec.column] = {}
            col_ids[#col_ids + 1] = sec.column
        end
        table.insert(stacks[sec.column], i)
    end
    table.sort(col_ids)
    -- A hint is read, never walked to: the pane keys go by what is left.
    local walkable = {}
    for id, stack in pairs(stacks) do
        walkable[id] = vim.tbl_filter(function(i)
            return not panels.sections[i].hint
        end, stack)
    end

    -- A column is as wide as its widest list, so a stack reads as one column. When the editor
    -- cannot hold the board, a column whose lists all lay themselves out (`format`) gives up
    -- width first, down to FIT_MIN: those lists shorten what they show and keep what matters,
    -- where any other list would only be cut off. Whatever is still too wide is then scaled
    -- down as a whole, so a long command name never squeezes the column beside it out of
    -- existence.
    local widths, fits, total = {}, {}, 0
    for c, id in ipairs(col_ids) do
        local w = 0
        fits[c] = true
        for _, i in ipairs(stacks[id]) do
            local sec = panels.sections[i]
            lay_out(sec, nil)
            fits[c] = fits[c] and sec.format ~= nil
            w = math.max(w, api.nvim_strwidth(sec.title or "") + 4)
            for _, it in ipairs(sec.items) do
                w = math.max(w, api.nvim_strwidth(it))
            end
        end
        widths[c] = w + 2
        total = total + widths[c] + PANE_STEP
    end
    local room = vim_width - 2
    for c = 1, #col_ids do
        if total > room and fits[c] then
            local give = math.min(total - room, math.max(0, widths[c] - FIT_MIN))
            widths[c] = widths[c] - give
            total = total - give
        end
    end
    if total > room then
        local scale = room / total
        total = 0
        for c = 1, #col_ids do
            widths[c] = math.max(6, math.floor(widths[c] * scale))
            total = total + widths[c] + PANE_STEP
        end
    end
    for c, id in ipairs(col_ids) do
        for _, i in ipairs(stacks[id]) do
            if panels.sections[i].format then
                lay_out(panels.sections[i], widths[c] - 2)
            end
        end
    end

    local band_row, band_h = utils.float_band()

    -- The banner is an ornament, so it is the first thing given up: it is drawn only if
    -- the lists still fit under it, and never at their expense. A menu that will
    -- not open on a small terminal would be a worse trade than one without a title.
    local head = panels.header
    local head_w, head_h = 0, 0
    if head and #head > 0 then
        for _, l in ipairs(head) do
            head_w = math.max(head_w, api.nvim_strwidth(l))
        end
        head_h = #head
        local deepest = 1
        for _, id in ipairs(col_ids) do
            deepest = math.max(deepest, #stacks[id])
        end
        -- Room for the banner *and* at least a few rows of every list under it.
        if head_w + 2 > vim_width or band_h < head_h + HEAD_GAP + (PANE_STEP + 3) * deepest then
            head, head_w, head_h = nil, 0, 0
        end
    else
        head = nil
    end

    -- Each list is as tall as its own content, and the columns are aligned at the top: a
    -- shared height would draw a two-row list twenty rows tall beside a twenty-row one. A
    -- column's lists share the rows the band leaves, handed out smallest need first so a
    -- short list keeps all its rows, and a list given fewer rows than it has items scrolls.
    local avail = band_h - (head and head_h + HEAD_GAP or 0)
    local heights, tallest = {}, 0
    for _, id in ipairs(col_ids) do
        local stack = stacks[id]
        local left = avail - PANE_STEP * #stack
        local by_need = vim.list_slice(stack)
        table.sort(by_need, function(a, b)
            return #panels.sections[a].items < #panels.sections[b].items
        end)
        for k, i in ipairs(by_need) do
            local share = math.floor(left / (#by_need - k + 1))
            heights[i] = math.max(1, math.min(#panels.sections[i].items, share))
            left = left - heights[i]
        end
        local footprint = 0
        for _, i in ipairs(stack) do
            footprint = footprint + heights[i] + PANE_STEP
        end
        tallest = math.max(tallest, footprint)
    end
    local board_h = tallest + (head and head_h + HEAD_GAP or 0)
    local row = band_row + math.max(0, math.floor((band_h - board_h) / 2))
    -- The banner spans the wider of itself and the lists, everything centred on one
    -- axis, so the board reads as a single object however the two compare.
    local board_w = math.max(total, head and head_w or 0)
    local col = math.max(0, math.floor((vim_width - board_w) / 2))

    panels.header_wins = {}
    if head then
        -- Free-standing: the wordmark is its letters over whatever is behind the board (the
        -- file, the runner UI) rather than one more box in it. A float paints its whole
        -- rectangle, so each run of letters on a row is a float of its own, and between
        -- them nothing is drawn at all. A letter's cell takes the background of what is
        -- under it, so a run is cut where that changes, at the edge of a window beneath.
        -- The art is centred over the board's width, so it sits over the middle of the
        -- lists whichever of the two is wider.
        -- The pieces are the lines of one buffer, a window showing each: a buffer of their
        -- own, set up as `open_float` sets up every widget's, would cost each piece what the
        -- whole board does.
        local pad = math.max(0, math.floor((board_w - head_w) / 2))
        local below = windows_below(surface.LAYER.dialog)
        local pieces = {}
        for i, line in ipairs(head) do
            local r = row + i - 1
            for s, e in line:gmatch("()[^ ]+()") do
                local c = col + pad + api.nvim_strwidth(line:sub(1, s - 1))
                for _, piece in ipairs(pieces_over(line:sub(s, e - 1), r, c, below)) do
                    piece.row = r
                    pieces[#pieces + 1] = piece
                end
            end
        end
        if #pieces > 0 then
            local hb = api.nvim_create_buf(false, true)
            api.nvim_buf_set_lines(hb, 0, -1, false, vim.tbl_map(function(p)
                return p.text
            end, pieces))
            for k, p in ipairs(pieces) do
                api.nvim_buf_set_extmark(hb, panels_ns, k - 1, 0, { end_col = #p.text, hl_group = "TunaMenuTitle" })
            end
            surface.adopt(hb, "widget")
            surface.read_only(hb)
            vim.bo[hb].bufhidden = "wipe"
            for k, p in ipairs(pieces) do
                local w = surface.float(hb, {
                    layer = surface.LAYER.dialog,
                    width = api.nvim_strwidth(p.text),
                    height = 1,
                    row = p.row,
                    col = p.col,
                    border = "none",
                    ornament = true,
                })
                api.nvim_win_set_cursor(w, { k, 0 })
                api.nvim_set_option_value("winhighlight", "NormalFloat:" .. p.group, { scope = "local", win = w })
                panels.header_wins[k] = w
            end
        end
        row = row + head_h + HEAD_GAP
    end
    -- The lists are centred under the banner rather than left-aligned with it.
    col = math.max(0, math.floor((vim_width - total) / 2))

    panels.skip_close = false -- fresh windows: a real close should count again
    panels.wins, panels.bufs, panels.place = {}, {}, {}
    for c, id in ipairs(col_ids) do
        local top = row
        for _, i in ipairs(stacks[id]) do
            local sec = panels.sections[i]
            local b = api.nvim_create_buf(false, true)
            local lines = sec.items
            if sec.hint then
                local pad = string.rep(" ", math.floor((widths[c] - api.nvim_strwidth(lines[1])) / 2))
                lines = { pad .. lines[1] }
            end
            api.nvim_buf_set_lines(b, 0, -1, false, lines)
            for _, h in ipairs(sec.highlights or {}) do
                pcall(api.nvim_buf_set_extmark, b, panels_ns, h.row - 1, h.col, { end_col = h.end_col, hl_group = h.group })
            end
            vim.bo[b].modifiable = false
            local w = open_float(b, i == panels.focused, {
                width = widths[c],
                height = heights[i],
                row = top,
                col = col,
                border = cfg.floating_border,
                border_highlight = cfg.floating_border_highlight,
                title = sec.title and (" " .. sec.title .. " ") or nil,
                -- A list that has to scroll is read like a buffer, so the user's own
                -- scrolloff applies; one that fits keeps the pin so its edge rows stay
                -- reachable (the same rule the menu follows).
                keep_scrolloff = heights[i] < #sec.items,
            })
            -- Only the current list acts on `<CR>`, so a line on the others would mark nothing.
            if not sec.hint then
                surface.follow_cursorline(w, true)
            end
            pcall(api.nvim_win_set_cursor, w, { math.min(sec.sel, #sec.items), 0 })
            panels.wins[i], panels.bufs[i] = w, b
            panels.place[i] = { column = c, top = top }
            top = top + heights[i] + PANE_STEP -- the next list's border starts where this one ends
        end
        col = col + widths[c] + PANE_STEP
    end
    panels.ui_visible = true

    local function teardown()
        panels.ui_visible = false
        close_board()
        panels.skip_close = false
        if panels.restore_winid and api.nvim_win_is_valid(panels.restore_winid) then
            api.nvim_set_current_win(panels.restore_winid)
        end
    end

    local function choose(i)
        if not panels.ui_visible then
            return
        end
        local w = panels.wins[i]
        local idx = api.nvim_win_is_valid(w) and api.nvim_win_get_cursor(w)[1] or panels.sections[i].sel
        teardown()
        if panels.on_choice then
            panels.on_choice(i, idx)
        end
    end

    local function cancel()
        if not panels.ui_visible then
            return
        end
        teardown()
        if panels.on_close then
            panels.on_close()
        end
    end

    ---Focus list `j` (nothing happens for nil). Focus is the active window, whose cursor and
    ---cursorline show it, so this only moves the cursor.
    local function focus(j)
        if j and api.nvim_win_is_valid(panels.wins[j]) then
            panels.focused = j
            api.nvim_set_current_win(panels.wins[j])
        end
    end

    ---The list a directional key lands on from list `i`: the one above or below in the same
    ---column, or in the neighbouring column the lowest one starting at or above this one's
    ---top (its first otherwise), which is the list beside it. Nil at the board's edge.
    local function neighbour(i, dcol, drow)
        local at = panels.place[i]
        local stack = walkable[col_ids[at.column]]
        if drow ~= 0 then
            for k, j in ipairs(stack) do
                if j == i then
                    return stack[k + drow]
                end
            end
            return nil
        end
        local id = col_ids[at.column + dcol]
        if not id then
            return nil
        end
        local beside = walkable[id][1]
        for _, j in ipairs(walkable[id]) do
            if panels.place[j].top <= at.top then
                beside = j
            end
        end
        return beside
    end

    -- The plugin-wide pane keys, taken as { left, down, up, right }, move by position, the
    -- way they move between the runner UI's panes.
    local sw = cfg.switch_window_keys or {}
    local moves = { { -1, 0 }, { 0, 1 }, { 0, -1 }, { 1, 0 } }

    for i, b in ipairs(panels.bufs) do
        local sec = panels.sections[i]
        map_keys(cfg.picker_ui.mappings.focus_next, "n", b, function()
            move_cursor(panels.wins[i], #sec.items, 1)
        end)
        map_keys(cfg.picker_ui.mappings.focus_prev, "n", b, function()
            move_cursor(panels.wins[i], #sec.items, -1)
        end)
        for k, move in ipairs(moves) do
            if sw[k] then
                map_keys({ sw[k] }, "n", b, function()
                    focus(neighbour(i, move[1], move[2]))
                end)
            end
        end
        map_keys(cfg.picker_ui.mappings.submit, "n", b, function()
            choose(i)
        end)
        for lhs, run in pairs(panels.keys or {}) do
            map_keys(lhs, "n", b, function()
                teardown()
                run()
            end)
        end
        map_cancel(b, cancel, { normal = cfg.picker_ui.mappings.close })
        api.nvim_create_autocmd("WinClosed", {
            buffer = b,
            callback = function()
                if panels.skip_close then
                    return
                end
                cancel()
            end,
        })
    end
end

---Rebuild whichever widgets are currently visible. Called from the `VimResized`
---autocmd so floats stay centred and proportional after the UI changes size.
function M.resize_widgets()
    M.editor(nil)
    M.input(nil)
    M.menu(nil)
    M.form(nil)
    M.panels(nil)
end

return M
