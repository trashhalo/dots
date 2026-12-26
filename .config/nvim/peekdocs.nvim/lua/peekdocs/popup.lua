local M = {}

function M.warn(message)
	vim.notify("docs: " .. vim.trim(message or ""):match("[^\n]*$"), vim.log.levels.WARN)
end

local function open_window(title, open)
	return require("snacks").win({
		relative = "cursor",
		row = 1,
		col = 0,
		width = math.min(100, vim.o.columns - 4),
		height = 1,
		border = "rounded",
		backdrop = false,
		enter = true,
		title = " " .. title .. " ",
		title_pos = "left",
		footer_keys = { "o", "q" },
		text = "Loading…",
		bo = { filetype = "markdown", modifiable = false },
		wo = { wrap = true, linebreak = true, breakindent = true, conceallevel = 2, concealcursor = "nc", foldenable = false },
		keys = { q = "close", o = { "o", open, desc = "open in browser" } },
	})
end

local function fill(popup, item)
	vim.bo[popup.buf].modifiable = true
	vim.api.nvim_buf_set_lines(popup.buf, 0, -1, false, item.lines)
	vim.bo[popup.buf].modifiable = false
	local tallest = math.floor(vim.o.lines * 0.5)
	-- without max_height this measures every line, which takes 0.4 s for the longest pages
	popup.opts.height = math.min(vim.api.nvim_win_text_height(popup.win, { max_height = tallest }).all, tallest)
	popup.opts.title = " " .. item.title .. " "
	popup:update()
	-- render-markdown shows the cursor's line as plain Markdown, so this moves it off the opening code fence
	vim.api.nvim_win_set_cursor(popup.win, { math.min(2, #item.lines), 0 })
	-- Neovim doesn't always announce a change made in the background, and render-markdown waits to hear of one
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = popup.buf })
end

-- Opens the popup and fills it in later. look_up gets a function to call with an item, or with nil and the reason
-- there isn't one, and returns a function that cancels it. An item has a title and lines.
function M.show(title, look_up, open_page)
	local source = vim.api.nvim_get_current_win()
	local item
	local popup = open_window(title, function()
		if item then
			open_page(item)
		end
	end)
	local cancel = look_up(function(result, reason)
		if not popup:valid() then
			return
		end
		if result then
			item = result
			fill(popup, item)
			return
		end
		popup:close()
		M.warn(reason)
		vim.api.nvim_win_call(source, vim.lsp.buf.hover)
	end)
	popup:on("WinClosed", cancel, { win = true })
end

return M
