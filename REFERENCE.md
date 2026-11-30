# Commands

Every command is a subcommand of `:Tuna` with tab-completion, and a lowercase `:tuna` works too.

<table>
<tr>
  <td><a href="#menu"><code>:Tuna</code> / <code>:Tuna menu</code></a></td>
  <td>the menu</td>
</tr>
<tr>
  <td><a href="#run"><code>:Tuna run [auto|normal|all|stress|interactive] [n…]</code></a></td>
  <td>run, a mode keyword forces that mode and <code>auto</code> lets tuna figure out the mode by itself</td>
</tr>
<tr>
  <td><a href="#show_ui"><code>:Tuna show_ui</code></a></td>
  <td>open the runner UI</td>
</tr>
<tr>
  <td><a href="#testcase"><code>:Tuna testcase [add|edit|delete|generate] [n]</code></a></td>
  <td>manage testcases</td>
</tr>
<tr>
  <td><a href="#testcase-split"><code>:Tuna testcase split [n] [marker]</code></a></td>
  <td>lift the testcases inside marker lines into testcases of their own</td>
</tr>
<tr>
  <td><a href="#convert"><code>:Tuna convert &lt;files|single_file|directory&gt;</code></a></td>
  <td>rewrite the testcases into another layout</td>
</tr>
<tr>
  <td><a href="#compare"><code>:Tuna compare [exact|squish|float [tol]|name]</code></a></td>
  <td>set the comparison for this problem</td>
</tr>
<tr>
  <td><a href="#checker"><code>:Tuna checker [auto|off]</code></a></td>
  <td>judge with a custom checker or with the default one</td>
</tr>
<tr>
  <td><a href="#download"><code>:Tuna download &lt;testcases|problem|contest|sync|persistently|status|stop&gt;</code></a></td>
  <td>download from Competitive Companion</td>
</tr>
<tr>
  <td><a href="#new"><code>:Tuna new &lt;problem|contest&gt;</code></a></td>
  <td>make a problem or contest by hand, for a judge Competitive Companion can't read</td>
</tr>
<tr>
  <td><a href="#scaffold"><code>:Tuna scaffold &lt;solution|checker|generator|bruteforce|interactor&gt; [ext]</code></a></td>
  <td>drop in a starter file</td>
</tr>
<tr>
  <td><a href="#submit"><code>:Tuna submit [clear]</code></a></td>
  <td>submit or cancel a running submit and dismiss the verdict</td>
</tr>
<tr>
  <td><a href="#verdict"><code>:Tuna verdict [accepted|rejected|partial|clear]</code></a></td>
  <td>record the judge's verdict yourself, for a judge whose verdict never reaches tuna</td>
</tr>
<tr>
  <td><a href="#next-and-prev"><code>:Tuna next [problem|scaffold]</code> / <code>:Tuna prev [problem|scaffold]</code></a></td>
  <td>go to the problem either side of this one in a contest, or to this problem's next source file</td>
</tr>
<tr>
  <td><a href="#go"><code>:Tuna go [problem|contest|judge]</code></a></td>
  <td>go back to what you were working on, or open this problem on its judge</td>
</tr>
<tr>
  <td><a href="#find"><code>:Tuna find</code></a></td>
  <td>find any problem or contest by name</td>
</tr>
<tr>
  <td><a href="#pin"><code>:Tuna pin</code></a></td>
  <td>pin this problem to solve later, or unpin it</td>
</tr>
<tr>
  <td><a href="#scratch"><code>:Tuna scratch</code></a></td>
  <td>drop in a scratch file to solve a contest's first problem before syncing</td>
</tr>
<tr>
  <td><a href="#lib"><code>:Tuna lib</code></a></td>
  <td>insert code from your algorithms library</td>
</tr>
<tr>
  <td><a href="#clean"><code>:Tuna clean</code></a></td>
  <td>remove files created and never used</td>
</tr>
<tr>
  <td><a href="#checkhealth"><code>:checkhealth tuna</code></a></td>
  <td>check Neovim version, compilers on <code>PATH</code>, the listener port, your submit setup, and optional integrations</td>
