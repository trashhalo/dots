-- Shows Python in our house style without changing the file. servers/python_style.py works out what to
-- show; this draws the parts LSP has no way to express: blank lines after blocks, and dimmed comments and docstrings.
if vim.g.vscode or vim.bo.buftype ~= "" then
	return
end

local buffer = vim.api.nvim_get_current_buf()
local namespace = vim.api.nvim_create_namespace("python_style")

local function draw(bufnr)
	vim.api.nvim_buf_clear_namespace(bufnr, namespace, 0, -1)
	local decorations = vim.b[bufnr].python_style_decorations
	if not decorations or vim.b[bufnr].python_style_off then
		return
	end
	for _, row in ipairs(decorations.gaps) do
		vim.api.nvim_buf_set_extmark(bufnr, namespace, row, 0, { virt_lines = { { { "" } } } })
	end
	for _, range in ipairs(decorations.dimmed) do
		vim.api.nvim_buf_set_extmark(bufnr, namespace, range.row, range.column, {
			end_row = range.end_row,
			end_col = range.end_column,
			hl_group = "PythonStyleComment",
			priority = 200,
		})
	end
end

-- Closes the folds that start on some lines, and returns whether they were all closed already. This doesn't use
-- vim.lsp.foldclose, which closes the class or function around a fold that's already closed.
local function close_folds(rows)
	local steady = true
	for _, row in ipairs(rows) do
		local line = row + 1
		local level = tonumber(tostring(vim.lsp.foldexpr(line)):match("^>(%d+)$"))
		if not level or vim.fn.foldlevel(line) ~= level then
			steady = false
		elseif vim.fn.foldclosed(line) == -1 then
			vim.cmd(line .. "foldclose")
			steady = false
		end
	end
	return steady
end

-- Neovim may recompute folds just after they're closed, which opens them again, so this checks they stay closed
local function keep_closed(bufnr, window, tries, steady)
	if tries == 0 or steady == 4 or not vim.api.nvim_win_is_valid(window) or vim.api.nvim_win_get_buf(window) ~= bufnr then
		return
	end
	local closed = vim.api.nvim_win_call(window, function()
		return close_folds(vim.b[bufnr].python_style_decorations.folds)
	end)
	vim.defer_fn(function()
		keep_closed(bufnr, window, tries - 1, closed and steady + 1 or 0)
	end, 50)
end

-- Closes comments and docstrings the first time a window shows a file, so ones opened later stay open
local function fold_comments(bufnr, window)
	local folded = vim.b[bufnr].python_style_folded or {}
	if vim.wo[window].diff or vim.list_contains(folded, window) then
		return
	end
	table.insert(folded, window)
	vim.b[bufnr].python_style_folded = folded
	-- nvim-origami sets these too, but on a picker's preview window when that's where a file first opens
	vim.wo[window][0].foldmethod = "expr"
	vim.wo[window][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
	keep_closed(bufnr, window, 40, 0)
end

-- Halfway from the comment color to the background, since the faintest color some themes offer is unreadable
local function dim_comments()
	local comment = vim.api.nvim_get_hl(0, { name = "Comment", link = false }).fg
	local background = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg
	if not comment or not background then
		vim.api.nvim_set_hl(0, "PythonStyleComment", { link = "Comment" })
		return
	end
	local color = 0
	for _, shift in ipairs({ 16, 8, 0 }) do
		local mixed = (bit.band(bit.rshift(comment, shift), 0xff) + bit.band(bit.rshift(background, shift), 0xff)) / 2
		color = color + bit.lshift(math.floor(mixed), shift)
	end
	vim.api.nvim_set_hl(0, "PythonStyleComment", { fg = color })
end

dim_comments()
vim.api.nvim_create_autocmd("ColorScheme", {
	group = vim.api.nvim_create_augroup("python_style_colors", { clear = true }),
	callback = dim_comments,
})

vim.keymap.set("n", "<localleader>v", function()
	local off = not vim.b[buffer].python_style_off
	vim.b[buffer].python_style_off = off
	vim.lsp.inlay_hint.enable(not off, { bufnr = buffer })
	draw(buffer)
end, { buffer = buffer, desc = "Toggle Python style view" })

vim.b[buffer].python_style_decorations = nil
vim.b[buffer].python_style_folded = nil
vim.api.nvim_create_autocmd("BufWinEnter", {
	group = vim.api.nvim_create_augroup("python_style_folds_" .. buffer, { clear = true }),
	buffer = buffer,
	callback = function()
		if vim.b[buffer].python_style_decorations then
			fold_comments(buffer, vim.api.nvim_get_current_win())
		end
	end,
})

local config = vim.fn.stdpath("config")
-- uv has no global version. mise and uv also read the settings of the folder they run in, so these run from the
-- config folder, where a project's own can't apply.
local function uv(...)
	return { "mise", "x", "uv@0.13", "--", "uv", ... }
end

vim.lsp.start({
	name = "python-style",
	cmd = uv("run", "--quiet", "--script", vim.fs.joinpath(config, "servers", "python_style.py")),
	cmd_cwd = config,
	handlers = {
		["python/decorations"] = function(_, result)
			local bufnr = vim.uri_to_bufnr(result.uri)
			if not vim.api.nvim_buf_is_loaded(bufnr) or result.version ~= vim.lsp.util.buf_versions[bufnr] then
				return
			end
			vim.b[bufnr].python_style_decorations = { gaps = result.gaps, dimmed = result.dimmed, folds = result.folds }
			draw(bufnr)
			for _, window in ipairs(vim.fn.win_findbuf(bufnr)) do
				fold_comments(bufnr, window)
			end
		end,
	},
	on_attach = function(_, bufnr)
		vim.lsp.inlay_hint.enable(not vim.b[bufnr].python_style_off, { bufnr = bufnr })
	end,
}, { bufnr = buffer })

-- ty can't follow the import hooks that some editable installs use, so it needs the workspace's packages by path
local function workspace_packages(root)
	local file = io.open(vim.fs.joinpath(root, "pyproject.toml"))
	if not file then
		return {}
	end
	local text = file:read("*a")
	file:close()
	local workspace = (text .. "\n["):match("%[tool%.uv%.workspace%](.-)\n%[") or ""
	local packages = {}
	for pattern in (workspace:match("members%s*=%s*(%b[])") or ""):gmatch("[\"']([^\"'\n]+)[\"']") do
		for _, package in ipairs(vim.fn.glob(vim.fs.joinpath(root, pattern), true, true)) do
			local source = vim.fs.joinpath(package, "src")
			table.insert(packages, vim.fn.isdirectory(source) == 1 and source or package)
		end
	end
	return packages
end

-- Go to definition, references, rename, completion and variable types. The style view has its own folds and parameter hints.
local name = vim.api.nvim_buf_get_name(buffer)
local root = vim.fs.root(buffer, { "uv.lock", "ty.toml", ".venv", "pyproject.toml", ".git" }) or vim.fs.dirname(name)
vim.lsp.start({
	name = "ty",
	cmd = uv("tool", "run", "--quiet", "ty", "server"),
	cmd_cwd = config,
	root_dir = root,
	settings = {
		ty = {
			diagnosticMode = "off",
			inlayHints = { variableTypes = true, parameterTypes = false, callArgumentNames = false, returnTypes = false },
			configuration = { environment = { ["extra-paths"] = workspace_packages(root) } },
		},
	},
	on_init = function(client)
		client.server_capabilities.foldingRangeProvider = nil
	end,
}, { bufnr = buffer })
