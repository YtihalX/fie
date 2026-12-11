# Modal editing across editors

How text editors structure modes, gathered on 2026-12-11 from each editor's
official documentation and source code. Every claim below links its source;
UNVERIFIED marks what a source did not confirm. Spot-checked by hand: Neovim
master `runtime/doc/vim_diff.txt` (`Q` adds a multicursor), Helix
`book/src/keymap.md` (`Ctrl-s` commits an undo checkpoint), Kakoune
`doc/pages/keys.asciidoc` (`V` enters lock view mode), and
<https://zed.dev/docs/helix>.
"Notable ideas" sections are the survey's own assessments, not project
decisions.

## Overview

Persistent modes, grammar and normal-mode cursor, condensed from the
per-editor sections below:

| Editor family | Persistent modes | Grammar | Normal-mode cursor |
|---|---|---|---|
| Vim / Neovim | normal, insert, visual (char/line/block), select, replace, virtual replace, command-line, Ex, terminal | verb → object (`dw`) | block on a character; one cursor (Neovim master adds multicursor) |
| Evil, Vis, IdeaVim, VSCodeVim, Zed (Vim mode) | Vim's set, mostly without Ex and virtual replace | verb → object | Vim's; Vis and Zed add multiple selections |
| Helix | normal, insert, select (normal with extending motions) | select → act (`wd`) | one-character selection; multiple selections |
| Kakoune | normal, insert, prompt; extending is done with Shift/Alt keys | select → act | both ends always on a character; multiple selections |
| Zed (Helix mode), Dance, Pepper | normal, insert, select (Pepper: a select flag inside normal) | select → act | Dance and Pepper default to a caret between characters |
| Meow | normal, insert, motion, keypad, beacon | select → act, with typed, expandable selections | Emacs point plus a selection object |
| Ki | normal, insert, prompt, plus selection modes (word, line, syntax node…) chosen before moving | selection mode → movement → act | selections |
| Xah Fly Keys, god-mode, Amp, Vintage | command plus insert (Amp also select and jump) | single-key commands, no grammar | Emacs or Vim |

Transient states:

| Concept | Where |
|---|---|
| Operator-pending (waiting for a motion after an operator) | Vim, Evil, Vis, IdeaVim; Zed models it as a keymap context (`vim_mode == operator`), VSCodeVim as a remapping-only pseudo-mode; absent from select-then-act editors |
| One-key prefix menus | Helix minor modes (`g` `m` `z` `Space` `C-w` `[` `]`) as nested keymap tables; Kakoune goto, view, object and combine modes, shown with autoinfo docstrings; Vim's `g` `z` `[` `]` `C-w` are command namespaces, not modes |
| Sticky prefix menus | Helix `Z`; Kakoune `V` (lock view) and `enter-user-mode -lock` |
| One normal command from insert | Vim `Ctrl-O`; Kakoune `Alt-;`; Neovim `Ctrl-\ Ctrl-O` from terminal mode |
| Counts | Vim multiplies operator and motion counts (`2d3w`); Zed keeps pre- and post-counts; Helix passes one count to the command, which decides its meaning, and `1`–`9` start a count only when unbound; Kakoune gives counts per-command meanings (`3W` vs `3w`); Meow digits expand the selection |
| Insert-mode undo | Helix and Kakoune record undo on leaving insert, with a key to commit mid-insert (Helix `Ctrl-s`, Kakoune `Ctrl-u`) |
| Mode representation | Vim's `mode()` returns about 30 flat strings (`niI`, `ntT`, `Rvc`…); IdeaVim nests modes with `returnTo`; Neovim exposes `{mode, blocking}` to UIs |

---

## Vim and Neovim: modes survey

Method: read the editors' own help files (Vim 9.2 master docs at vimhelp.org / raw `runtime/doc`; Neovim master docs). No source code was needed except where noted. Claims about absence are from searching the cited help file.

---

## Vim

### Modes

