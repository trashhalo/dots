local popup = require("peekdocs.popup")

local M = {}

local addresses = {}

-- Opens a page from a documentation server, starting the server the first time. The server has to stop when its
-- stdin closes, which is how it learns that Neovim has gone. Its address is the first URL it prints.
function M.open(server, command, options, path)
	if addresses[server] then
		vim.ui.open(addresses[server] .. path)
		return
	end
	local output = ""
	local function read(_, data)
		output = output .. (data or "")
		local url = output:match("(http://localhost:%d+%S*)%s")
		if url and not addresses[server] then
			addresses[server] = url
			vim.ui.open(url .. path)
		end
	end
	options = vim.tbl_extend("force", options, { text = true, stdin = true, stdout = vim.schedule_wrap(read), stderr = vim.schedule_wrap(read) })
	vim.system(command, options, vim.schedule_wrap(function()
		if not addresses[server] then
			popup.warn(output)
		end
		addresses[server] = nil
	end))
	vim.defer_fn(function()
		if not addresses[server] and output ~= "" then
			vim.notify("docs: starting the documentation server")
		end
	end, 2000)
end

return M
