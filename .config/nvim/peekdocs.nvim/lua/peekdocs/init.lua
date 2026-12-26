-- Shows documentation for the name under the cursor in a popup. The README says how to add a language.
local popup = require("peekdocs.popup")

local M = {}

local adapters = {
	go = "peekdocs.adapters.go",
	python = "peekdocs.adapters.python",
	terraform = "peekdocs.adapters.terraform",
	["terraform-vars"] = "peekdocs.adapters.terraform",
	javascript = "peekdocs.adapters.typescript",
	javascriptreact = "peekdocs.adapters.typescript",
	typescript = "peekdocs.adapters.typescript",
	typescriptreact = "peekdocs.adapters.typescript",
}

-- options.adapters maps filetypes to adapters, or to the names of modules that return them
function M.setup(options)
	adapters = vim.tbl_extend("force", adapters, options and options.adapters or {})
end

-- Finds where the name under the cursor is defined, then where its type is, since a local variable has no
-- documentation of its own. The callback isn't called if the cursor has moved on by then.
local function locate(client, callback)
	local title = vim.fn.expand("<cword>")
	local parameters = vim.lsp.util.make_position_params(0, client.offset_encoding)
	local window, position = vim.api.nvim_get_current_win(), vim.api.nvim_win_get_cursor(0)
	local methods = { "textDocument/definition", "textDocument/typeDefinition" }
	local found, waiting = {}, #methods
	for index, method in ipairs(methods) do
		client:request(method, parameters, function(_, result)
			found[index] = vim.islist(result or {}) and (result or {}) or { result }
			waiting = waiting - 1
			if waiting > 0 or vim.api.nvim_get_current_win() ~= window or not vim.deep_equal(vim.api.nvim_win_get_cursor(0), position) then
				return
			end
			local locations = {}
			for kind, results in ipairs(found) do
				for _, location in ipairs(results) do
					local range = location.targetSelectionRange or location.range
					table.insert(locations, {
						uri = location.targetUri or location.uri,
						start = range.start,
						length = range["end"].character - range.start.character,
						is_type = kind == 2,
					})
				end
			end
			callback(title, locations, parameters.position)
		end)
	end
end

function M.show()
	local filetype = vim.bo.filetype
	local adapter = adapters[filetype]
	if type(adapter) == "string" then
		adapter = require(adapter)
	end
	if not adapter then
		popup.warn("there's no adapter for " .. filetype)
		return
	end
	local client = vim.lsp.get_clients({ bufnr = 0, name = adapter.client })[1]
	if not client then
		popup.warn(adapter.client .. " isn't running for this file")
		return
	end
	local context = { client = client, file = vim.api.nvim_buf_get_name(0), root = client.config.root_dir }
	locate(client, function(title, locations, position)
		context.title, context.locations, context.position = title, locations, position
		popup.show(title, function(done)
			return adapter.look_up(context, done)
		end, function(item)
			adapter.open(context, item)
		end)
	end)
end

return M