</tr>
</table>

## menu

`:Tuna`, or `:Tuna menu`, opens the menu.
On the left are recent contests, recent problems and pinned problems.
On the right is what tuna can do from the file you are on.
`<CR>` acts on the list you are in, `<C-hjkl>` (by default) move between the lists, and `/` runs [`:Tuna find`](#find).

## run

```
:Tuna run [auto|normal|all|stress|interactive] [n…]
```

Compiles the solution, runs the testcases in parallel (as many at once as you have cores, by default) and opens the runner UI.

> In C and C++ the build is skipped when nothing it uses has changed since the last build in this session: the solution, the compile command, and the headers it includes that tuna can find (beside the solution or in the compile command's `-I` directories).
> Any other compiled language is built on every run, because its solution may be made from files tuna can't see, such as a Rust module or a Java class in a separate file.

Without a mode keyword tuna picks the mode itself: `interactive` when an interactor sits beside the solution, `stress` when a generator and a bruteforce do, `normal` otherwise.
A keyword forces that mode for the problem, and it is remembered across restarts until `auto` hands the choice back to tuna.

- `normal` runs the testcases.
- `all` runs every solution in the folder against every testcase.
- `stress` hunts for an input where your solution and the bruteforce disagree, and saves it as a testcase.
  A number after it is how many inputs to try: `:Tuna run stress 500`.
  Each run tries new inputs, and the runner UI shows the seed of the input being tried.
  Asked for with no bruteforce, it offers to search without one: it keeps an input your solution crashes on, runs out of time on or exits with an error on, with no answer, and turns back into a stress run once a bruteforce is there.
- `interactive` lets your solution talk to something over stdin and stdout.
  A word after it picks the other side: `live` (you type), `feed` (the testcase input, a line at a time) or `interactor` (an interactor program).
  `live` plays no testcase, so it holds one session, and `n` on the runner UI starts another beside it with the same build.

In normal, interactive and run-all modes, trailing numbers run only those testcases: `:Tuna run 2 3`, `:Tuna run all 2 3`.
A problem that runs as stress takes no testcase numbers because a number after `:Tuna run stress` counts how many inputs to try.

## show_ui

Opens the runner UI in the mode the problem is set to.

## testcase

```
:Tuna testcase [add|edit|delete|generate] [n]
```

- `add` opens the testcase editor on a new testcase.
- `edit` opens it on testcase `n`.
  Bare `:Tuna testcase` and `:Tuna testcase n` do the same.
- `delete` removes testcase `n`, after asking.
- `generate` writes a testcase from your generator, the same one that stress uses.
  It has an input and no answer, so it reads `done` unless your solution crashes, runs out of time or a checker judges it.
  On the runner UI, `t` does the same.

Without a number, `edit` and `delete` act on the only testcase when there is one, and ask which when there are several.
The editor shows the input and the expected output side by side: `:w` saves, `:wq` saves and closes, and `q` closes, asking first about an edit not saved.

## testcase split

```
:Tuna testcase split [n] [marker]
```

Breaks one testcase into several.
Mark the cases inside it with a line of the `testcases_split_markers` character (`-`, by default) or the marker you type, in the input and the expected output alike.
Markers come in pairs: one opens a case, the next closes it, and what a pair brackets becomes a testcase of its own.
Everything outside every pair stays in the testcase you split.

It refuses, leaving the testcase untouched, when a pair is left open, when a pair brackets nothing, when the expected output brackets a different number of cases, or when a non-empty expected output has no markers at all.
If the input starts with a case count, tuna then offers to fix it.

## convert

```
:Tuna convert <files|single_file|directory>
```

Rewrites the problem's testcases from one storage layout into another.
The layout they are in now is detected for you, and its files are removed once the testcases are rewritten.

The storage backends, chosen with `testcases_storage`:

|                   | layout                                                             |
| ----------------- | ------------------------------------------------------------------ |
| `files` (default) | `main_input0.txt` / `main_output0.txt` beside the source           |
| `single_file`     | every testcase in one msgpack file, `main.testcases`               |
| `directory`       | one sub-directory per testcase, `tests/0/input.txt` + `output.txt` |

## compare

```
:Tuna compare [exact|squish|float [tol]|name]
```

Sets how the output is compared with the expected output, for this problem only.
It is remembered across restarts.

- `exact` compares character for character.
- `squish` ignores how the output is spaced: runs of whitespace and line breaks count as one space, and leading and trailing whitespace is dropped.
- `float` compares token by token, accepting numbers within an absolute or relative error of `tol` (`1e-6` when not given), as judges do.
- `name` is a method of your own, defined under that name in `compare_methods`.

Without an argument it changes nothing and says which method is in use.

## checker

```
:Tuna checker [auto|off]
```

- `auto`, the default, judges with the problem's checker when there is one: a `checker.*` file beside the solution, or the `checker` option in a `.tuna.lua` above the solution.
  It runs as `checker <input> <output> <answer>`, testlib's order, and exit code 0 means correct.
  If a checker isn't set, it falls back to the [compare](#compare) option.
- `off` ignores the checker and compares the outputs with the compare option.

The choice is remembered for the problem.
Without an argument it changes nothing and says which of the two is set, and which checker is found.

## download

```
:Tuna download <testcases|problem|contest|sync|persistently|status|stop>
```

Opens a listener for [Competitive Companion](https://github.com/jmerle/competitive-companion).
Press the green plus in your browser and tuna does the rest.

- `problem` writes a solution file from your template and its testcases.
- `contest` does the same for every problem of a contest, each in its own place.
- `testcases` adds only the testcases, to the solution you are in.
- `sync` downloads a problem when you press the plus on a problem's page and a contest when you press it on a contest's page, and folds your [`:Tuna scratch`](#scratch) file into the first problem it writes.
- `persistently` keeps the listener open for the whole session.
- `status` says whether the listener is open, and `stop` closes it.

Where everything lands is set by `downloaded_problems_path` and `downloaded_contests_directory`.
A problem that already exists is asked about before it's overwritten, and a contest offers to keep the problems already there and write only the missing ones.

## new

```
:Tuna new <problem|contest>
```

Makes by hand what a download would write, for a judge Competitive Companion can't read.
`problem` asks for the problem's name and its judge.
`contest` asks for the judge, the contest's name and its problems (you can give a range of letters or numbers, such as `A-L` or `1-12`, or names split by commas, such as `C. Two Boxes, D. GCD`).
Each problem is written where a download would put it, [`:Tuna go contest`](#go), [`:Tuna next`](#next-and-prev) and [`:Tuna find`](#find) all reach it.

To add a problem to a contest later, run `:Tuna new contest` again, naming that problem alone.
As always, tuna asks before overwriting.

## scaffold

```
:Tuna scaffold <solution|checker|generator|bruteforce|interactor> [ext]
```

Drops a starter beside the solution and opens it.
A helper program is named so that a run finds it, in the language `ext` names, else in `scaffold.language`, else in your solution's.
A solution is named by you, but tuna offers the next free name (`main2.cpp` beside `main.cpp`), in the language `ext` names, else, if the folder already has a solution, in that solution's language, else in `downloaded_files_extension`.
Every starter, a downloaded solution included, comes from the first file `scaffold.templates` names that exists, else from tuna's own `cpp` and `py` starters, so replacing a starter or adding a language is done by dropping a file at one of the `scaffold.templates` paths.
The modifiers in a template are filled in, and without a problem to fill them from (no download, no `.tuna.json` beside it) the header lines with a problem's modifier are left out.

## submit

```
:Tuna submit [clear]
```

Hands the solution to the submit tool you configured, reads its output as it runs, and puts the judge's verdict in your statusline.
`clear` dismisses the verdict, and cancels a submission still being watched.
Setting it up is described in the [Submitting](#submitting) guide below.

## verdict

```
:Tuna verdict [accepted|rejected|partial|clear]
```

Records the judge's verdict on the solution, for a judge whose verdict never reaches tuna: one you submit to by hand, or one set up with the `browser` provider.
`clear` forgets the verdict recorded for the solution, whoever recorded it.
Without an argument it changes nothing and says which verdict the solution has.

## next and prev

```
:Tuna next [problem|scaffold]
:Tuna prev [problem|scaffold]
```

`:Tuna next problem` and `:Tuna prev problem` open the problem either side of this one in its contest, preferring the file name you are leaving (`A/main.cpp` to `B/main.cpp`).
If Neovim's directory is the problem you are leaving, or a folder inside it, it moves to the new problem with you.
From the contest's folder, or anywhere else, it stays.
At either end of the contest they say so rather than wrapping around.

`:Tuna next scaffold` and `:Tuna prev scaffold` go round the source files of the problem you are on instead, in name order, wrapping around.

Bare `:Tuna next` and `:Tuna prev` mean the problem.

## go

```
:Tuna go [problem|contest|judge]
```

`:Tuna go problem` and `:Tuna go contest` go back to the problem, or the contest, you were last working on, across restarts, and move Neovim's directory there with you.
Bare `:Tuna go` means the problem.

`:Tuna go judge` opens the problem you are on in your browser.

## find

```
:Tuna find
```

Finds any problem or contest by name and takes you there, with a preview of each solution.
It looks under `downloaded_problems_path` and `downloaded_contests_directory`, and lists what tuna knows the name of, so a problem you downloaded, made with [`:Tuna new`](#new) or submitted.

A problem is also found by its tags, written in a comment among the first lines of any of its files:

```cpp
// tags: binary search, greedy
```

And by its files: a word that is a file's whole name (`main2.cpp`), its name without the extension (`main2`, `gen`) or what it is (`generator`, `bruteforce`, `checker`, `interactor`, `solution`) finds the problems that have one.

## pin

`:Tuna pin` puts the problem you are on aside to solve later, and running it again undoes the pin.
Pinned problems wait in the [menu](#menu), most recently pinned first.
A pin stays until you unpin it or delete the solution.

## scratch

`:Tuna scratch` opens a scratch solution for when downloading a contest's first problem is slow, asking which of your templates to start from.
If a scratch already exists tuna asks whether to resume it or restart.
[`:Tuna download sync`](#download) then folds what you wrote into the first problem it downloads.

## lib

```
:Tuna lib
```

Copies a piece of your own library into the file you are writing.
The library is plain source files under `library.path`, with the parts worth copying marked in place, and notes about them right under the opening mark:

```cpp
// TUNALIB: binary exp start
// b to the power e, modulo m
// Complexity: O(log e)
long long bexp(long long b, long long e, long long m) { ... }
// TUNALIB: binary exp end
```

It lists every snippet in files with the current file's extension.
If a file has no marked snippet, it is offered whole.
Snippets of the same name are told apart by a dimmed number.
A snippet's notes are the comment lines right under its opening mark, up to the first blank or code line.
From a line starting with `Complexity:` to their end, they are treated as the snippet's complexity.
Any other line inside a snippet holding the mark is a directive.
`// TUNALIB: needs <name>` names another snippet this one uses, one per line, and is shown after the notes.
tuna passes over the directives it does not know, so a tool of your own reading the library can have its own.
Typing narrows the list: name and file name matches show up first, then the snippets whose notes are matched, and then those whose code is.
Beside the list are the snippet's notes, its complexity and its code, each in a pane of its own.
While you type in the search box, `<Down>` and `<Up>` move the highlight through the list, `<CR>` inserts the highlighted snippet, and the pane keys (`switch_window_keys`) move between the list and the panes beside it.
Only the code is inserted, re-indented to where the cursor is.

Markdown files under `library.path` hold notes, offered whatever the current file's extension, unless every code block of a note names another language.
A note starts at each heading of the shallowest level holding two or more, so a `#` title over `##` notes is passed over, and runs to the next heading of that level or a shallower one.
A file whose every level holds one heading is one note, and a file with no heading is one note named after the file.
Its directives are written in an HTML comment, `<!-- TUNALIB: needs dsu -->`.
`<CR>` in the note's pane inserts the code block under the cursor.
From the search box or the list, `<CR>` inserts a note's code block if it contains only one, and does nothing for a note with none or several.

Since only the marked parts are copied, a library file can be a whole program whose `main` exercises its snippets, tested with [`:Tuna run`](#run) against testcases like any problem.
A `.tuna.lua` in the library folder can keep every file's testcases in one shared folder, with `testcases_directory = "tests"`, and listing the library in `recent.ignored_directories` keeps its files out of your recent problems.

## clean

`:Tuna clean` removes files you created and never used, such as unchanged template solutions and scaffolds, and then the directories they leave empty.
It also offers the binaries of sources you deleted manually, while deleting a source through the command automatically deletes its binary.
You choose where to look, how deep, and how close to its template a file must still be.
Every deletion is confirmed one at a time, with the file in front of you.

## checkhealth

`:checkhealth tuna` reports what tuna can see: your Neovim version, whether each configured compiler and interpreter is on `PATH`, the Competitive Companion port, your submit setup and the optional plugins.

# Configuration

## Where settings come from

Settings come from three layers, each overriding the one before:

1. the defaults;
2. what you pass to `setup()`, if you call it;
3. a `.tuna.lua` anywhere above the file you are editing, returning a table.
   This way a contest folder can set a different time limit, template or testcase layout for everything under it without touching your config.
   It is read again whenever its text changes, so a saved edit applies to the next run, with no restart.

Every option, with its default and what it does, is commented in [`lua/tuna/config.lua`](lua/tuna/config.lua).
The sections below cover some details.

## Modifiers

Modifiers are the `$(...)` placeholders that appear in commands, file formats, paths and templates.
There are two sets, and which one applies depends on whether a downloaded problem is involved.

File modifiers: available anywhere a path or command is evaluated.

<table>
<tr>
  <td><code>$(FNAME)</code></td>
  <td><code>main.cpp</code></td>
</tr>
<tr>
  <td><code>$(FNOEXT)</code></td>
  <td><code>main</code></td>
</tr>
<tr>
  <td><code>$(FEXT)</code></td>
  <td><code>cpp</code></td>
</tr>
<tr>
  <td><code>$(FABSPATH)</code></td>
  <td><code>/home/you/cp/A/main.cpp</code></td>
</tr>
<tr>
  <td><code>$(ABSDIR)</code></td>
  <td><code>/home/you/cp/A</code></td>
</tr>
<tr>
  <td><code>$(DIRNAME)</code></td>
  <td><code>A</code>, the name of the directory, which for a downloaded problem is the problem's name</td>
</tr>
<tr>
  <td><code>$(HOME)</code>, <code>$(CWD)</code></td>
  <td>your home and current directories</td>
</tr>
<tr>
  <td><code>$(TCNUM)</code></td>
  <td>the testcase number (testcase file formats only)</td>
</tr>
<tr>
  <td><code>$(ROLE)</code></td>
  <td>the role a template is for, <code>solution</code>, <code>checker</code>, <code>generator</code>, <code>bruteforce</code> or <code>interactor</code> (<code>scaffold.templates</code> only)</td>
</tr>
<tr>
  <td><code>$()</code></td>
  <td>a literal <code>$</code></td>
</tr>
</table>

Download modifiers: additionally available in `downloaded_*` paths and in templates, because they only exist for a downloaded problem.

<table>
<tr>
  <td><code>$(PROBLEM)</code></td>
  <td>the problem's name</td>
</tr>
<tr>
  <td><code>$(JUDGE)</code>, <code>$(CONTEST)</code></td>
  <td>problem's judge and contest, as parsed from what the extension sent (see <code>judge_parsers</code>)</td>
</tr>
<tr>
  <td><code>$(GROUP)</code></td>
  <td>the judge and contest, e.g. <code>Codeforces - Codeforces Round 1000 (Div. 2)</code>, which <code>$(JUDGE)</code> and <code>$(CONTEST)</code> are parsed from</td>
</tr>
<tr>
  <td><code>$(URL)</code></td>
  <td>the problem's address</td>
</tr>
<tr>
  <td><code>$(TIMELIM)</code>, <code>$(MEMLIM)</code></td>
  <td>the judge's limits, in ms and MB</td>
</tr>
<tr>
  <td><code>$(JAVA_MAIN_CLASS)</code>, <code>$(JAVA_TASK_CLASS)</code></td>
  <td>for Java solution templates</td>
</tr>
<tr>
  <td><code>$(DATE)</code></td>
  <td>now, formatted with <code>date_format</code></td>
</tr>
</table>

Characters that cannot appear in a filename are replaced with `_` in every modifier that becomes part of a path.
A leading `~` is expanded in every option that holds a path.

## Keymaps

Nothing is mapped unless you ask.
The preset maps some useful actions under one prefix:

```lua
keymaps = {
    preset = "<leader>t",
},
```

| Where         | Key                                         | Action                              |
| ------------- | ------------------------------------------- | ----------------------------------- |
| In a solution | `<leader>tr`                                | run                                 |
|               | `<leader>tu`                                | show the runner UI                  |
|               | `<leader>ts`                                | submit                              |
|               | `<leader>tn`, `<leader>tp`                  | next, previous problem              |
|               | `<leader>tb`                                | pin                                 |
|               | `<leader>tl`                                | library                             |
|               | `<leader>tdt`                               | download testcases                  |
|               | `<leader>tgj`                               | open the problem on its judge       |
| Everywhere    | `<leader>tm`                                | menu                                |
|               | `<leader>tw`                                | scratch                             |
|               | `<leader>tdp`, `<leader>tdc`, `<leader>tds` | download a problem, a contest, sync |
|               | `<leader>tgp`, `<leader>tgc`                | back to the last problem, contest   |
|               | `<leader>tf`                                | find any problem or contest         |

The preset groups keys by subject: `d` for downloads and `g` for "go to".
A key inside a group has a short label that leaves out the group's word (`<leader>tdp` is `problem`), so if you use which-key, name the groups in your config:

```lua
require("which-key").add({
    { "<leader>t", group = "tuna" },
    { "<leader>td", group = "download" },
    { "<leader>tg", group = "go to" },
})
```

Your own keys layer over the preset rather than replacing it, so one can be moved, or dropped by mapping its action to `false`, without giving up the rest:

```lua
keymaps = {
    preset = "<leader>t",
    mappings = { run = "<leader><leader>", pin = false },
},
```

`mappings` are buffer-local, set for the solution filetypes in `keymaps.filetypes`, and `global` are set once and always there.
The runner UI's panes get the `mappings` too, acting on the solution they show, except `library` and any key the runner UI uses itself.

Every action can be mapped this way. An action is a name for a `:Tuna` command with its arguments fixed. Actions are defined in `M.actions` in [`lua/tuna/keymaps.lua`](lua/tuna/keymaps.lua): `menu`, `run`, `run_all`, `run_stress`, `run_interactive`, `show_ui`, `add_testcase`, `edit_testcase`, `delete_testcase`, `generate_testcase`, `submit`, `submit_clear`, `download_testcases`, `download_problem`, `download_contest`, `download_sync`, `new_problem`, `new_contest`, `clean`, `pin`, `next_problem`, `prev_problem`, `next_scaffold`, `prev_scaffold`, `go_problem`, `go_contest`, `go_judge`, `find`, `scratch` and `library`.

## Highlights

tuna colours its windows with these highlight groups:

- `TunaCorrect`, `TunaWrong`, `TunaWarning`, `TunaRunning` and `TunaDone`: the verdicts.
- `TunaEditable`: the border of the panes you can type into.
- `TunaMenuTitle`: the letters of the menu's banner.
- `TunaDiffText`, `TunaDiffAdd` and `TunaDiffDelete`: the diff view.
- `TunaFade1` to `TunaFade6`: a name fading out under its number in the library, where it is too long for the list.

tuna's colours are only defaults: define any of these groups yourself, or in your colorscheme, and yours win.
tuna sets its defaults again after every colorscheme change, so the groups you leave alone follow your theme.

## Submitting

tuna does not talk to judges itself, so `:Tuna submit` drives whichever command-line submitter you already use.

### 1. Point it at your tool

```lua
require("tuna").setup({
    submit = {
        command = 'cf submit "$(URL)" "$(LANG)" "$(FABSPATH)"',
        languages = { cpp = "C++", python = "Python 3", java = "Java" },
    },
})
```

`command` is expanded with the file modifiers plus three of its own:

- `$(URL)`: what to submit through.
- `$(PROBLEM_URL)`: the problem's address.
- `$(LANG)`: `submit.languages[filetype]`, the name your tool uses for the language.

The two URLs exist separately because the address that identifies a problem is not always the one you submit through.
Use `$(URL)` unless your tool needs the problem page.

### 2. Make sure it knows which problem

The URL is resolved in three steps, first hit wins:

1. `submit.url` as a function `(ctx) -> string`, if you set one.
2. The header marker: a Lua pattern scanned over the first `url_scan_lines` (10, by default) lines of the file.
   The default is `"submit at:%s*(%S+)"`, which matches a header line like this one, written by hand or by a template carrying `// submit at: $(URL)`:
   ```cpp
   // submit at: https://codeforces.com/contest/2250/problem/A
   ```
3. The sidecar (`.tuna.json`) the download wrote beside the file.

So a downloaded problem is submittable with no markers at all, and a hand-made one becomes submittable the moment you paste its URL into the header.
Whichever way it resolves, the first submit records the URL in the sidecar, so a problem you set up by hand behaves like a downloaded one from then on.

A URL that still contains an unexpanded `$(...)` is rejected rather than handed to the tool, which stops `:Tuna submit` on a raw template.

### 3. Decide how the verdict comes back

By default tuna runs the tool as a background job and reads its output (`submit.watch = true`).
`submit.verdicts` is an ordered list of `{ lua_pattern, state }` rules matched against that output, most tools need no changes:

```lua
verdicts = {
    { "queued", "pending" }, { "testing", "pending" }, { "compiling", "pending" },
    { "accepted", "accepted" }, { "wrong answer", "rejected" }, { "time limit", "rejected" },
    -- …
},
```

`pending` keeps watching, while `accepted`, `rejected` and `partial` are final and stop watching.
A rule may have a third field, the text to show in place of the output it matched, for a tool that prints codes rather than words.

If your tool prints nothing tuna recognises then nothing is claimed: your statusline goes back to what it showed before, and a non-zero exit is reported as a failure with the tool's own error line and its credentials blanked out.

Two cases want the other path, `submit.watch = false`, which runs the tool in a terminal:

- your tool asks you something;
- you would rather read what the tool prints as it runs.

`open_terminal` then decides whether the terminal opens in front of you, or runs in the background for you to open when you want.

### 4. Different judges, different tools

`submit.judges.<judge>` is folded over everything above, keyed on the URL's host:

```lua
submit = {
    command = 'cf submit "$(URL)" "$(LANG)" "$(FABSPATH)"',
    judges = {
        kattis  = { command = "kattis $(FNAME)", watch = false },
        cses    = { provider = "browser" },
    },
},
```

The `browser` provider is for a judge you cannot submit to headlessly at all, because you don't have a tool for it.
It opens the submit page with the task preselected and puts your source on the system clipboard.

### 5. Read the verdict

With [lualine configured](README.md#statusline), the verdict sits in your statusline, coloured by `submit.verdict_highlight`.
It is per problem, lasts until you submit that problem again, survives a restart, and disappears the moment you edit the solution.
`:Tuna submit clear` dismisses it, and cancels a submission still being watched.
When no verdict comes back (as with the `browser` provider or if `submit.watch = false`), you can record the one the judge gave with [`:Tuna verdict`](#verdict).

If something goes wrong, `submit.log_file` records each submission's raw output and the verdict tuna parsed from it, which is useful to work out which pattern your tool needs.

### Every submit option

Every submit option lives under `submit`, and `submit.judges` overrides them per judge.
Each one, with its default and what it does, is commented in the `submit` block of [`lua/tuna/config.lua`](lua/tuna/config.lua).
