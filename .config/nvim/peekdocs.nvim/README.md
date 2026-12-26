# peekdocs.nvim

Shows documentation for the name under the cursor in a popup, opened at once and filled in the background.
`o` opens the full page in a browser and `q` closes the popup.

| Language | Client | Documentation | `o` opens |
|---|---|---|---|
| Python | `ty` | pdoc, with the project's Python | a local pdoc page |
| Go | `gopls` | `go doc` | Go's local documentation server |
| TypeScript, JavaScript | `ts_ls` | tsserver | MDN, or the package's home page |
| Terraform, OpenTofu | `terraformls` | OpenTofu's registry, the module's files, or the schema | the Terraform registry |

The plugin finds the definition through LSP, runs the popup, falls back to hover and stops what it started.
An adapter does the rest.

## Adding a language

An adapter is a table:

```lua
{
	-- the name of the language server that finds definitions
	client = "rust_analyzer",
	-- calls done(item), or done(nil, reason) to fall back to hover, and returns a function that cancels it
	look_up = function(context, done)
		done({ title = "name", lines = { "Markdown" } })
		return function() end
	end,
	-- what `o` does, given the item from look_up
	open = function(context, item) end,
}
```

`context` has the `client`, the `file`, its `root`, the `title` and LSP `position` of the word under the cursor, and
`locations`: where the name is defined, followed by where its type is, each with a `uri`, `start`, `length` and `is_type`.

`require("peekdocs.pages").open` starts a documentation server, keeps it for the session and opens a page from it.

Give the adapter to `setup`, and add the filetype to the `<leader>k` key in `lua/plugins/peekdocs.lua`:

```lua
opts = { adapters = { rust = adapter } }
```
