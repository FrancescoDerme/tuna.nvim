# lua/tuna/workspace

The files around problems: starters, the scratch, cleaning, the snippet library, moving between
problems and remembering them. The rules that hold everywhere are in the root `CLAUDE.md`.

## Modules

- **`scaffold.lua`**: starters for every role, `tools.SCAFFOLDS` (the solution and the helper
  roles of `tools.ROLES`), and the one template lookup downloads, `:Tuna scratch`, `clean`
  and `:Tuna scaffold` share. A solution is not a helper role in `tools`: a helper is found
  by name, a solution by being neither a helper nor a header, under any name, several per
  folder; `tool_names.solution` only says which name a helper prefers for its solution
  (`solution_bufnr`) and what a new one is called in a folder with none. Writing a file
  needs no such split, so every role is looked up the same way.
  - `scaffold.templates` is a path, an ordered list or a table by role (`["*"]` for every role
    not listed, `false` an empty file), its paths taking the file modifiers, `$(ROLE)`,
    `$(FEXT)` (the language written) and the download set when the problem is known (a
    download's task, else the sidecar's). One option rather than a folder option beside a path
    option: a folder is a path ending in `$(ROLE).$(FEXT)`. A role table's missing role goes to
    tuna's starter, not to the default folder, so the config reads as the whole list.
    `template` is the first that exists, checked by path (a path naming a modifier it cannot
    fill is skipped), else the shipped `scaffolds/<role>.<ext>`; `templates` every file the
    paths can match, those modifiers read as wildcards in a glob that escapes everything else
    `glob` reads (`$HOME`, `[`, `\`), then the shipped starters in the languages left, listed
    once per session (`shipped`). A template is for the language its extension names (none:
    every language), so a `template.cpp` never lands in a `.py`.
  - `render` fills what it can and leaves every other `$`; with no problem known, the leading
    lines naming one go, and the blank lines under them when none of them is left. The
    shipped folder is found from `scaffold.lua`'s own location (`SHIPPED`), not the
    runtimepath, where another plugin's `scaffolds/` would mix in. Each starter's header
    says it is tuna's and names `scaffold.templates`, which is how a user who configured
    nothing, or a path that does not exist, learns where templates go.
  - A helper is named after the role's first `tool_names`, the name discovery looks for first:
    a separate list of scaffold names could disagree with it and write helpers the run does not
    find. A solution goes through `widgets.input`, offered the name of the solution it is
    written beside (the current file when it is a runnable solution, else the folder's first)
    while it is free, else it with the next free number (`main2.cpp`), in that solution's
    language, unless the name typed carries another extension, which then says the language:
    a template never lands in a file of another language. A file that cannot be written is
    said, and nothing is opened. A helper's language is the one asked for, else `scaffold.language`, else the
    solution's; one the role has no template in offers the languages it has (a helper is
    compiled and run in its own language, whatever the solution's). A solution's is the one
    asked for, else that solution's, else `downloaded_files_extension`, and with no template it
    starts empty, as a download does. Only a new solution gets `template_cursor`, placed by
    `utils.place_cursor` at once, so the file is drawn with the cursor already there, and once
    only: a plugin the user installed to place it (a last-position restore) has the last word.
  - Every starter that reads a test count reads it as the solution starter does (`int tt = 1;
    cin >> tt;`), on a line marked `comment out for a single test`: the bruteforce, the checker
    (run once per testcase file, looping over its tests) and the interactor, which reads the
    count from the testcase file, the jury's hidden data, and tells it to the solution. The
    generator writes whatever format the problem takes, so it has none. A checker answers by
    its exit code alone, naming only trailing output, and the interactor stops at the first
    game lost, after which it and the solution are no longer in step. The C++ solution and
    bruteforce print with `setprecision(0) << fixed`, marked `raise to 10 for real answers`:
    nearly every problem is an integer one, and there a value that became a double by accident
    (`ceil`, `pow`) still prints as an integer, where a precision of 10 prints `3.0000000000`
    and fails. The two print alike, so a stress test compares like with like. `languages` feeds
    the completion of `:Tuna scaffold <role> <Tab>`. `create` takes `{ open, on_done }`, so a
    caller can chain it, and a role's `tool_names` as the role (`role_of`: `main`, `brute`),
    the names a user sees on the files; completion and the docs keep to the role words.
  - **A run that needs a helper it does not have offers its starter** (`create_missing`): a
    menu naming the files (`create gen.cpp and brute.cpp` / `stop`), rather than a warning,
    from stress and the interactor source, on the first run and on a rerun alike. It writes
    them through `create` (the language fallback included), opens the first in the editor
    window and lists the rest, and runs nothing, a starter being where a helper begins. A
    rerun from the board passes `before`, which puts the board away so the file opens in the
    window it was over. Only a helper that is *absent* is offered: `tools.helper` returns a
    note for a configured one that is broken, and a starter beside the solution would not be
    the one used, so that is still reported. A saved forced mode giving way to the automatic
    one is not a run asking for the mode, and offers nothing. `instead` adds a way on without
    them between Create and Stop (stress's search for crashes, when only the bruteforce is
    missing).
- **`clean.lua`**
  - "Unused" means a file still similar to the template that would produce it: a line-LCS
    ratio (`similarity`, with modifier lines matched as wildcards) at or above a threshold.
    Every file compares against every template of its role (`scaffold.templates`, a helper
    by its `tool_names`, anything else a solution), a modifier only a problem fills matching
    anything, so no sidecar is needed, and the best match wins: which template a file came
    from is recorded nowhere. Globs are cached per scan by pattern. The files read are the
    sources (`source_test`): every language the config compiles or runs, by Neovim's filetype
    for the name (`tools.filetype_of`), plus the languages tuna ships starters in and
    downloads into, headers left out. Reading a language only ever keeps more, which is why
    it follows the config rather than a list: a source is asked about, never deleted unasked,
    a build with a source of its name beside it is no orphan (`source_stems`), and a folder a
    source stores its testcases in is kept. A file that is one of
    its role's templates is never offered, an empty one included; any other empty file is
    always unused.
  - The flow is floats only: a `form` for directory, depth and threshold, then one
    `delete`/`keep`/`stop` menu per file with a preview, sorted by match, at one width for the
    pass (`widgets.sequence_width`, over every title and preview, each preview read again at its
    prompt, since the pass deletes as it goes), each starting on the answer last given
    (`ui.row`), and the same for directories. A pinned file (`scan` marks it) comes after the other files, is
    titled `pinned, …` and starts on `keep` whatever was answered last, so a run of Deletes
    cannot carry it along. A prompt dismissed is `stop`: the pass ends there and still says
    what it removed.
  - **Scan cost is bounded**: pruning at traversal (`descend_into`, `clean.skip_directories`,
    dot-directories, judged by the directory's own name at every depth: `vim.fs.dir` hands
    `skip` the path relative to the root), a shared `clean.max_entries` budget reported through
    the `notice` pane, early rejection on the line-count ceiling, and a 1 MiB size guard. A
    walk that raises is a partial scan too, said once, with what it found still offered.
  - **Directory pass**: offers directories left empty apart from disposable files (testcases
    and the sidecar). Directories are evaluated post-order, deepest first. Directories the run
    emptied are evaluated before the general sweep, so the budget can't starve them.
    `protected_directories` covers the scan root, cwd, launch directory, configured roots, home
    and its XDG/standard subdirectories, system directories and `clean.protected_directories`.
  - A folder of testcases kept apart from its solution (a `testcases_directory` such as
    `tests`, a library's shared one, the directory backend's `tests/1`) holds nothing else
    either, so one that a source still on disk stores into is kept (`holds_live_testcases`).
    Only the sources in the directories above it, within the scan, are asked (`stores_in`,
    each by the config a buffer of it would get, `.tuna.lua` included, read only for a
    directory that would otherwise be offered): a store elsewhere is not found.
  - **A build whose source is gone** is offered in the file pass, ahead of everything
    (`orphaned_build`): a file shaped like a build output (`ARTIFACT_EXTS`, one leading dot
    ignored) that is a compiled program by its first bytes (`is_program`: ELF, Mach-O, PE),
    with no source of its stem beside it in a language the scan reads. The bytes decide, not
    the name, as a problem folder holds files without an extension that are no build; nor the
    compile command, which may name no output (`rustc`). Its preview gives its size and age.
    A source deleted takes its builds with it (`builds_of`, by the same name rule and bytes,
    plus a `.dSYM` bundle), unasked: nothing can rebuild them, and left behind they would keep
    its directory from being offered.
  - Every modified buffer is saved first (otherwise an open buffer rewrites a deleted file),
    and buffers of deleted files are wiped.
- **`scratch.lua`**: the scratch is a template minus its leading modifier header
  (`split_template`). A scratch with anything written in it (its loaded buffer, else its file)
  asks `resume` / `restart`, previewing what it holds. Restarting, and a missing or blank
  scratch, go to the template question, opened straight from the first menu's choice (which
  fires after that menu has closed) so no frame is drawn without a dialog, a menu with a body
  preview: `template_choices` offers the solution's `scaffold.templates` (a task-only modifier
  read as a glob wildcard, since no problem exists yet), the general one first (`template_path`,
  the one a solution with no problem known gets): the configured order puts a judge's ahead of
  it for downloads, which know the judge, and a scratch does not. Then an empty file.
  Dismissing creates nothing, and with no template at all the scratch opens empty. `download
  sync` sets `M.pending` and starts a download of mode `sync` (see
  `lua/tuna/problem/CLAUDE.md`), saying in its own start message that the page the button is
  pressed on decides what is downloaded, which is why there is no option for it.
  `is_scratch(path, cfg)` is how `:Tuna pin` and the menu know the scratch, which is no
  problem yet and is never pinned; `M.absorb(filepath, cfg, template)` keeps as many header lines as
  the template the problem was written from (returned by `store_downloaded_task`), replaces
  the body with the scratch *buffer* lines, saves, moves the cursor, and deletes the scratch.
- **`recent.lua`**: `stdpath("state")/tuna/recent.json`, written with a debounce and flushed on
  `VimLeavePre`, read once per session. It holds `problems` and `contests`, most recent first
  and capped by `recent.problems`/`recent.contests` (read from `config.current_setup` when
  recording). `push_front` moves a recorded entry to the top and drops entries whose directory
  is gone. `open_problem(i)`/`open_contest(i)` open any of them, 1 by default.
  - **Pinned** problems (`pinned`, `:Tuna pin` through `commands.toggle_pin`, which pins a
    helper's solution and refuses a buffer that is not a runnable solution on disk, and the
    scratch, pointing at `:Tuna download sync`) are
    kept in the same file, most recently pinned first, with **no cap**: a pin is put aside
    on purpose, and the menu scrolls a long list, so there is no `recent` option for it.
    One whose solution is gone is dropped by `snapshot` (`prune_pinned`), and `is_pinned`
    answers false for it meanwhile, so deleting a problem by any means unpins it;
    `clean` also unpins what it deletes. `open_pinned(i)` opens one the way
    `open_problem` does (`open_remembered`).
  - `plugin/tuna.lua`'s `BufEnter` hands a file buffer to `track`, which records it only when
    it looks like a problem (runnable, not a support file, with testcases beside it or a
    problem in its sidecar); its `VimLeavePre` flushes only a session that loaded `recent`.
  - Nothing under `recent.ignored_directories` is ever recorded (`ignored`, checked in
    `record_problem` and `record_contest`, which every way in goes through, and first in
    `track`), so a snippet library can be tested with tuna. What was remembered there before is
    forgotten wherever the history is read (`forget_ignored`, in `snapshot`, `open_problem` and
    `open_contest`), or adding the option would leave it offered. It is a list of paths rather
    than a rule about `library.path`, because a library may hold real solutions (unguarded
    files are offered whole). Pinning is not affected.
  - Recording a problem inside a remembered contest moves that contest to the top with the
    problem as its `problem`, even when the problem was already on top. A contest is
    otherwise recorded by downloads (`:Tuna new` included), or inferred (`infer_contest`) when
    another problem's sidecar task, by `sidecar.identity`, agrees on its contest
    (`judges.contest_key`): in its own folder, which then holds the contest's problems as
    files, else in a sibling folder. Both store the `judge` and contest
    `judges.parse` gives, which is how the menu names a contest. `contest_of(file)` is the same
    lookup, remembered then inferred.
  - `change_dir` honours `cd_command` (`cd`/`tcd`/`lcd`/`false`). `snapshot()` returns the
    loaded state for the menu. `contest_problems` lists a contest's solutions in both
    layouts (plain files in the contest directory, and one per problem directory, picked
    like the file given), for stepping between them. `contest_versions` holds every solution
    of each problem instead, for counting: a problem directory's, and in the contest
    directory the files whose sidecar task names one problem.
- **`navigate.lua`**: the next or previous problem of the file's contest (`recent.contest_of`:
  remembered, else inferred), in `recent.contest_problems`' order, which holds both layouts;
  with no contest known, or the file not among its problems, the next or previous sibling
  directory in name order. A folder of plain files is a contest only when remembered or when its
  sidecar names two of the contest's problems: by its files alone it cannot be told from one
  problem's attempts. Within one folder Neovim's directory does not move, since an `lcd`
  to it would give the window a directory of its own. `solution_in` prefers the same file name,
  then the same extension, then any runnable file that is not a support file
  (`tools.is_support`). The ends of a contest warn instead of wrapping.
  The cursor is placed by the config of the problem opened (its folder's `.tuna.lua`), not of
  the one left.
  Neovim's directory comes along (`recent.change_dir`, with the new problem's `cd_command`) only
  when it was the problem left or a folder inside it (`working_in`, by real path): working in a
  problem, `:e` and a file finder would point at the one left, while a contest's folder, where
  `:Tuna go contest` puts you, is kept. `recent` is required lazily, as it requires
  `navigate`.
  - `:Tuna next scaffold` (`step_scaffold`) goes round the problem's own files instead:
    `tools.sources_in`, its solutions and helpers in name order, wrapping, since a handful
    of files is a ring to go round rather than a line with ends. From a file outside it (a
    header, a testcase) the step starts where that file would sort.
- **`search.lua`**: `:Tuna find`, a `widgets.menu` with a `search` titled `find`, two `lists`
  (problems over contests: a name alone does not say which a row is) and two panes `beside`,
  sized as the runner UI: a `fit` one with a problem's files, each followed by its tags (a
  contest's problems, each with theirs), titled by its contest, over the source picking it opens.
  The tags the search matches are drawn as text and the rest dimmed (`highlights`), so the
  preview is asked again as the query changes (a pane whose content is unchanged is left
  scrolled where it was), and `content(idx, 1)` answers the files alone,
  which `fit` asks of every row; sources are read once per picker. `root_of` takes the fixed start of `downloaded_problems_path` and
  `downloaded_contests_directory`, up to the first modifier other than `$(HOME)` and `$(CWD)`,
  so where it looks takes no option and leaves out what sits beside them (a snippet folder).
  `walk` finds the
  sidecars on a thread of libuv's pool (`uv.new_work`), one blocking pass handing back its
  data as mpack, bounded by `search.max_entries`, not following symlinks: a callback per
  directory on the main loop costs twice as long, the slowest part of opening the picker. The
  thread's function sees nothing of `search.lua`, so it requires and calls nothing of tuna's.
  The walk starts first and the picker opens while it runs, empty, the rows arriving through
  `widgets.menu_items`: opened after the walk, a frame with nothing on it goes by when it
  replaces the board, and what is typed meanwhile lands on the buffer underneath.
  Nothing is cached: a walk is cheap and an index could go stale. What the walk has to say
  (nothing found, a walk cut short) comes after the rows reach the picker: none close it, and
  a picker it closed waits on `widgets.after_insert`, while one left open, or already
  dismissed, says it at once.
  - **Sidecars are the source, not paths.** A `task` entry says a file is a solution and gives
    its name and contest whatever the folders are called, where a path means something only under
    a template that happens to spell them out. So a file with no `task` (never downloaded or
    submitted) is not listed, and a sidecar holding only `results` has no name to list it by.
  - A problem is what a folder's `task` entries name, **one row** however many attempts it has
    (one `url`, else one `name`), listed while one of its files is there: a solution the walk saw
    beside the sidecar (`task` outlives its file), or a file tagged (an untagged helper alone
    lists nothing). In a folder of one problem, a solution with no `task` is an attempt at it,
    as `sidecar.task` reads it: a `main2.cpp` scaffolded beside a download has none, since
    `scaffold` forgets what its name held. Its files are its solutions, then the folder's
    helpers (sources by `run_command`, so no build or testcase) and tagged headers
    (`tools.is_support`), which serve each solution beside them, and its tags are theirs, so
    a folder of several problems gives each one its generator, and never another problem's
    untasked solution. Its name and contest are the
    first of its attempts naming them, in file order, as a submit records a task with neither.
    Picking it opens the solution worked on last, else the first `tool_names.solution` name,
    else the first, and with no solution left the tagged helper. The row is the problem's name
    alone: the contest is the files pane's title. `tag_lines = 0` turns tags off as
    `tags = false` does, the ones stored included. A contest is a `judges.contest_key` naming
    two problems (`sidecar.identity`), in the folder holding them (`contest_dir`) and not
    listed when they are scattered. Rows are
    recent first (`recent`'s lists), then by path. `rank` is `matchfuzzy` over
    `name group tags`, the whole group, so typing a judge still finds a row whose
    `judges.label` left it out, then lifts a row by the typed words that **start a word** of
    its name, its group or one of its tags: a word found anywhere in a tag let the `a` of
    `2263 a` lift every tag holding an a over the problem named A. More words lifting come
    first, then more of them by the row's own name (a contest's is its group), then fewer
    words of that name left untyped: lifted by tags alone, the problem tagged `segment tree`
    would come before the one named `Tree Heist` for `tree heist`, and the matcher, which
    charges for every character after the match, puts `B. Cut by GCD` over `D. GCD`, whose
    tags make its text longer.
  - **A problem is found by its files** (`named`: each one's name, its name without the
    extension, its role, `solution` for a solution): a word naming one is taken out of what
    that row fuzzy-matches and lifts it as a tag does. Only a whole word names a file: file
    names in the fuzzy text, or a prefix, would answer letters typed for a name on every row
    (each has a `main.cpp`, and `b` starts every `brute.cpp`). Rows are grouped by the words
    left to them, one `matchfuzzy` per group, and ordered by lifts, then the name's two
    tie-breaks above, then fewer words left, then match order. Nearly every row is in the whole query's group,
    so a keystroke costs what it did before files counted: a row allocates nothing unless a
    word names a file of it, and names, groups and tags are checked only on the rows matched.
  - **`catalogue` asks what a file is once per name** (`kind_of`), for the whole walk: every
    name in every folder is classified (helper, header, source), folders repeat the same few
    names, and the answer goes through Vimscript and, for a build with no extension, an
    uncached `vim.filetype.match`: asked per file, it costs over a second for 3000 problems.
    `recent.ignored` is asked per folder, not per file, for the same reason (it normalizes
    every ignored directory on each call).
  - **Tags are read from the sidecar** (its `tags` section, see `lua/tuna/problem/CLAUDE.md`),
    not the sources: the walk reads sidecars only, and a source per problem would be a read
    for every solution.
  - It shows no verdicts: it is for reaching a known problem, nothing typed can match one, and
    checking one hashes every solution. Not a search of the recent lists either: they hold a
    handful of rows already on screen.
- **`library.lua`**: `parse` matches `library.marker` as written (`vim.pesc`), since one
  holding a pattern character (`MY-LIB`) would otherwise guard nothing. Snippets are regions
  between `library.marker` guard comments in plain
  source files; files without guards are offered whole. Only files with the current buffer's
  extension are shown (a buffer with none, the empty one Neovim starts in, has no language to
  insert into: the picker opens titled read only, `choose` picking nothing, over every language
  the config compiles or runs, which keeps out the testcases a library holds; each entry
  carries its `filetype`, which colours the code pane), dotfiles and dot-directories left out
  at every depth, and `library.path` goes through `expand_home`/`normalize_path`. Snippets are
  inserted below the cursor, dedented and indented as a line typed there would be, by the
  buffer's own rules (`indentexpr`, else `cindent`, else `lisp`, else the line above's),
  measured once the snippet is in place, since a C rule reads the line it indents, with the
  cursor on it, as `indentexpr` expects. Not the cursor line's indentation: a block's opening
  line, or a blank one inside it, has none. A
  snippet's **notes** are the lines right under its start guard that begin with the guard's
  own comment leader (what precedes the marker on its line), up to the first that does not, so
  a blank line ends them in any language; from the line starting `Complexity:`
  to their end they are its complexity, so a complexity a formatter wrapped stays whole. They
  are kept out of `lines`, never inserted, and `first` is the code's first line. Any other line
  inside a guard holding the marker is a **directive**, neither notes nor code, wherever it
  stands; outside every guard it is passed over with the rest of the file. Directives are
  how a tool reads the library (a script printing it reads `no pdf`), so tuna passes
  over the words it does not know and warns about none. tuna reads `needs <name>`, one name
  per line (names hold commas), shown at the end of the notes pane and searched with the notes,
  and a name no entry has, in any case, is warned about as the picker opens (`catalogue`). It
  is shown, never inserted: what a snippet needs sits elsewhere (outside `solve()`), so the
  cursor is the wrong place for it. `:Tuna lib` is
  one picker, a `widgets.menu` with a `search` and its panes `beside` (`open`): the `catalogue`
  is read once when it opens, so an unclosed guard warns once, and `rank` orders a search:
  `matchfuzzy` over the name (case-insensitive for a lowercase query, words in any order),
  then the entries whose whitespace-free, lowercased notes contain the whitespace-free query,
  then those whose body does, then `matchfuzzy` over the file for the entries left. Files come
  last because a path matches nearly anything fuzzily (a folder's initials). Fuzzy matching
  stops at names and files, because nearly anything typed is scattered somewhere in a body. With nothing typed,
  snippets come before Markdown notes, so the picker opens on a code pane, coloured at once,
  rather than a note's, which shows plain while a language's treesitter queries compile. The
  list holds names alone, so it stays narrow beside the panes; the code pane's title names the
  file. Entries of one exact name carry a `version`,
  in file then line order (`catalogue`), shown as a dimmed `(n)` through `menu`'s `tags`: numbered
  over the whole library, not the rows shown, so `(2)` stays `(2)` while a search narrows the
  list. Beside it, Notes, Complexity and the code: the
  complexity has a pane of its own, without its label, because at the end of the notes it would
  move from entry to entry and long notes would push it out of view. Notes and Complexity are
  `fit` panes, as tall as the longest of theirs in the library, so they do not jump between
  entries. The picker's size is `library.width`/`height`, options of its own, since `popup_ui`
  names the runner UI, and the runner UI's share while unset (read in `preview_opts`, so a
  `popup_ui` set by the user carries over). Don't add a
  file-then-snippet route or a telescope picker beside it: the search covers a file (its name
  finds its snippets), and telescope's preview cannot be entered to read the code. Arguments
  after `:Tuna lib` are ignored, so a mapping written with `snippet` or `search` still opens it.
  - **Notes** are the Markdown files of the library (`parse_notes`), read for every buffer
    whatever its extension (and never as source, a `.md` buffer included), for what needs no
    program around it. A note starts at each `##` heading and runs to the next `#` or `##`; a
    `#` is a title, passed over. The level is fixed rather than read from the file's shape (the
    shallowest level holding two, a title told apart by what it holds): such a rule is hard to
    remember, and a note is renamed as its file grows from one note to two. A file with no `##`
    is one note, named by its first `#`, else after its file, a name leaving out its heading's backticks (`log2` names it log2,
    which is what is typed, searched and named by `needs`). A `#` inside a code block is code
    (`blocks_of` finds the fences first), and directives sit in HTML comments, a trailing `-->`
    cut. A note whose every block names
    another language is left out (`speaks`: the fence's word as the buffer's extension or
    filetype, or as an extension of that filetype, `cc`); a block naming none, or a note of
    prose, is for every language. Its prose is searched as notes are, its blocks as code.
    It shows in a pane of its own, `alone` over the notes, complexity and code (see
    `lua/tuna/ui/CLAUDE.md`), Markdown and wrapped for the picker's life, `needs` closing it.
    What `<CR>` inserts is `pick`, the menu's `choose`: in the note's pane the block under the
    cursor (fences included), from the search or the list a note's only block, and otherwise
    nothing, the picker left open with the cursor where it was: consistency over a guess. A
    block is inserted whatever language it names, since pressing `<CR>` on it is the choice;
    inserting every block of a note is not offered, as a note's blocks are often alternatives
    (the wrong way and the right one). The sources and the notes are found in one walk
    (`files` takes several extensions).