| Mode | Purpose | Enter | Leave | Source |
|---|---|---|---|---|
| **Normal** | Command dispatch; default mode | startup; `<Esc>` twice from most modes; `<C-\><C-N>` from anywhere | — | [vim-modes-intro](https://vimhelp.org/intro.txt.html#vim-modes-intro), [mode-switching](https://vimhelp.org/intro.txt.html#mode-switching) |
| **Visual (char)** | Select characters, then act | `v`, `[count]v`, `gv` (reselect) | `<Esc>`, `<C-C>`, `v` (toggle off), or any operator executes | [visual-start](https://vimhelp.org/visual.txt.html#visual-start), [v_<Esc>](https://vimhelp.org/visual.txt.html#v_%3CEsc%3E) |
| **Visual (line)** | Select lines | `V` | `<Esc>`, `V`, operator | same |
| **Visual (block)** | Rectangular selection | `CTRL-V` | `<Esc>`, `CTRL-V`, operator | same |
| **Select (char/line/block)** | Windows-like selection: printable char deletes selection and inserts | `gh` / `gH` / `g CTRL-H`; `v`/`V`/`CTRL-V` when `'selectmode'` has `cmd`; mouse when `mouse`; Shift+motion when `key`; `CTRL-G` from Visual | `<Esc>`; non-Shift motion (with `'keymodel'`); printable/<CR> → Insert; `CTRL-G` → Visual; `CTRL-O` → Visual for one command | [Select-mode](https://vimhelp.org/visual.txt.html#Select-mode) |
| **Insert** | Type text | `i I a A o O c C s S`, `gi`, `:startinsert` | `<Esc>`, `CTRL-C`, `<Insert>` → Replace | [mode-switching](https://vimhelp.org/intro.txt.html#mode-switching), [gi](https://vimhelp.org/insert.txt.html#gi) |
| **Replace** | Overwrite file characters one-for-one | `R` | `<Esc>`, `<Insert>` → Insert | [R](https://vimhelp.org/change.txt.html#R), [Replace-mode](https://vimhelp.org/insert.txt.html#Replace-mode) |
| **Virtual Replace** | Overwrite screen cells (tabs keep alignment) | `gR` | `<Esc>`, `<Insert>` → Insert | [gR](https://vimhelp.org/change.txt.html#gR), [Virtual-Replace-mode](https://vimhelp.org/insert.txt.html#Virtual-Replace-mode) |
| **Insert-Normal** | One Normal command from Insert | `CTRL-O` (`CTRL-\ CTRL-O` = same, don't move cursor) | any single command auto-returns; `<Esc>` beeps and returns to Insert (second `<Esc>` exits Insert) | [i_CTRL-O](https://vimhelp.org/insert.txt.html#i_CTRL-O), [mode-switching](https://vimhelp.org/intro.txt.html#mode-switching) |
| **Insert-Visual** | Visual selection started from Insert | `CTRL-O` then `v`/`V`/`CTRL-V` | selection ends → Insert; `CTRL-C` | [vim-modes-intro](https://vimhelp.org/intro.txt.html#vim-modes-intro) |
| **Insert-Select** | Select mode started from Insert | mouse drag / `<S-Right>` in Insert | ends → Insert; printable char replaces selection | same |
| **Operator-pending** | Waiting for a motion after an operator | `d c y ! = gq gw g~ gu gU > < zf g@` | `{motion}` completes it; `<Esc>`/`CTRL-C` cancels | [operator](https://vimhelp.org/motion.txt.html#operator), [omap-info](https://vimhelp.org/map.txt.html#omap-info) |
| **Command-line** | One line of Ex command / search / filter | `:`, `/`, `?`, `!` | `<CR>` executes; `<Esc>`/`CTRL-C` cancels; `CTRL-U`+`<BS>` | [Cmdline-mode](https://vimhelp.org/cmdline.txt.html#Cmdline-mode), [mode-switching](https://vimhelp.org/intro.txt.html#mode-switching) |
| **Ex** | Line-oriented Ex “REPL”; `Q` uses raw line editing, `gQ` full cmdline editing | `Q`, `gQ`; `-e`, or invoked as `ex` | `:vi` / `:visual` | [Q](https://vimhelp.org/intro.txt.html#Q), [gQ](https://vimhelp.org/intro.txt.html#gQ) |
| **Terminal-Job** | Keys go to the terminal job | `:terminal` | `CTRL-W N` or `<C-\><C-N>` → Terminal-Normal | [Terminal-mode](https://vimhelp.org/terminal.txt.html#Terminal-mode) |
| **Terminal-Normal** | Navigate/yank terminal buffer; **cannot edit** | from job as above | `i`/`a`/`I`/`A` → Terminal-Job | [Terminal-Normal](https://vimhelp.org/terminal.txt.html#Terminal-Normal) |

`'showmode'` strings confirm the submodes: `-- VISUAL --`, `-- SELECT --`, `-- REPLACE --`, `-- VREPLACE --`, `-- (insert) --`, `-- (insert) VISUAL --`, `-- (insert) SELECT --` ([vim-modes-intro](https://vimhelp.org/intro.txt.html#vim-modes-intro)). Note `defaults.vim` remaps `Q` to `gq`, so stock Vim often does not reach Ex mode via `Q` ([Q note](https://vimhelp.org/intro.txt.html#Q)).

### Transient / minor / pending

- **Operator-pending** is a real mode in `mode()` (`no`, plus `nov`/`noV`/`noCTRL-V` for forced motions) ([mode()](https://vimhelp.org/builtin.txt.html#mode())). Forced motion type: `dv`, `dV`, `d<C-V>` correspond to `o_v`/`o_V`/`o_CTRL-V` ([forced-motion](https://vimhelp.org/motion.txt.html#forced-motion)).
- **Count pending**: digits accumulate; `<Del>` erases the last digit; mapping `0` is disabled while a count is being typed ([`:map-modes`](https://vimhelp.org/map.txt.html#:map-modes), [count](https://vimhelp.org/intro.txt.html#count)).
- **Register pending**: `"x` prefix; `q{reg}` starts/stops macro recording; `@x` executes a register. Not modes in `mode()`.
- **Prefix menus** `g`, `z`, `[`, `]`, `CTRL-W`, `g@` are multi-key command namespaces, not modes.
- **One-shots**: `i_CTRL-O` (one Normal command), `i_CTRL-\_CTRL-O`, `v_CTRL-O` (Select → one Visual command), `<C-\><C-N>` universal escape, `t_CTRL-\_CTRL-N` in terminal. **Sticky-ish**: `gv` reopens the last Visual area; Select mode is automatically re-enabled after a mapping unless `gV` is used ([Select-mode-mapping](https://vimhelp.org/visual.txt.html#Select-mode-mapping)); Vim's `'insertmode'` starts/stays in Insert (Neovim drops it).
- **Command-line window** (`q:`, `q/`, `q?`, `CTRL-F` in cmdline) is Normal mode over command history, not a separate mode; `<CR>` executes the line ([cmdline-window](https://vimhelp.org/cmdline.txt.html#cmdline-window)).

### Grammar

**Verb–object.** `{operator}{motion}`, e.g. `d` + `w` = `dw`; doubling acts linewise (`dd`, `3dd`); text objects (`iw`, `i(`, `a"`) are usable as motions after operators ([operator](https://vimhelp.org/motion.txt.html#operator)). Operators: `c d y ~ g~ gu gU ! = gq gw g? > < zf g@` ([same](https://vimhelp.org/motion.txt.html#operator)). Custom operators: set `'operatorfunc'`, invoke `g@{motion}` ([map-operator](https://vimhelp.org/map.txt.html#:map-operator)). `omap` can define motions usable with any operator; an `omap` may start Visual mode and the operator applies to the selection ([omap-info](https://vimhelp.org/map.txt.html#omap-info)).

Visual mode is the **object–verb** alternative: select first, then a command operates on the area ([Visual-mode](https://vimhelp.org/visual.txt.html#Visual-mode)). Vim has no object-first grammar outside Visual/Select.

**Counts** are a prefix on the whole command: operator count × motion count (`2d3w` = six words; `2y3y` = six lines) ([motion-count-multiplied](https://vimhelp.org/motion.txt.html#motion-count-multiplied)). `[count]v/V/CTRL-V` reuses the previous Visual area scaled by the count ([visual-start](https://vimhelp.org/visual.txt.html#visual-start)); `[count]R` repeats entered text count−1 times ([R](https://vimhelp.org/change.txt.html#R)).

**Registers** are a prefix: `["x]` before an operator or Visual operator (`"ayy`, `"adw`, `"ap`); uppercase appends to the register; omitted = unnamed register; `"_` is the black hole ([quotex](https://vimhelp.org/intro.txt.html#quotex), [c](https://vimhelp.org/change.txt.html#c)). In Insert/Command-line, `CTRL-R {reg}` is the equivalent.

### Selection / cursor model (Normal)

Cursor is a **block on a character** (line/column, not between chars); there is exactly **one cursor** and **one Visual area** at a time. Visual's start is the anchor, the cursor is the moving end; the area is **characterwise inclusive** by default, `'selection'=exclusive` excludes the character under the cursor; `V` and `CTRL-V` switch to linewise/blockwise (blockwise is screen-column based, extended by `'virtualedit'=block`) ([Visual-mode](https://vimhelp.org/visual.txt.html#Visual-mode), [visual-use](https://vimhelp.org/visual.txt.html#visual-use)). `o`/`O` swap ends, `$` extends block to longest line ([visual-change](https://vimhelp.org/visual.txt.html#visual-change)). Block `I`/`A` insert/append on every block line ([v_b_I](https://vimhelp.org/visual.txt.html#v_b_I), [v_b_A](https://vimhelp.org/visual.txt.html#v_b_A)). `gn`/`gN` turn a search match into a Visual selection / operator target ([gn](https://vimhelp.org/visual.txt.html#gn)).

### Mapping scopes

`:nmap` Normal; `:vmap` Visual **and** Select; `:xmap` Visual only; `:smap` Select only; `:omap` Operator-pending; `:imap` Insert (also Replace); `:cmap` Command-line; `:tmap` Terminal-Job; `:lmap` Insert/Command-line/Lang-Arg; `:map` = n+v+s+o (legacy Vi trio); `:map!` = Insert+Command-line ([map-overview / map-table](https://vimhelp.org/map.txt.html#map-overview)). Mapping `0` is disabled during count entry ([same](https://vimhelp.org/map.txt.html#:map-modes)). `<buffer>`, `<nowait>`, `<expr>`, `<script>`, `<unique>`, `<silent>` are map arguments ([map-arguments](https://vimhelp.org/map.txt.html#:map-arguments)).

### Notable ideas

- Operator-pending as a real mode gives O(operators × motions) composability; Vim's `g@` + `'operatorfunc'` makes operators user-extensible — worth copying as a generic “operator” registration ([map-operator](https://vimhelp.org/map.txt.html#:map-operator)).
- Count × motion count multiplication (`2d3w`) is expected muscle memory; decide explicitly whether fie has it.
- Select mode is a trap: printable characters replace the selection, colliding with mappings, and mappings auto-re-enter Select ([Select-mode-mapping](https://vimhelp.org/visual.txt.html#Select-mode-mapping)); Helix-style editors avoid it for good reason.
- Insert-Normal (`CTRL-O`) is cheap one-shot recursion, but Vim encodes the stack in `mode()` strings (`niI`/`niR`/`niV`) — a smell; keep a mode stack internally and expose only the top.
- Vim's mode set is 14 modes plus prefix/count/register pending state not represented in `mode()`; this asymmetry is the main source of “which mode am I in?” bugs.
- Virtual Replace (`gR`) is a niche but elegant screen-cell edit mode; probably not worth fie's first version.
- Terminal-Job/Terminal-Normal split (pass-through vs inspect, read-only) is a clean solution for embedding a terminal; Neovim's one-shot `<C-\><C-O>` is a nice refinement.
- Ex mode/`Q` is a historical trap; Neovim repurposes it. Don't add an Ex REPL mode to fie.

---

## Neovim

### Modes and differences vs Vim

Neovim's intro lists **7 basic modes** (Normal, Visual, Select, Insert, Cmdline, Ex, Terminal) and **6 additional modes** — it omits Vim's Terminal-Normal from that list and treats it as Normal in a terminal buffer (`mode()` = `nt`) ([nvim vim-modes-intro](https://neovim.io/doc/user/intro.html#vim-modes-intro), [terminal-input](https://neovim.io/doc/user/terminal.html#terminal-input)).

| Mode | Nvim entry / exit (deltas) | Source |
|---|---|---|
| Normal | Same; `<C-\><C-N>` universal escape | [nvim intro](https://neovim.io/doc/user/intro.html#mode-switching) |
| Visual char/line/block | `v`/`V`/`CTRL-V`, `gh`/`gH`/`g CTRL-H` all still present; `o`/`O` swap ends | [nvim visual](https://neovim.io/doc/user/visual.html#Select-mode) |
| Select char/line/block | Same as Vim: `gh`/`gH`/`g CTRL-H`, `CTRL-G` from Visual, `CTRL-O` one Visual command, printable replaces | [nvim visual](https://neovim.io/doc/user/visual.html#Select-mode) |
| Insert | Same keys; **`'insertmode'` removed** (emulate with `:startinsert` autocommand) | [nvim vim_diff](https://neovim.io/doc/user/vim_diff.html), [options removed](https://neovim.io/doc/user/vim_diff.html) |
| Replace | `R`; same | [nvim change #R](https://neovim.io/doc/user/change.html#R) |
| Virtual Replace | `gR`; same | [nvim change #gR](https://neovim.io/doc/user/change.html#gR) |
| Insert-Normal | `CTRL-O`; `mode()` still `niI`/`niR`/`niV` | [nvim mode()](https://neovim.io/doc/user/vimfn.html#mode()) |
| Insert-Visual | `CTRL-O` then `v`/`V`/`CTRL-V`; ends → Insert | [nvim intro](https://neovim.io/doc/user/intro.html#vim-modes-intro) |
| Insert-Select | documented analogously (mouse drag / `<S-Right>`) | [nvim intro](https://neovim.io/doc/user/intro.html#vim-modes-intro) |
| Operator-pending | Same operators and `omap` scoping | [nvim map](https://neovim.io/doc/user/map.html#map-overview) |
| Cmdline | `:` `/` `?` `!`; `<CR>`/`<Esc>`/`CTRL-C`; cmdwin `q:` still exists | [nvim cmdline](https://neovim.io/doc/user/cmdline.html#Cmdline-mode) |
| Ex | **`Q` and `gQ` are gone**; `Q` adds a multicursor, `gQ` restores multicursors. Ex mode entered via `[count]q:` (`1q:`), implemented as a persistent cmdwin in Insert mode; `:exmode` remains; exit `:visual` | [nvim vim_diff](https://neovim.io/doc/user/vim_diff.html), [nvim intro Ex-mode](https://neovim.io/doc/user/intro.html#Ex-mode) |
| Terminal | Enter with `i`/`I`/`a`/`A`/`:startinsert`; `<C-\><C-N>` → Normal; **`<C-\><C-O>` runs one Normal command and returns to Terminal** (`mode()` = `ntT`) | [terminal-input](https://neovim.io/doc/user/terminal.html#terminal-input) |
| Terminal-Normal | Not a named mode; it is Normal (`nt`) in a terminal buffer; `tmap` does not apply there | [nvim mode()](https://neovim.io/doc/user/vimfn.html#mode()) |

Other `mode()` differences: Neovim removed `ce` (Normal Ex), `ct` (Cmdline via Terminal-Job) and `cvr`; `cv` now means **non-interactive Ex mode** (`-es`), not Vim's `gQ` Ex mode; `ntT` was added ([nvim mode()](https://neovim.io/doc/user/vimfn.html#mode()) vs [Vim mode()](https://vimhelp.org/builtin.txt.html#mode())). `Q`/`gQ` multicursor behavior is listed under “Normal commands” in [nvim vim_diff](https://neovim.io/doc/user/vim_diff.html).

### Transient / one-shot in Neovim

Same operator-pending, count-pending, register-pending, prefix-menu structure as Vim. Neovim **adds** `t_CTRL-\_CTRL-O` (one Normal command from Terminal mode, `ntT`) ([terminal-input](https://neovim.io/doc/user/terminal.html#terminal-input)); removes the sticky `'insertmode'` behavior but the one-shot `i_CTRL-O`, `v_CTRL-O`, universal `<C-\><C-N>` remain. `q:` without count still opens the normal cmdwin; `1q:` enters Ex mode ([nvim intro](https://neovim.io/doc/user/intro.html#Ex-mode)).

### Grammar, counts, registers

Inherited verb–object grammar and `[count]`/`["x]` prefixes; Neovim's mapping docs use the same `{motion}`, `[count]`, and register notation and the same operator-pending `omap` rules ([nvim map](https://neovim.io/doc/user/map.html#map-overview)). Neovim does not restate the count-multiplication rule in its intro, but its operators/motions are the Vim engine; treat “`2d3w` multiplies” as inherited from [Vim motion-count-multiplied](https://vimhelp.org/motion.txt.html#motion-count-multiplied) (UNVERIFIED as a Nvim-doc statement).

### Mapping scopes in Neovim

Identical core table: `nmap`, `vmap` (Visual+Select), `xmap` (Visual), `smap` (Select), `omap`, `imap`, `cmap`, `lmap` (Insert/Cmdline/Lang-Arg), `tmap` (**Terminal** rather than Vim's “Terminal-Job”), `map` (n/v/s/o), `map!` (Insert+Cmdline) ([nvim map-table](https://neovim.io/doc/user/map.html#map-overview)). Neovim adds programmatic scoping: `nvim_set_keymap({mode}, …)` takes the map-command short name (`"n"`, `"i"`, `"v"`, `"x"`, `"s"`, `"o"`, `"c"`, `"t"`, `"l"`, `"!"`, or `""` for `:map`) ([nvim_set_keymap](https://neovim.io/doc/user/api.html#nvim_set_keymap())); `vim.keymap.set({modes}, …)` accepts a string or list of those short names plus `buf`/`remap`/Lua-callback options ([vim.keymap.set](https://neovim.io/doc/user/lua.html#vim.keymap.set())). `nvim_get_mode()` returns `{ mode, blocking }` for UIs, and the docs recommend it over `mode()` ([nvim_get_mode](https://neovim.io/doc/user/api.html#nvim_get_mode())).

### Notable ideas

- Expose a `blocking` flag alongside the mode string for external UIs/async callbacks — small API, large usability win ([nvim_get_mode](https://neovim.io/doc/user/api.html#nvim_get_mode())).
- Programmatic keymaps (`vim.keymap.set`) with per-mode short names and buffer scope is a clean model for a Zig editor's keymap registry.
- One-shot `t_CTRL-\_CTRL-O` (`ntT`) is better than Vim's two-step Terminal-Normal dance; copy this if fie embeds a terminal.
- Repurposing `Q`/`gQ` shows that a legacy mode key becomes a liability; reserve a general prefix space early and don't burn keys on Ex.
- Neovim's `mode()` list is still an unstructured enum with 30 strings (`niI`, `niR`, `Rvc`, `ntT`…); a Zig design should separate `{base mode, transient stack, pending operator/count/register}` instead of flattening them ([nvim mode()](https://neovim.io/doc/user/vimfn.html#mode())).
- Neovim still carries Select mode and its mapping hazards; do not inherit that unless Windows-style mouse selection is a hard requirement.

---

### Sources

Vim (official help): [intro: modes](https://vimhelp.org/intro.txt.html#vim-modes-intro) · [mode-switching](https://vimhelp.org/intro.txt.html#mode-switching) · [Q](https://vimhelp.org/intro.txt.html#Q) · [gQ](https://vimhelp.org/intro.txt.html#gQ) · [count](https://vimhelp.org/intro.txt.html#count) · [quotex](https://vimhelp.org/intro.txt.html#quotex) · [Visual-mode](https://vimhelp.org/visual.txt.html#Visual-mode) · [visual-start](https://vimhelp.org/visual.txt.html#visual-start) · [visual-change](https://vimhelp.org/visual.txt.html#visual-change) · [Select-mode](https://vimhelp.org/visual.txt.html#Select-mode) · [Select-mode-mapping](https://vimhelp.org/visual.txt.html#Select-mode-mapping) · [v_b_I](https://vimhelp.org/visual.txt.html#v_b_I) · [R](https://vimhelp.org/change.txt.html#R) · [gR](https://vimhelp.org/change.txt.html#gR) · [Replace-mode](https://vimhelp.org/insert.txt.html#Replace-mode) · [Virtual-Replace-mode](https://vimhelp.org/insert.txt.html#Virtual-Replace-mode) · [i_CTRL-O](https://vimhelp.org/insert.txt.html#i_CTRL-O) · [Cmdline-mode](https://vimhelp.org/cmdline.txt.html#Cmdline-mode) · [cmdline-window](https://vimhelp.org/cmdline.txt.html#cmdline-window) · [Terminal-mode](https://vimhelp.org/terminal.txt.html#Terminal-mode) · [Terminal-Normal](https://vimhelp.org/terminal.txt.html#Terminal-Normal) · [map-table](https://vimhelp.org/map.txt.html#map-overview) · [omap-info](https://vimhelp.org/map.txt.html#omap-info) · [map-operator](https://vimhelp.org/map.txt.html#:map-operator) · [operator](https://vimhelp.org/motion.txt.html#operator) · [forced-motion](https://vimhelp.org/motion.txt.html#forced-motion) · [mode()](https://vimhelp.org/builtin.txt.html#mode())

Neovim (official help): [intro: modes](https://neovim.io/doc/user/intro.html#vim-modes-intro) · [mode-switching](https://neovim.io/doc/user/intro.html#mode-switching) · [Ex-mode](https://neovim.io/doc/user/intro.html#Ex-mode) · [visual/Select](https://neovim.io/doc/user/visual.html#Select-mode) · [change #R](https://neovim.io/doc/user/change.html#R) · [change #gR](https://neovim.io/doc/user/change.html#gR) · [map-overview](https://neovim.io/doc/user/map.html#map-overview) · [cmdline](https://neovim.io/doc/user/cmdline.html#Cmdline-mode) · [terminal-input](https://neovim.io/doc/user/terminal.html#terminal-input) · [mode()](https://neovim.io/doc/user/vimfn.html#mode()) · [vim_diff](https://neovim.io/doc/user/vim_diff.html) · [nvim_get_mode()](https://neovim.io/doc/user/api.html#nvim_get_mode()) · [nvim_set_keymap()](https://neovim.io/doc/user/api.html#nvim_set_keymap()) · [vim.keymap.set()](https://neovim.io/doc/user/lua.html#vim.keymap.set())

---

## Helix, Kakoune, and selection-first derivatives

### Helix

**Modes**

| Mode | Purpose | Enter / leave |
|---|---|---|
| Normal | Default; motions manipulate the current selection; commands act on it. | Launch / `Esc`; `Esc` from other modes. |
| Insert | Text entry. | `i` before, `a` after, `I` line start, `A` line end, `o`/`O` new line, `c` change; `Esc` → normal. |
| Select | Normal's keymap with movements *extending* instead of replacing. Goto motions also extend. | `v` from normal; `v` or `Esc` back. Normal-mode selection is replaced; select-mode selection grows. |
| Command | `:` typable-command prompt. | `:`; validate/`Esc`. |

Documented minor modes: `v` select, `g` goto, `m` match, `z` view, `Z` sticky view, `Ctrl-w` window, `Space` space mode, plus `:` command; `[`/`]` are the unimpaired prefix keytries. All except command mode are remappable. ([keymap](https://docs.helix-editor.com/keymap.html), [default.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/keymap/default.rs))

**Transient / pending modes**

- `g`: one-shot goto menu — `gg` file start, `ge` file end, `gh`/`gl` line start/end, `gs` first non-blank, `gd` definition, `gr` references, `gw` word labels, etc.
- `m`: one-shot match/surround/textobject menu — `mm` matching bracket, `ms`/`mr`/`md` surround add/replace/delete, `ma`/`mi` around/inner textobject.
- `z`: one-shot view menu (center/top/bottom, scroll). `Z`: **sticky view mode**, persists until `Esc`.
- `Ctrl-w`: Vim-like window layer; nested `n` opens a new-split submenu.
- `Space`: picker/LSP/clipboard layer; nested `w` reuses window mode, `G` opens an experimental debug menu marked sticky in source.
- `[` / `]`: nested "Left bracket"/"Right bracket" keytries for diagnostics, functions, changes, paragraphs, etc.
- `"`: select-register leaf, not a mode (waits for one register char).
- Only `Z` and `space G` are sticky in source; the rest are one-shot, returning to normal after a command. ([default.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/keymap/default.rs), [keymap](https://docs.helix-editor.com/keymap.html))

Config: only `keys.normal`, `keys.insert`, `keys.select` exist, at most one each. Values may be static commands, `:` commands, `@` key macros, or arrays of commands. Nesting tables creates/extends minor modes, e.g. `[keys.normal.g]` or a new `[keys.normal."+"]`; `no_op` disables a key. ([remapping](https://docs.helix-editor.com/remapping.html))

**Counts**

The keymap page does not document counts. Source implementation: `1`–`9` starts a count only if that digit is not bound in the current mode; once started, further digits always extend it (max 100,000,000). The count survives pending prefix keys and is exposed to the eventual command as `Context::count` (default 1); each command decides what it means. `.` explicitly repeats the last insert `count` times. There is no Vim-style operator count mechanism. ([ui/editor.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/ui/editor.rs#L1012-L1093), [commands.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/commands.rs#L106-L167))

**Grammar and selection model**

Selection → action: "whatever you are going to act on … is selected first and the action itself … comes second. A cursor is simply a single width selection." Selections are non-empty character ranges, not carets; multiple selections are first-class. `w` selects the next word, then `d` deletes that selection; `d` is not an operator awaiting a motion. ([from-vim](https://docs.helix-editor.com/from-vim.html), [keymap](https://docs.helix-editor.com/keymap.html))

**Notable**

- Select mode is a thin modifier over normal rather than a separate visual mode; commands such as `gl` consult the mode to decide extend vs move, so the same key works in both. ([commands.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/commands.rs#L822-L850))
- Sticky minor modes (`Z`, debug menu) are a small, cheap concept.
- Minor modes are nested keytries; one-way remapping is enough because they are just prefixes.
- Insert undo checkpoints: changes are saved for undo only when leaving insert, with `Ctrl-s` available to commit a checkpoint mid-insert. ([keymap](https://docs.helix-editor.com/keymap.html))
- Counts are command-local, not grammar-level.

### Kakoune

**Modes**

| Mode | Purpose | Enter / leave |
|---|---|---|
| Normal | Selection manipulation, movement, search, text changes. | Default. |
| Insert | Type before every selection cursor. | `i`, `a`, `I`, `A`, `o`, `O`, `c`; `Esc` → normal. `<C-u>` commits changes as one undo group; `<A-;>` is a one-shot normal command. |
| Prompt | Edit/validate a command or search line. | `:`, `/`, or `prompt`; `Ret` validate, `Esc` abandon. |
| Goto | Jump within/between buffers. | `g` (and `G`); menu choice. `G` with a count extends to the line. |
| View | Scroll/center without changing selections. | `v` (menu); `V` enters **lock view** until `Esc`. |
| Object | Choose a text object. | `<A-i>`, `<A-a>`, `[`, `]`, `{`, `}`, etc., then an object-type key. A count selects the nesting level. |
| Combine | Combine current selections with a register. | `<A-z>` / `<A-Z>`, then `a`/`u`/`i`/`<`/`>`/`+`/`-`. |
| User | Custom command menu, empty by default. | `<Space>`; execution context is always Normal. |
| Menu | Completion menu overlay. | Not a pushed editor mode; see below. |

(`keys.asciidoc`, `modes.asciidoc`)

**Menu.** Kakoune has a `KeymapMode::Menu` enum value and `map` accepts a `menu` mode, but `modes.asciidoc` lists no Menu mode and no InputMode in `input_handler.cc` selects it. Menus are UI overlays owned by Insert/Prompt: Insert uses `C-n`/`C-p` to move through candidates; Prompt uses `Tab`/`S-Tab` for completion and `Up`/`C-n` for history. Whether `map … menu` affects those keys is **UNVERIFIED**. ([keymap_manager.hh](https://github.com/mawww/kakoune/blob/master/src/keymap_manager.hh#L9-L22), [commands.cc](https://github.com/mawww/kakoune/blob/master/src/commands.cc#L1571-L1597), [input_handler.cc](https://github.com/mawww/kakoune/blob/master/src/input_handler.cc#L834), [modes.asciidoc](https://github.com/mawww/kakoune/blob/master/doc/pages/modes.asciidoc))

**Transient / pending modes**

- Goto, View, Object and Combine are pushed as one-key input modes via `on_next_key_with_autoinfo`, which also displays docstrings in the info box. After one key they pop back to Normal.
- `V` is the locked variant of View (`view_commands<true>`), staying until `Esc`.
- User modes: `declare-user-mode <name>` defines a new mode; `enter-user-mode <name>` enables it for the next key; `-lock` stays until `Esc`; `-count` and `-register` forward normal-mode parameters. Plugins use this to build extensible menus.
- `map` mode parameter: `normal`, `insert`, `menu`, `prompt`, `goto`, `view`, `user`, `object`, `combine` (source parser; the mapping page lists only seven and omits `menu`/`combine`). `-atomic` makes a count repeat the whole mapping; without it the count goes to the first key. `-docstring` feeds autoinfo. Scopes are `global`, `buffer`, `window`, `local`, with priority `local > window > buffer > global`; the right-hand side of a mapping is never remapped. ([mapping.asciidoc](https://github.com/mawww/kakoune/blob/master/doc/pages/mapping.asciidoc), [scopes.asciidoc](https://github.com/mawww/kakoune/blob/master/doc/pages/scopes.asciidoc), [commands.asciidoc](https://github.com/mawww/kakoune/blob/master/doc/pages/commands.asciidoc))

**Counts / grammar**

Numeric prefix on any normal command: `3W` selects three consecutive words, while `3w` selects the *third* word to the right; counts also select a regex capture (`s`/`S`) and an object nesting level. There is no operator-pending mode: motions select text, then `d`/`c`/`y`/`p`/`i` act on those selections. This is object-verb/selection-first. ([keys.asciidoc](https://github.com/mawww/kakoune/blob/master/doc/pages/keys.asciidoc), [faq.asciidoc](https://github.com/mawww/kakoune/blob/master/doc/pages/faq.asciidoc))

**Selection model**

A selection always exists, is bounded by an anchor and cursor, and both ends must sit **over** a character; a beam cursor between characters is explicitly disallowed. Multiple selections are normal, with a main selection. Thus selections are block/character ranges, never empty, unlike a caret model. ([faq.asciidoc](https://github.com/mawww/kakoune/blob/master/doc/pages/faq.asciidoc), [keys.asciidoc](https://github.com/mawww/kakoune/blob/master/doc/pages/keys.asciidoc))

**Notable**

- One-key transient modes with autoinfo/docstrings give prefix menus discoverability.
- First-class `-lock` transient variants (View, User) without making every mode sticky.
- Separate selection-history undo (`<A-u>`) from text undo (`u`).
- `<A-;>` one-shot normal from Insert is a cheap "peek" mechanism.
- `-atomic` is a precise answer to "does the count apply to the mapping or its first key?"
- Counts can parameterize regex capture and object nesting, not just repetition.
- Alt-prefixed object commands avoid a dedicated visual/object mode.

### Ki (brief)

**Modes.** Normal, Insert, Prompt, File Explorer; plus *selection modes* — Syntax, Syntax\*, Line, Line\*, Word, Word\*, Subword, Paragraph, Char — which determine movement granularity, and *sub-modes* Swap (`t`), Multi-cursor (`b`), Extend (`f`), Delete (`r`), which mirror Normal with changed binds. *Momentary Layers* (`≡`) are held-key layers (Buffer, Cut, Delete, Dup, Eat, Move Hist, Multi-cursor, Insert, Paste, Swap, Undo/Redo); release returns, `Esc` is the fallback when the terminal lacks Kitty keyboard protocol. The space menu holds editor/pick/context actions. ([normal mode](https://ki-editor.org/docs/normal-mode/), [selection modes](https://ki-editor.org/docs/normal-mode/selection-modes/), [primary](https://ki-editor.org/docs/normal-mode/selection-modes/primary), [sub-modes](https://ki-editor.org/docs/sub-modes/), [momentary layers](https://ki-editor.org/docs/momentary-layers/))

**Changes from Kakoune/Helix.** Mental model is *Selection mode → Movement → Action*: choose Word/Line/Syntax/etc. first, then use one shared movement keymap (`l`/`j`, etc.), then act. This replaces mnemonic per-object keys with a small orthogonal set; the cost is an extra selection-mode choice. Syntax nodes are first-class (`d` selects the largest node under the cursor). Keymaps are positional (layout-agnostic, bigram-optimized), and "everything is a buffer/editor", including prompt and completion. ([comparison](https://ki-editor.org/docs/comparison), [core concepts](https://ki-editor.org/docs/core-concepts), [introduction](https://ki-editor.org/docs/introduction))

### Pepper (brief)

**Modes.** `normal`, `insert`, `command` (`:`), plus a search prompt from `s`. Selection is a **pseudo-mode inside normal**: `v` toggles selection mode; normal remembers whether it is selecting, `cv` forces on, `cV`/`CV` forces off, `Esc` clears. ([bindings](https://vamolessa.github.io/pepper/pepper/rc/bindings))

**Changes from Kakoune.** "There's no 'action' then 'movement'. There's only selections and actions": `d` always only deletes the selected text and does nothing if the selection is empty. Cursors are caret-style ranges, not Kakoune block selections, and can go one past the last character. Normal mode's remembered selection state removes the need for Alt-based selection bindings. Multiple cursors are core. ([README](https://git.sr.ht/~lessa/pepper/blob/master/README.md), [bindings](https://vamolessa.github.io/pepper/pepper/rc/bindings))

### Dance (VS Code, brief)

**Modes.** Modes are user-defined via `dance.modes`; each can `inheritFrom`, set `cursorStyle`, `selectionBehavior` (`caret` or `character`), line numbers, decorations, and on-enter/on-leave commands. Built-ins visible in the generated command reference are `normal`, `insert`, and `select` (entered with `V` from normal; `Esc`/`V` back), plus an internal `input` mode for prompts. The README's statement that only normal and insert exist is incomplete/stale relative to the command reference. Temporary mode switches are provided by `modes.set.temporarily` (`Ctrl-V`). ([package.json](https://github.com/71/dance/blob/master/package.json), [modes.ts](https://github.com/71/dance/blob/master/src/commands/modes.ts), [command reference](https://github.com/71/dance/blob/master/src/commands/README.md))

**Changes from Kakoune.** It provides VS Code-native commands rather than emulation. Selections are caret-based by default; `selectionBehavior: "character"` opts into Kakoune-style inclusive character ranges with block cursor. Multi-cursor and editor commands are delegated to VS Code where possible. Counts and registers are implemented and surfaced in the status bar. The Helix extension reuses the same keybinding source but defines separate modes such as `helix/normal`. ([README](https://github.com/71/dance/blob/master/README.md))

### Sources

- Helix: [keymap](https://docs.helix-editor.com/keymap.html), [remapping](https://docs.helix-editor.com/remapping.html), [from-vim](https://docs.helix-editor.com/from-vim.html), [default.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/keymap/default.rs), [commands.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/commands.rs), [ui/editor.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/ui/editor.rs), [keymap.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/keymap.rs)
- Kakoune: [keys](https://github.com/mawww/kakoune/blob/master/doc/pages/keys.asciidoc), [modes](https://github.com/mawww/kakoune/blob/master/doc/pages/modes.asciidoc), [mapping](https://github.com/mawww/kakoune/blob/master/doc/pages/mapping.asciidoc), [faq](https://github.com/mawww/kakoune/blob/master/doc/pages/faq.asciidoc), [scopes](https://github.com/mawww/kakoune/blob/master/doc/pages/scopes.asciidoc), [commands](https://github.com/mawww/kakoune/blob/master/doc/pages/commands.asciidoc), [keymap_manager.hh](https://github.com/mawww/kakoune/blob/master/src/keymap_manager.hh), [commands.cc](https://github.com/mawww/kakoune/blob/master/src/commands.cc), [normal.cc](https://github.com/mawww/kakoune/blob/master/src/normal.cc), [input_handler.cc](https://github.com/mawww/kakoune/blob/master/src/input_handler.cc)
- Ki: [introduction](https://ki-editor.org/docs/introduction), [core concepts](https://ki-editor.org/docs/core-concepts), [comparison](https://ki-editor.org/docs/comparison), [normal mode](https://ki-editor.org/docs/normal-mode/), [selection modes](https://ki-editor.org/docs/normal-mode/selection-modes/), [primary](https://ki-editor.org/docs/normal-mode/selection-modes/primary), [sub-modes](https://ki-editor.org/docs/sub-modes/), [momentary layers](https://ki-editor.org/docs/momentary-layers/)
- Pepper: [README](https://git.sr.ht/~lessa/pepper/blob/master/README.md), [bindings](https://vamolessa.github.io/pepper/pepper/rc/bindings)
- Dance: [repo/README](https://github.com/71/dance), [modes.ts](https://github.com/71/dance/blob/master/src/commands/modes.ts), [command reference](https://github.com/71/dance/blob/master/src/commands/README.md), [package.json](https://github.com/71/dance/blob/master/package.json)

---

## Modal editing outside Vim/Helix/Kakoune

Amp’s own site (`amp.rs`) returned HTTP 522; I used its published crate source/docs instead. Lapce documents only a toggle, not modes.

### Emacs

#### Evil
**Modes** (Evil calls them “states,” since Emacs reserves “mode”): normal `<N>`, insert `<I>`, visual `<V>`, replace `<R>`, operator-pending `<O>`, motion `<M>` (read-only buffers), Emacs `<E>`; `C-z` toggles normal↔Emacs, otherwise standard vi keys and `Esc` return to normal ([overview](https://github.com/emacs-evil/evil/blob/master/doc/source/overview.rst)).
**Transient/pending**: operator-pending is a real state entered after an operator, waiting for motion/text object; motion state is a reduced read-only state; states are ordinary Emacs keymaps, and motion bindings are inherited by normal/visual ([keymaps](https://github.com/emacs-evil/evil/blob/master/doc/source/keymaps.rst)).
**Grammar**: Vim verb-object (`d` + motion/text object), numeric prefix counts.
**Selection**: Vim-like character cursor in normal, region selection in visual (overview).
**Notable**: states-as-keymaps make custom modal layers cheap; `C-z` Emacs state is a clean escape hatch. Avoid: the full Vim emulation is heavy (Meow’s comparison calls startup ~10× slower: [EXPLANATION](https://github.com/meow-edit/meow/blob/master/EXPLANATION.org)).

#### Meow
**Modes**: NORMAL, INSERT, MOTION (default for special modes such as dired), KEYPAD, BEACON ([TUTORIAL](https://github.com/meow-edit/meow/blob/master/TUTORIAL.org)). INSERT via `i/a/c/open-*`, `Esc` back; MOTION has only `SPC` leader by default; KEYPAD via `SPC`; BEACON auto when the cursor enters the secondary selection.
**Transient**: KEYPAD is one-shot—exits after one command; `Backspace` revokes input, `Esc`/`C-g` cancels. BEACON is automatic and disappears when the cursor leaves the secondary selection. `G` (`meow-grab`) creates the secondary selection; `R`/`Y` swap/sync with it ([KEYBINDING](https://github.com/meow-edit/meow/blob/master/KEYBINDING_QWERTY.org)).
**Grammar**: selection-first. A selection is a region plus direction, type (char/word/line/…), and expandable flag; movements of the same type expand it ([EXPLANATION](https://github.com/meow-edit/meow/blob/master/EXPLANATION.org)). Digits `0`–`9` are `meow-expand-N` (expand selection N times), not counts; `-` is negative argument; leader digits are numeric arguments.
**Selection**: Emacs point plus a first-class selection object, multiple selections supported; `w` marks word, `x` line, `e` next word, then `d/c/s/y/p` act ([KEYBINDING](https://github.com/meow-edit/meow/blob/master/KEYBINDING_QWERTY.org)).
**Notable**: “selection as top-tier object” with expansion rules is the cleanest select-first model here; BEACON batch-applies a kmacro to fake cursors/regions.

#### god-mode
**Modes**: one global/local minor mode, not a full modal editor; plain keys translate to `C-` by default, `g`=`M-`, `G`=`C-M-` ([README](https://github.com/emacsorphanage/god-mode)). Toggle with `god-local-mode` (recommended on `Esc`) or `god-mode-all`; `god-local-mode-pause/resume` exist.
**Transient**: `SPC` is a sticky “literal” key: it toggles so following keys are unmodified (`x SPC s`→`C-x s`); digits form prefix args, `u` is universal argument.
**Grammar**: none—no operator/selection grammar; every key is an existing Emacs command with modifiers synthesized.
**Selection**: Emacs point/region only.
**Notable**: a tiny modifier-avoidance layer that preserves all existing bindings; avoid if you need a real command set—Meow notes it is not a complete modal solution.

#### Xah Fly Keys
**Modes**: command mode and insert mode. Command: `Esc`, `M-SPC`, or `C-SPC`, or `xah-fly-command-mode-activate`; insert: `f` from command, `SPC SPC`, or `xah-fly-insert-mode-activate` ([docs](http://xahlee.info/emacs/misc/xah-fly-keys.html)).
**Transient/minor**: `SPC` is the leader prefix (~270 commands); command mode highlights the current line. Counts use Emacs `universal-argument`, bound to `v` in the command map ([source](https://github.com/xahlee/xah-fly-keys/blob/master/xah-fly-keys.el)).
**Grammar**: no operator-pending grammar documented; command mode is single-key commands (right hand moves, left hand edits), insert mode is plain Emacs.
**Selection**: Emacs point/region; no Vim-style visual state documented.
**Notable**: command frequency/ergonomics drove the layout; a single leader replaces `C-x`/`M-` hunting. Avoid: no composable text objects (Boon’s comparison makes this criticism: [README](https://github.com/jyp/boon)).

#### Boon
**Modes**: `boon-command-state`, `boon-insert-state`, `boon-special-state`, plus `boon-off-state` ([core](https://github.com/jyp/boon/blob/master/boon-core.el)). Command is the natural state; `v` enters insert-like state, `C-v`/`V` open a line and insert, `Esc` (`boon-quit-key`) returns to command; special-mode buffers get special state automatically, and `boon-special-mode-list` controls this ([core](https://github.com/jyp/boon/blob/master/boon-core.el), [qwerty](https://github.com/jyp/boon/blob/master/boon-qwerty.el)).
**Transient/pending**: no separate state; “selectors” (`boon-select-map`) are region arguments, and every move can also serve as a selector. `boon-drop-mark` starts a mark-based selection; a second press cancels it.
**Grammar**: both directions—commands such as `boon-take-region` (`d`) take a region argument (`d <move>` or `d <selector>`), or select first with mark/movement, then invoke the command. Region arguments accept a repeat count, e.g. `d 7 l` ([tutorial](https://github.com/jyp/boon/blob/master/boon-tutorial.el)).
**Selection**: Emacs mark/region, with multiple-cursor support through selectors ([README](https://github.com/jyp/boon)).
**Notable**: commands accepting region specifiers is a powerful verb-object/object-verb hybrid; `x`=`C-x`, `c`=`C-c` preserves Emacs habits. Avoid: layout-specific keymaps and a large per-layout surface.

### Standalone editors

#### Vis
**Modes**: normal, operator-pending, insert, replace, visual (character- and line-wise); visual-block and ex are deliberately absent ([man page](http://martanne.github.io/vis/man/vis.1.html)). Standard vi keys: operators (`d/c/y/</>`) wait for a motion/text object, `c` enters insert, `v`/`V` visual, `R` replace, `Esc` back.
**Transient**: operator-pending; the `:`/`/`/`?` prompt is a one-line window starting in insert mode—first `Esc` switches to normal, second cancels (man page).
**Grammar**: verb-object in normal mode; in visual mode, sam-style structural commands (`x/regexp/ command`, `g/regexp/ command`, set operations) act on each selection, so it is also object-verb. Counts are accepted by selection commands (`C-k` count selections, `:earlier count`); no general count grammar is spelled out (man page).
**Selection**: selections are the core primitive: non-empty directed ranges with cursor and anchor; normal-mode selections are non-anchored and collapsed to one character; multiple selections always exist with a distinct primary; marks store *sets* of selections (man page).
**Notable**: multiple selections as the base model plus sam structural regex is the strongest idea here; selection set algebra (union/intersection/minus/complement) is worth stealing.

#### Amp
**Modes** (documented): normal (default), insert (`i`, `Esc` back), select (`v`), select-line (`V`), jump (`f`, `'` for single-char targets), open (`Space`; `Esc` leaves), symbol jump (`Enter`, open-mode UI), line jump (`g` prompt), command (`0` prompt), search (`/`, `n/N`) ([usage](https://docs.rs/crate/amp/0.7.1/source/documentation/pages/usage.md)).
**Transient**: jump is one token and exits; open/search/command are prompt modes reusing the same insert/normal search-select UI; source also has separate prompt modes for confirm/path/syntax/theme ([mode modules](https://docs.rs/crate/amp/0.7.1/source/src/models/application/modes/)).
**Grammar**: mostly single-key verbs on the cursor/word/line (`d` deletes to end of word, `c` changes, `y` yanks line); select mode gives select-then-act (`v`, move, `d/c/y`). No count prefix is documented.
**Selection**: single cursor; select mode holds a range. Multiple selections are not documented.
**Notable**: extremely small mode set and a command palette as a first-class mode; jump labels are a clean one-shot motion. Avoid: no counts and no multiple selections.

#### Lapce
**Modes**: UNVERIFIED. Its docs only describe enabling “modal editing” via the welcome screen, Settings, or Command Palette; no mode list, keymap, or grammar is documented ([docs](https://docs.lapce.dev/get-started/modal-editing)).

### Modal modes in mainstream editors

#### Zed — Vim mode
**Modes**: `Normal`, `Insert`, `Replace`, `Visual`, `VisualLine`, `VisualBlock`, plus `HelixNormal`/`HelixSelect` ([state.rs](https://github.com/zed-industries/zed/blob/main/crates/vim/src/state.rs)). Standard Vim entry keys (`i/a`, `v/V/C-v`, `R`, `Esc`); startup mode configurable via `default_mode`.
**Transient/pending**: rather than enum modes, Zed exposes keymap contexts `vim_mode == operator` (after `d/c/y`), `vim_mode == waiting` (after `f/t`), and `vim_operator` for the active operator ([docs](https://zed.dev/docs/vim)). This is a notable design: pending state is a context, not a mode object.
**Grammar**: Vim verb-object; text objects with `i`/`a`; counts are split into `pre_count` and `post_count`, explicitly supporting mixed forms like `3d2d` ([state.rs](https://github.com/zed-industries/zed/blob/main/crates/vim/src/state.rs)).
**Selection**: Vim cursor/visual modes, but visual block is emulated with multiple cursors; multiple cursors are first-class (`g l`, `g a`, `g A`, etc.) ([docs](https://zed.dev/docs/vim)).
**Notable**: tree-sitter text objects and multi-cursor block selection make Vim mode more capable than Vim; operator-as-context keeps the mode enum small.

#### Zed — Helix mode
**Modes**: `HelixNormal` and `HelixSelect`, sharing Insert/Replace with Vim mode; enabling `helix_mode` also enables `vim_mode` ([docs](https://zed.dev/docs/helix), [state.rs](https://github.com/zed-industries/zed/blob/main/crates/vim/src/state.rs)). `HelixNormal`’s cursor is itself a one-character selection; `HelixSelect` is the extended-selection state.
**Transient**: `m` pushes a match/text-object operation (`vim_operator == helix_m`), `]`/`[` push next/previous object; `Esc` returns to HelixNormal, `;` collapses the selection ([keymap](https://github.com/zed-industries/zed/blob/main/assets/keymaps/vim.json)). `x` selects line, `s` selects regex matches, `n`/`N` select next/previous.
**Grammar**: object-verb: make/extend a selection, then `d/c/y/p` act on it. Counts are not documented on the Helix page (UNVERIFIED).
**Selection**: one-character selection in HelixNormal; multi-character, possibly multiple selections in HelixSelect; `m i m`/`m a m` use syntax-tree pairs ([docs](https://zed.dev/docs/helix)).
**Notable**: reusing the Vim engine and keymap-context machinery for Helix is a pragmatic layering strategy; text-object pending states fit naturally into `vim_operator`.

#### VSCodeVim
**Modes**: `Normal`, `Insert`, `Visual`, `VisualBlock`, `VisualLine`, `Replace`, plus transient `SearchInProgressMode`, `CommandlineInProgress`, `EasyMotionMode`, `EasyMotionInputMode`, `SurroundInputMode`; `OperatorPendingMode` is explicitly a pseudo-mode used only for remapping, and `Disabled` ([mode.ts](https://github.com/VSCodeVim/Vim/blob/master/src/mode/mode.ts), [README](https://github.com/VSCodeVim/Vim)).
**Transient**: search and command-line are status-bar modes; EasyMotion/Surround are input-collection modes; operator-pending is not a real state—only a remapping context.
**Grammar**: Vim verb-object with motions/text objects and counts.
**Selection**: Vim visual modes plus VS Code multi-cursor mode (`gb` adds a cursor at the next matching word) ([README](https://github.com/VSCodeVim/Vim)).
**Notable**: exposing the mode enum to VS Code’s `when` clauses (`vim.mode == 'Normal'`) is a clean host-integration seam; avoid multiplying modes for plugin UIs—EasyMotion/Surround as modes leak into the public enum.

#### Sublime Text — Vintage
**Modes**: command and insert only; Vintage starts in insert mode by default, and `vintage_start_in_command_mode` flips that. Insert mode is regular Sublime editing—Vim insert bindings are not emulated ([docs](https://www.sublimetext.com/docs/vintage.html)).
**Transient**: none documented; no visual mode is documented.
**Grammar**: verb-object: operators (`d/y/c/gu/gU/g~/g?/</>`), motions, text objects, counts, registers, macros, and `.` repeat (docs).
**Selection**: vi command mode combined with Sublime’s multiple selections (docs); the cursor model itself is not specified (UNVERIFIED).
**Notable**: implemented entirely with keybindings and the plugin API—no Vim engine ([docs](https://www.sublimetext.com/docs/vintage.html)); avoids reimplementing insert mode. Avoid: only `:w`/`:e` Ex support and no visual mode.

#### JetBrains — IdeaVim
**Modes**: `NORMAL`, `INSERT`, `REPLACE`, `VISUAL` (character/line/block), `SELECT` (character/line/block), `OP_PENDING` (including forced character/line/block variants in the API), `CMD_LINE`; modes nest via `returnTo`, and `<C-O>` provides single-command normal/visual modes from insert/replace/select ([Mode.kt](https://github.com/JetBrains/ideavim/blob/master/vim-engine/src/main/kotlin/com/maddyhome/idea/vim/state/mode/Mode.kt), [API Mode.kt](https://github.com/JetBrains/ideavim/blob/master/api/src/main/kotlin/com/intellij/vim/api/models/Mode.kt)).
**Transient**: operator-pending; `C-O` one-command modes; `v<C-G>` switches Visual→Select; Select is also used during refactoring and replaced-on-typing like system selection ([Select-mode](https://github.com/JetBrains/ideavim/blob/master/doc/Select-mode.md)).
**Grammar**: Vim verb-object with motions/text objects and counts.
**Selection**: Vim cursor and visual/select selection types (character/line/block), represented explicitly in `SelectionType`.
**Notable**: `returnTo` makes nested modes first-class; Select mode is a convincing bridge between modal editing and IDE refactoring. Non-Vim additions: `<Action>(...)` bindings, `ideajoin`, `idearefactormode`, and bundled plugins (surround, multiple-cursors, commentary, argtextobj, easymotion, textobj-entire, ReplaceWithRegister) ([README](https://github.com/JetBrains/ideavim)).

### Sources

- Evil: https://github.com/emacs-evil/evil/blob/master/doc/source/overview.rst · https://github.com/emacs-evil/evil/blob/master/doc/source/keymaps.rst
- Meow: https://github.com/meow-edit/meow/blob/master/TUTORIAL.org · https://github.com/meow-edit/meow/blob/master/EXPLANATION.org · https://github.com/meow-edit/meow/blob/master/KEYBINDING_QWERTY.org
- god-mode: https://github.com/emacsorphanage/god-mode
- Xah Fly Keys: http://xahlee.info/emacs/misc/xah-fly-keys.html · https://github.com/xahlee/xah-fly-keys/blob/master/xah-fly-keys.el
- Boon: https://github.com/jyp/boon · https://github.com/jyp/boon/blob/master/boon-core.el · https://github.com/jyp/boon/blob/master/boon-tutorial.el · https://github.com/jyp/boon/blob/master/boon-qwerty.el
- Vis: https://github.com/martanne/vis · http://martanne.github.io/vis/man/vis.1.html
- Amp: https://docs.rs/crate/amp/0.7.1/source/documentation/pages/usage.md · https://docs.rs/crate/amp/0.7.1/source/src/models/application/modes/
- Lapce: https://docs.lapce.dev/get-started/modal-editing
- Zed Vim: https://zed.dev/docs/vim · https://github.com/zed-industries/zed/blob/main/crates/vim/src/state.rs · https://github.com/zed-industries/zed/blob/main/assets/keymaps/vim.json
- Zed Helix: https://zed.dev/docs/helix
- VSCodeVim: https://github.com/VSCodeVim/Vim · https://github.com/VSCodeVim/Vim/blob/master/src/mode/mode.ts
- Vintage: https://www.sublimetext.com/docs/vintage.html
- IdeaVim: https://github.com/JetBrains/ideavim · https://github.com/JetBrains/ideavim/blob/master/vim-engine/src/main/kotlin/com/maddyhome/idea/vim/state/mode/Mode.kt · https://github.com/JetBrains/ideavim/blob/master/api/src/main/kotlin/com/intellij/vim/api/models/Mode.kt · https://github.com/JetBrains/ideavim/blob/master/doc/Select-mode.md