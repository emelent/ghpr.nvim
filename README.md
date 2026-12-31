# ghpr.nvim

Review GitHub pull requests in Neovim: a file tree, the diff (inline or side by
side) and review threads under the code. It looks like its sibling
[evil-twin.nvim](https://github.com/emelent/evil-twin.nvim), in the colours of
your colorscheme.

> **Note:** this project is entirely AI-generated. Every line of code, and this
> README, was written by [Claude Code](https://claude.com/claude-code) under
> human direction. Review it accordingly before relying on it.

## Install

Needs the [GitHub CLI](https://cli.github.com), signed in (`gh auth login`), and
a recent Neovim (tested on 0.13). With lazy.nvim:

```lua
{ "emelent/ghpr.nvim", cmd = "Ghpr", opts = {} }
```

## Use

Check out the pull request's branch first (`gh pr checkout 42`). The diff itself
comes from GitHub and works without it, but `o` opens the file in your working
copy: on another branch it may not open, or may not match the diff. ghpr tells
you when that happens.

```
:Ghpr                 pick from this repository's open pull requests
:Ghpr merged          or closed, all
:Ghpr 42              or owner/repo#42, or a pull request URL
```

Press `?` in a review for every key. The main ones:

| Key | Action |
| --- | --- |
| `J` / `K` | next / previous change |
| `]t` / `[t`, `]f` / `[f` | next / previous thread, file |
| `c` | comment on the line or selection; on the first row, on the file |
| `T` | list every thread, to jump to, reply to or resolve |
| `r` `x` `e` `d` | reply, resolve / reopen, edit, delete |
| `a` / `A` | write or edit a private note on the line / list your notes |
| `o` | open the real file at this line, in another tab |
| `m` | mark the file or directory as viewed (synced with GitHub) |
| `s` `F` `f` | side by side, whole file, hide the tree |
| `v` | submit a review |
| `<Tab>`, `q` | switch between tree and diff, close |

The diff shows the file under the cursor in the tree; `<CR>` goes to it. Viewed
files are green and partly viewed directories amber.
`<CR>` on an "unchanged lines" row shows the whole file.

In the comment window `:w` or `<C-s>` sends and `q` cancels. Comments are posted
at once, not collected into a pending review.

The thread list also has the threads whose file is no longer in the diff; `<CR>`
shows those by themselves. Comments on the conversation page are not listed.

Notes are for yourself and are never sent to GitHub. They show under the line
with a `⚑`, and the tree counts them per file. In the list, `<CR>` goes to the
line, `e` edits and `d` removes. They are kept per pull request in
`stdpath("data")/ghpr/notes.json`.

## Configure

Everything is optional; these are the defaults. A key is a string, a list, or
`false` to leave it unmapped.

```lua
opts = {
  split = false,      -- start side by side
  full = false,       -- start with whole files instead of only the hunks
  tree_width = 38,
  thread_lines = 14,  -- cut longer threads off in the diff; `gt` shows all of it
  list_limit = 100,   -- pull requests to list
  keys = {
    diff = {
      next_change = { "J", "]c" },
      prev_change = { "K", "[c" },
      next_thread = "]t",
      prev_thread = "[t",
      comment = "c",
      reply = "r",
      resolve = "x",
      edit = "e",
      delete = "d",
      show_thread = { "gt", "<CR>" },
      note = "a",
      focus = { "<Tab>", ";" },
      edit_file = "o",
    },
    tree = {
      open = { "<CR>", "l", "o", "<2-LeftMouse>" },
      collapse = "h",
      collapse_all = "H",
      expand_all = "L",
      focus = { "<Tab>", ";" },
    },
    common = { -- in both
      next_file = "]f",
      prev_file = "[f",
      pick_file = "<C-p>",
      viewed = "m",
      split = "s",
      full = "F",
      toggle_tree = "f",
      edit_file = "gf",
      review = "v",
      pr_comment = "C",
      notes = "A",
      threads = "T",
      browser = "O",
      refresh = "R",
      help = { "?", "g?" },
      quit = "q",
    },
  },
}
```

The colours are blended from your colorscheme, which needs `termguicolors`;
without it they link to standard groups. To change one, set any `Ghpr*` highlight
group (see `lua/ghpr/hl.lua`).

## Develop

```sh
nvim --headless --clean -u NONE -l tests/run.lua
```

Every push to `main` is tagged and released, with the version taken from the
commit messages: `feat!:` major, `feat:` minor, `fix:` and unprefixed patch;
`chore:`, `docs:`, `ci:` and `test:` alone release nothing.
